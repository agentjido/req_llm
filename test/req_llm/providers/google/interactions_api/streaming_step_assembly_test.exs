defmodule ReqLLM.Providers.Google.InteractionsAPI.StreamingStepAssemblyTest do
  @moduledoc """
  Interactions API stream assembly of steps from start, delta and stop events that arrive
  out of order, carry media, or end without a complete payload.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.Google
  alias ReqLLM.StreamChunk

  @model_id "google:gemini-4-hydrogen"

  describe "deltas that arrive before step.start" do
    test "media deltas open a model_output step and decode with per-type default mime types" do
      items = [
        %{"type" => "image", "uri" => "https://x.test/cat.png"},
        %{"type" => "audio", "data" => Base.encode64("pcm")},
        %{"type" => "video", "uri" => "https://x.test/clip.mp4"},
        %{"type" => "document", "data" => "%%% not base64 %%%"}
      ]

      events =
        items
        |> Enum.with_index()
        |> Enum.flat_map(fn {item, index} -> [delta(index, item), stop(index)] end)

      {chunks, steps} = run(events ++ [completed()])

      assert [image, audio, video, document] = content_parts(chunks)
      assert %ContentPart{type: :image_url, url: "https://x.test/cat.png"} = image

      assert %ContentPart{type: :file, data: "pcm", media_type: "audio/mpeg"} = audio
      assert audio.metadata.interactions_type == "audio"

      assert %ContentPart{type: :file, file_id: "https://x.test/clip.mp4"} = video
      assert video.metadata.interactions_type == "video"

      assert %ContentPart{type: :provider_block} = document

      assert steps == Enum.map(items, &%{"type" => "model_output", "content" => [&1]})
    end

    test "annotation and untyped deltas open a model_output step" do
      annotation = %{"type" => "url_citation", "url" => "https://src.test"}

      {_chunks, steps} =
        run([
          delta(0, %{"type" => "text_annotation", "annotations" => [annotation]}),
          delta(0, %{"type" => "text", "text" => "Cited"}),
          stop(0),
          delta(1, %{"note" => "untyped"}),
          stop(1),
          completed()
        ])

      assert steps == [
               %{
                 "type" => "model_output",
                 "content" => [
                   %{"type" => "text", "text" => "Cited", "annotations" => [annotation]}
                 ]
               },
               %{"type" => "model_output", "content" => []}
             ]
    end

    test "thought deltas open a thought step that keeps non-text summary items" do
      chart = %{"type" => "image", "uri" => "https://x.test/plan.png"}

      {chunks, steps} =
        run([
          delta(0, %{"type" => "thought_summary", "text" => "Plan"}),
          delta(0, %{"type" => "thought_summary", "content" => chart}),
          start(0, %{"type" => "thought", "signature" => "sig-from-start"}),
          stop(0),
          completed()
        ])

      assert [%StreamChunk{type: :thinking, text: "Plan"}, %StreamChunk{type: :thinking} = sig] =
               Enum.filter(chunks, &(&1.type == :thinking))

      assert sig.metadata.signature == "sig-from-start"

      assert steps == [
               %{
                 "type" => "thought",
                 "signature" => "sig-from-start",
                 "summary" => [%{"type" => "text", "text" => "Plan"}, chart]
               }
             ]
    end

    test "a signature delta wins over an empty signature on the late step.start" do
      {_chunks, steps} =
        run([
          delta(0, %{"type" => "thought_signature", "signature" => "sig-delta"}),
          start(0, %{"type" => "thought", "signature" => ""}),
          stop(0),
          completed()
        ])

      assert [%{"type" => "thought", "signature" => "sig-delta"}] = steps
    end

    test "argument fragments survive a late function_call step.start" do
      {chunks, steps} =
        run([
          delta(0, %{"type" => "arguments_delta", "arguments" => ~s({"city":)}),
          delta(0, %{"type" => "arguments_delta", "arguments" => ~s("Oslo"})}),
          start(0, %{"type" => "function_call", "id" => "fc_1", "name" => "weather"}),
          stop(0),
          completed("requires_action")
        ])

      assert [%StreamChunk{type: :tool_call, name: "weather", arguments: %{"city" => "Oslo"}}] =
               Enum.filter(chunks, &(&1.type == :tool_call))

      assert [%{"type" => "function_call", "arguments" => %{"city" => "Oslo"}}] = steps
    end

    test "unknown delta types open a step of that type and merge fields by kind" do
      {chunks, steps} =
        run([
          delta(0, %{
            "type" => "code_execution_call",
            "code" => "print(",
            "files" => ["a.py"],
            "meta" => %{"lang" => "py", "lines" => 1},
            "attempt" => 1
          }),
          delta(0, %{
            "type" => "code_execution_call",
            "code" => "1)",
            "files" => ["b.py"],
            "meta" => %{"lines" => 2},
            "attempt" => 2
          }),
          stop(0),
          completed()
        ])

      expected = %{
        "type" => "code_execution_call",
        "code" => "print(1)",
        "files" => ["a.py", "b.py"],
        "meta" => %{"lang" => "py", "lines" => 2},
        "attempt" => 2
      }

      assert [%ContentPart{type: :provider_block, data: ^expected}] = content_parts(chunks)
      assert steps == [expected]
    end
  end

  describe "step.stop reconciliation" do
    test "invalid streamed arguments fall back to the arguments on step.stop" do
      {chunks, steps} =
        run([
          start(0, %{"type" => "function_call", "id" => "fc_1", "name" => "lookup"}),
          delta(0, %{"type" => "arguments_delta", "arguments" => "{broken"}),
          stop(0, %{"type" => "function_call", "arguments" => %{"q" => "fixed"}}),
          completed("requires_action")
        ])

      assert [%StreamChunk{type: :tool_call, arguments: %{"q" => "fixed"}}] =
               Enum.filter(chunks, &(&1.type == :tool_call))

      assert [%{"arguments" => %{"q" => "fixed"}}] = steps
    end

    test "a call whose streamed arguments never parse is dropped" do
      {chunks, steps} =
        run([
          start(0, %{"type" => "function_call", "id" => "fc_1", "name" => "lookup"}),
          delta(0, %{"type" => "arguments_delta", "arguments" => "{broken"}),
          stop(0),
          completed()
        ])

      assert Enum.filter(chunks, &(&1.type == :tool_call)) == []
      assert steps == []
    end

    test "stop arguments fill in a call that started with empty arguments" do
      {chunks, _steps} =
        run([
          start(0, %{
            "type" => "function_call",
            "id" => "fc_1",
            "name" => "lookup",
            "arguments" => %{}
          }),
          stop(0, %{"type" => "function_call", "arguments" => %{"q" => "late"}}),
          completed("requires_action")
        ])

      assert [%StreamChunk{type: :tool_call, arguments: %{"q" => "late"}}] =
               Enum.filter(chunks, &(&1.type == :tool_call))
    end

    test "streamed thought summaries are kept when step.stop carries an empty summary" do
      {_chunks, steps} =
        run([
          start(0, %{"type" => "thought"}),
          delta(0, %{"type" => "thought_summary", "text" => "Streamed"}),
          stop(0, %{"type" => "thought", "summary" => [], "signature" => "sig"}),
          completed()
        ])

      assert steps == [
               %{
                 "type" => "thought",
                 "signature" => "sig",
                 "summary" => [%{"type" => "text", "text" => "Streamed"}]
               }
             ]
    end

    test "an annotation after a media item becomes its own empty text block" do
      annotation = %{"type" => "url_citation", "url" => "https://src.test"}

      {chunks, steps} =
        run([
          start(0, %{"type" => "model_output"}),
          delta(0, %{"type" => "image", "uri" => "https://x.test/a.png"}),
          delta(0, %{"type" => "text_annotation", "annotations" => [annotation]}),
          stop(0),
          completed()
        ])

      assert Enum.any?(
               chunks,
               &match?(%StreamChunk{type: :meta, metadata: %{annotations: [^annotation]}}, &1)
             )

      assert steps == [
               %{
                 "type" => "model_output",
                 "content" => [
                   %{"type" => "image", "uri" => "https://x.test/a.png"},
                   %{"type" => "text", "text" => "", "annotations" => [annotation]}
                 ]
               }
             ]
    end

    test "stop text replaces streamed items while keeping them ahead of the text" do
      {chunks, steps} =
        run([
          start(0, %{"type" => "model_output"}),
          delta(0, %{"type" => "image", "uri" => "https://x.test/a.png"}),
          stop(0, %{
            "type" => "model_output",
            "content" => [%{"type" => "text", "text" => "Caption"}]
          }),
          completed()
        ])

      assert Enum.filter(chunks, &(&1.type == :content)) == [StreamChunk.text("Caption")]

      assert steps == [
               %{
                 "type" => "model_output",
                 "content" => [
                   %{"type" => "image", "uri" => "https://x.test/a.png"},
                   %{"type" => "text", "text" => "Caption"}
                 ]
               }
             ]
    end

    test "stop items are emitted only when not already streamed" do
      streamed = %{"type" => "image", "uri" => "https://x.test/a.png"}
      extra = %{"type" => "image", "uri" => "https://x.test/b.png"}

      {chunks, steps} =
        run([
          start(0, %{"type" => "model_output"}),
          delta(0, streamed),
          stop(0, %{"type" => "model_output", "content" => [extra, streamed]}),
          completed()
        ])

      assert [first, second] = content_parts(chunks)
      assert first.url == "https://x.test/a.png"
      assert second.url == "https://x.test/b.png"
      assert steps == [%{"type" => "model_output", "content" => [extra, streamed]}]
    end

    test "stop items without text replace an output that streamed no text" do
      item = %{"type" => "image", "uri" => "https://x.test/only.png"}

      {chunks, steps} =
        run([
          start(0, %{"type" => "model_output", "content" => [%{"type" => "text", "text" => ""}]}),
          delta(0, %{"type" => "text_annotation", "annotations" => []}),
          stop(0, %{"type" => "model_output", "content" => [item]}),
          completed()
        ])

      assert [%ContentPart{url: "https://x.test/only.png"}] = content_parts(chunks)
      assert steps == [%{"type" => "model_output", "content" => [item]}]
    end
  end

  defp run(events) do
    {:ok, model} = ReqLLM.model(@model_id)
    state = Google.init_stream_state(model, google_api: :interactions)

    {chunks, _state} =
      Enum.reduce(events, {[], state}, fn data, {acc, state} ->
        {chunks, state} =
          Google.decode_stream_event(%{event: data["event_type"], data: data}, model, state)

        {acc ++ chunks, state}
      end)

    steps =
      chunks
      |> Enum.filter(&(&1.type == :meta))
      |> Enum.find_value(& &1.metadata[:google_interactions_steps])

    {chunks, steps}
  end

  defp content_parts(chunks) do
    for %StreamChunk{type: :content_part, content_part: part} <- chunks, do: part
  end

  defp start(index, step) do
    %{"event_type" => "step.start", "index" => index, "step" => step}
  end

  defp delta(index, delta) do
    %{"event_type" => "step.delta", "index" => index, "delta" => delta}
  end

  defp stop(index), do: %{"event_type" => "step.stop", "index" => index}

  defp stop(index, step) do
    %{"event_type" => "step.stop", "index" => index, "step" => step}
  end

  defp completed(status \\ "completed") do
    %{
      "event_type" => "interaction.completed",
      "interaction" => %{"id" => "int_1", "status" => status}
    }
  end
end

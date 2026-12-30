defmodule ReqLLM.Response.GeneratedMediaResponsesTest do
  use ExUnit.Case, async: true
  import ReqLLM.Test.GeneratedMediaHelpers
  alias ReqLLM.Providers.{OpenAI, OpenAICodex, XAI}
  alias ReqLLM.Response

  @openai %LLMDB.Model{
    provider: :openai,
    id: "gpt-5",
    extra: %{wire: %{protocol: "openai_responses"}}
  }
  @codex %LLMDB.Model{
    provider: :openai_codex,
    id: "gpt-5",
    extra: %{wire: %{protocol: "openai_codex_responses"}}
  }
  @xai %LLMDB.Model{provider: :xai, id: "grok-4.7"}
  @png <<137, 80, 78, 71, 13, 10, 26, 10>>
  @jpeg <<255, 216, 255, 224>>
  @capture [capture_generated_media: true]

  defp image(id, bytes \\ @png) do
    %{
      "type" => "image_generation_call",
      "id" => id,
      "status" => "completed",
      "result" => Base.encode64(bytes)
    }
  end

  defp body(items), do: %{"id" => "resp", "status" => "completed", "output" => items}

  defp done(item, index \\ 0),
    do: %{"type" => "response.output_item.done", "output_index" => index, "item" => item}

  defp terminal(body), do: %{"type" => "response.completed", "response" => body}

  test "a final image survives either stream completion route exactly once" do
    item = image("ig_a")
    body = body([item])
    response = decode(OpenAI.ResponsesAPI, @openai, body, Map.new(@capture))
    default = decode(OpenAI.ResponsesAPI, @openai, body)
    assert Response.generated_media(default) == []

    assert [%{data: @png, media_type: "image/png", file_id: nil} = part] =
             Response.generated_media(response)

    assert get_in(part.metadata, ["req_llm", "generated_media", "item_id"]) == "ig_a"
    assert %{response | provider_meta: default.provider_meta} == default
    assert Response.output_items(response) == Response.output_items(default)
    assert Response.call_metadata(response) == Response.call_metadata(default)

    assert ReqLLM.Telemetry.Payload.response_payload(:chat, response, :raw) ==
             ReqLLM.Telemetry.Payload.response_payload(:chat, default, :raw)

    assert Response.images(response) == []
    refute Jason.encode!(response) =~ Base.encode64(@png)
    refute inspect(response) =~ "ig_a"

    for events <- [[done(item)], [terminal(body)], [done(item), terminal(body)]] do
      assert_parity(response, fn -> stream(OpenAI, @openai, events, @capture) end)
      assert_parity(default, fn -> stream(OpenAI, @openai, events) end)
      assert public_chunks(events, @capture) == public_chunks(events, [])
    end
  end

  test "missing event identifiers do not duplicate images or collapse distinct output positions" do
    item = Map.delete(image("ig"), "id")
    response = decode(OpenAI.ResponsesAPI, @openai, body([item, item]), Map.new(@capture))
    assert [_, _] = Response.generated_media(response)

    for event <- [Map.delete(done(item), "output_index"), done(item), done(item, -1)] do
      events = [event, terminal(body([item, item]))]
      assert_parity(response, fn -> stream(OpenAI, @openai, events, @capture) end)
    end

    named = image("ig")
    events = [done(named), terminal(body([item]))]

    assert {:ok, result} =
             ReqLLM.StreamResponse.to_response(stream(OpenAI, @openai, events, @capture))

    assert [%{data: @png}] = Response.generated_media(result)
  end

  defp public_chunks(events, opts) do
    view = stream(OpenAI, @openai, events, opts)

    try do
      Enum.to_list(view.stream)
    after
      ReqLLM.StreamResponse.close(view)
    end
  end

  test "keeps separate image calls and excludes previews, invalid data and failed items" do
    first = image("first")
    last = image("last")

    items = [
      first,
      %{image("bad") | "result" => "!!"},
      %{image("error") | "status" => "failed"},
      last
    ]

    response = decode(OpenAI.ResponsesAPI, @openai, body(items), Map.new(@capture))
    assert [%{data: @png}, %{data: @png}] = parts = Response.generated_media(response)

    assert Enum.map(parts, &get_in(&1.metadata, ["req_llm", "generated_media", "item_id"])) == [
             "first",
             "last"
           ]

    preview = %{
      "type" => "response.image_generation_call.partial_image",
      "partial_image_b64" => first["result"]
    }

    events = [preview, done(first), done(last, 3), terminal(body(items))]
    assert_parity(response, fn -> stream(OpenAI, @openai, events, @capture) end)
  end

  test "persistent replay still contains exactly the original wire item" do
    item = image("ig_1")
    options = %{persistent_reasoning: true, capture_generated_media: true}
    response = decode(OpenAI.ResponsesAPI, @openai, body([item]), options)
    assert [%{data: @png}] = Response.generated_media(response)
    assert response.message.metadata.responses_replay.items == [item]
    assert response.message.content == []
  end

  test "Codex buffered SSE, JSON and stream agree on final output" do
    item = image("ig")
    events = [done(item), terminal(body([item]))]
    response = decode(OpenAICodex, @codex, sse(events), Map.new(@capture))
    assert [%{data: @png}] = Response.generated_media(response)

    assert Response.generated_media(decode(OpenAICodex, @codex, body([item]), Map.new(@capture))) ==
             Response.generated_media(response)

    assert [] == Response.generated_media(decode(OpenAICodex, @codex, sse(events)))
    assert_parity(response, fn -> stream(OpenAICodex, @codex, events, @capture) end)
  end

  test "Codex citations retain their container in buffered SSE and a stream" do
    citation = %{
      "type" => "container_file_citation",
      "file_id" => "file",
      "container_id" => "sandbox"
    }

    item = %{
      "type" => "message",
      "role" => "assistant",
      "id" => "msg",
      "content" => [%{"type" => "output_text", "text" => "file", "annotations" => [citation]}]
    }

    events = [done(item), terminal(body([item]))]
    response = decode(OpenAICodex, @codex, sse(events))
    assert [%{file_id: "file"} = file] = Response.generated_media(response)
    assert get_in(file.metadata, ["req_llm", "generated_media", "container_id"]) == "sandbox"
    assert_parity(response, fn -> stream(OpenAICodex, @codex, events) end)
  end

  test "xAI Responses retains JPEG without assuming PNG" do
    item = image("x", @jpeg)

    response =
      decode(XAI, @xai, body([item]), %{xai_api_type: :responses, capture_generated_media: true})

    assert [%{data: @jpeg, media_type: "image/jpeg"}] = Response.generated_media(response)

    assert_parity(response, fn ->
      stream(XAI, @xai, [done(item), terminal(body([item]))], @capture)
    end)
  end

  test "public generate_text opts in without sending the local option on the wire" do
    for {spec, options} <- [
          {"openai:gpt-5-nano", [tools: [%{"type" => "image_generation"}]]},
          {"xai:grok-4.3",
           [provider_options: [xai_api: :responses, xai_tools: [%{type: "image_generation"}]]]}
        ] do
      plug = fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        refute raw =~ "capture_generated_media"
        assert String.ends_with?(conn.request_path, "/responses")
        Req.Test.json(conn, body([image("ig")]))
      end

      opts =
        [
          api_key: "synthetic",
          base_url: "https://example.invalid/v1",
          req_http_options: [plug: plug],
          max_retries: 0
        ] ++ options

      assert {:ok, default} = ReqLLM.generate_text(spec, "Draw.", opts)
      assert [] == Response.generated_media(default)
      assert {:ok, response} = ReqLLM.generate_text(spec, "Draw.", @capture ++ opts)
      assert [%{data: @png}] = Response.generated_media(response)
    end
  end
end

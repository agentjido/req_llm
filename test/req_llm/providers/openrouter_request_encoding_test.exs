defmodule ReqLLM.Providers.OpenRouterRequestEncodingTest do
  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.OpenRouter, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.OpenRouter

  defp encode(context, extra_opts \\ []) do
    request = %Req.Request{
      options: [context: context, model: "openai/gpt-4o", stream: false] ++ extra_opts
    }

    request
    |> OpenRouter.encode_body()
    |> ReqLLM.Test.Helpers.json_body()
  end

  defp user_parts(parts) do
    [message] = encode(Context.new([Context.user(parts)]))["messages"]
    message["content"]
  end

  defp weather_tool do
    ReqLLM.Tool.new!(
      name: "get_weather",
      description: "Weather lookup",
      parameter_schema: [city: [type: :string, required: true]],
      callback: fn _ -> {:ok, "sunny"} end
    )
  end

  describe "translate_options reasoning_effort" do
    setup do
      {:ok, model: ReqLLM.model!("openrouter:openai/gpt-4o")}
    end

    test "maps every reasoning_effort atom to its OpenRouter wire string", %{model: model} do
      for {effort, wire} <- [
            none: "none",
            minimal: "minimal",
            low: "low",
            medium: "medium",
            high: "high",
            xhigh: "xhigh"
          ] do
        {opts, []} = OpenRouter.translate_options(:chat, model, reasoning_effort: effort)
        assert opts[:reasoning_effort] == wire
      end
    end

    test "drops :default and passes unknown values through unchanged", %{model: model} do
      {opts, []} = OpenRouter.translate_options(:chat, model, reasoning_effort: :default)
      refute Keyword.has_key?(opts, :reasoning_effort)

      {opts, []} = OpenRouter.translate_options(:chat, model, reasoning_effort: "max")
      assert opts[:reasoning_effort] == "max"
    end

    test "removes reasoning_token_budget because OpenRouter has no such field", %{model: model} do
      {opts, []} =
        OpenRouter.translate_options(:chat, model,
          reasoning_effort: :low,
          reasoning_token_budget: 2048
        )

      refute Keyword.has_key?(opts, :reasoning_token_budget)
      assert opts[:reasoning_effort] == "low"
    end
  end

  describe "tool_choice normalization" do
    test "encodes :none and :required as OpenAI string choices" do
      context = context_fixture()

      assert encode(context, tools: [weather_tool()], tool_choice: :none)["tool_choice"] == "none"

      assert encode(context, tools: [weather_tool()], tool_choice: :required)["tool_choice"] ==
               "required"
    end

    test "rewrites every named tool form to an OpenAI function choice" do
      expected = %{"type" => "function", "function" => %{"name" => "get_weather"}}

      for choice <- [
            {:tool, "get_weather"},
            %{type: "tool", name: "get_weather"},
            %{"type" => "tool", "name" => "get_weather"}
          ] do
        body = encode(context_fixture(), tools: [weather_tool()], tool_choice: choice)
        assert body["tool_choice"] == expected, "unexpected encoding for #{inspect(choice)}"
      end
    end

    test "passes an already OpenAI-shaped function choice through" do
      choice = %{type: "function", function: %{name: "get_weather"}}
      body = encode(context_fixture(), tools: [weather_tool()], tool_choice: choice)

      assert body["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "get_weather"}
             }
    end
  end

  describe "audio file parts" do
    test "derives input_audio format from mp3 and wav media type aliases" do
      for {media_type, format} <- [
            {"audio/mp3", "mp3"},
            {"audio/wave", "wav"},
            {"audio/x-wav", "wav"},
            {"Audio/WAV; codecs=1", "wav"}
          ] do
        [part] = user_parts([ContentPart.file("pcm", "clip", media_type)])

        assert part == %{
                 "type" => "input_audio",
                 "input_audio" => %{"data" => Base.encode64("pcm"), "format" => format}
               },
               "unexpected encoding for #{media_type}"
      end
    end

    test "falls back to the filename extension for generic or missing media types" do
      for {filename, media_type, format} <- [
            {"memo.MP3", "application/octet-stream", "mp3"},
            {"memo.wav", "application/octet-stream", "wav"},
            {"memo.wav", nil, "wav"}
          ] do
        [part] = user_parts([ContentPart.file("pcm", filename, media_type)])
        assert part["input_audio"]["format"] == format
      end
    end

    test "does not guess an audio format for generic files without a filename" do
      [part] = user_parts([ContentPart.file("bytes", nil, "application/octet-stream")])

      refute part["type"] in ["input_audio", "file"]
      refute Map.has_key?(part, "input_audio")
    end

    test "forwards cache_control metadata on audio parts and drops other metadata" do
      part =
        ContentPart.file("pcm", "clip.mp3", "audio/mpeg", %{
          "cache_control" => %{"type" => "ephemeral"},
          "note" => "internal"
        })

      [encoded] = user_parts([part])

      assert encoded["cache_control"] == %{"type" => "ephemeral"}
      refute Map.has_key?(encoded, "note")
      assert encoded["input_audio"]["format"] == "mp3"

      atom_part =
        ContentPart.file("pcm", "clip.wav", "audio/wav", %{cache_control: %{type: "ephemeral"}})

      [atom_encoded] = user_parts([atom_part])

      assert atom_encoded["cache_control"] == %{"type" => "ephemeral"}
    end

    test "rejects unsupported audio when it is not the only part of the message" do
      context =
        Context.new([
          Context.user([
            ContentPart.text("Listen"),
            ContentPart.file("ogg", "clip.ogg", "audio/ogg")
          ])
        ])

      assert_raise ReqLLM.Error.Invalid.Message, ~r/got "audio\/ogg"/, fn -> encode(context) end
    end
  end

  describe "PDF file parts" do
    test "detects PDFs by filename and labels them application/pdf" do
      [part] = user_parts([ContentPart.file("%PDF", "Report.PDF", "application/octet-stream")])

      assert part == %{
               "type" => "file",
               "file" => %{
                 "filename" => "Report.PDF",
                 "file_data" => "data:application/pdf;base64,#{Base.encode64("%PDF")}"
               }
             }
    end

    test "uses a default filename when a PDF has none" do
      [part] = user_parts([ContentPart.file("%PDF", nil, "application/pdf")])

      assert part["file"]["filename"] == "document.pdf"
      assert part["file"]["file_data"] == "data:application/pdf;base64,#{Base.encode64("%PDF")}"
    end

    test "keeps file_id references untouched next to re-encoded PDFs" do
      [file_ref, pdf] =
        user_parts([
          ContentPart.file_id("file-abc123"),
          ContentPart.file("%PDF", "notes.pdf", "application/pdf")
        ])

      assert file_ref == %{"type" => "file", "file" => %{"file_id" => "file-abc123"}}
      assert pdf["file"]["filename"] == "notes.pdf"
    end
  end

  describe "reasoning_details given as plain maps" do
    test "encodes OpenRouter maps to wire shape and skips foreign or unusable entries" do
      import ExUnit.CaptureLog

      assistant = %Message{
        role: :assistant,
        content: [ContentPart.text("The answer is 84")],
        reasoning_details: [
          %{
            "provider" => "openrouter",
            "text" => "Multiply 12 by 7.",
            "signature" => "sig-1",
            "encrypted?" => true,
            "format" => "anthropic-claude-v1",
            "index" => 0,
            "provider_data" => %{"type" => "reasoning.text", "id" => "rd_1"}
          },
          %{
            "provider" => "openrouter",
            "encrypted" => true,
            "provider_data" => "bad",
            "text" => ""
          },
          %{"provider" => "openrouter", "text" => "Plain step", "index" => 2},
          %{"provider" => "anthropic", "text" => "foreign"},
          %{"type" => "reasoning.summary", "summary" => "Short summary"},
          "not a map"
        ]
      }

      context =
        Context.new([
          Context.user("What is 12*7?"),
          assistant,
          Context.user("And doubled?")
        ])

      log =
        capture_log([level: :debug], fn ->
          body = encode(context)
          assistant_wire = Enum.find(body["messages"], &(&1["role"] == "assistant"))

          assert assistant_wire["reasoning_details"] == [
                   %{
                     "type" => "reasoning.text",
                     "id" => "rd_1",
                     "text" => "Multiply 12 by 7.",
                     "signature" => "sig-1",
                     "signature_encrypted" => true,
                     "format" => "anthropic-claude-v1",
                     "index" => 0
                   },
                   %{"type" => "reasoning.text", "signature_encrypted" => true},
                   %{"type" => "reasoning.text", "text" => "Plain step", "index" => 2},
                   %{"type" => "reasoning.summary", "summary" => "Short summary"}
                 ]
        end)

      assert log =~ "Skipping non-OpenRouter reasoning detail from provider: anthropic"
    end

    test "omits reasoning_details when every entry is dropped" do
      assistant = %Message{
        role: :assistant,
        content: [ContentPart.text("ok")],
        reasoning_details: [%{"provider" => "google", "text" => "foreign"}]
      }

      body = encode(Context.new([Context.user("hi"), assistant, Context.user("again")]))
      assistant_wire = Enum.find(body["messages"], &(&1["role"] == "assistant"))

      refute Map.has_key?(assistant_wire, "reasoning_details")
    end
  end
end

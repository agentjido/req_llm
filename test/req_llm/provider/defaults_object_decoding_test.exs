defmodule ReqLLM.Provider.DefaultsObjectDecodingTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults

  defp object_request(model, provider_options) do
    Req.new()
    |> Map.update!(:options, fn opts ->
      Map.merge(opts, %{
        operation: :object,
        model: model,
        context: %Context{messages: []},
        provider_options: provider_options
      })
    end)
  end

  defp chat_body(message) do
    %{
      "id" => "chatcmpl-object",
      "model" => "gpt-4o-mini",
      "choices" => [%{"message" => message, "finish_reason" => "stop"}],
      "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
    }
  end

  defp decode(req, message) do
    {_req, resp} =
      Defaults.default_decode_response(
        {req, %Req.Response{status: 200, body: chat_body(message)}}
      )

    resp.body
  end

  describe "default_decode_response/1 for :object with a json_schema response format" do
    test "parses the text content into the response object when the model is a struct" do
      model = %LLMDB.Model{id: "gpt-4o-mini", model: "gpt-4o-mini-2024", provider: :openai}
      req = object_request(model, response_format: %{type: "json_schema"})

      response = decode(req, %{"role" => "assistant", "content" => ~s({"name":"Ada"})})

      assert response.object == %{"name" => "Ada"}
    end

    test "accepts a string-keyed response format and returns a nil object for invalid JSON" do
      req = object_request("openai:gpt-4o-mini", response_format: %{"type" => "json_schema"})

      response = decode(req, %{"role" => "assistant", "content" => "not json"})

      assert response.object == nil
      assert ReqLLM.Response.text(response) == "not json"
    end

    test "returns a nil object when the message has no text content" do
      req = object_request("openai:gpt-4o-mini", response_format: %{type: "json_schema"})

      response = decode(req, %{"role" => "assistant", "content" => nil})

      assert response.object == nil
    end
  end

  describe "default_decode_response/1 for :object without a response format" do
    test "reads the object from the structured_output tool call" do
      req = object_request("openai:gpt-4o-mini", [])

      message = %{
        "role" => "assistant",
        "tool_calls" => [
          %{
            "id" => "call_1",
            "type" => "function",
            "function" => %{"name" => "structured_output", "arguments" => ~s({"name":"Ada"})}
          }
        ]
      }

      assert decode(req, message).object == %{"name" => "Ada"}
    end
  end

  describe "prepare_object_request/4" do
    test "puts the structured_output tool ahead of caller tools and forces it" do
      {:ok, compiled} = ReqLLM.Schema.compile(name: [type: :string, required: true])

      caller_tool =
        ReqLLM.Tool.new!(name: "lookup", description: "Lookup", callback: fn _ -> {:ok, "x"} end)

      {:ok, request} =
        Defaults.prepare_object_request(
          ReqLLM.Providers.Groq,
          "groq:llama-3.1-8b-instant",
          "Who?",
          compiled_schema: compiled,
          tools: [caller_tool],
          api_key: "test-key"
        )

      assert Enum.map(request.options[:tools], & &1.name) == ["structured_output", "lookup"]

      assert request.options[:tool_choice] == %{
               type: "function",
               function: %{name: "structured_output"}
             }
    end
  end

  describe "media_type_to_extension/1" do
    test "maps audio media types to file extensions and defaults to mp3" do
      assert Enum.map(
               ~w(audio/mpeg audio/mp4 audio/wav audio/webm audio/ogg audio/flac audio/opus audio/x-unknown),
               &Defaults.media_type_to_extension/1
             ) == ~w(mp3 mp4 wav webm ogg flac opus mp3)
    end
  end

  describe "default_display_name/1" do
    test "capitalizes the DSL provider id" do
      assert Defaults.default_display_name(ReqLLM.Providers.Groq) == "Groq"
    end

    test "falls back to the module name without a Provider suffix" do
      assert Defaults.default_display_name(Acme.CustomProvider) == "Custom"
    end
  end

  describe "validate_image_only_attachments/1" do
    test "returns :ok for anything that is not a context" do
      assert Defaults.validate_image_only_attachments(nil) == :ok
    end

    test "names every unsupported media type once" do
      context =
        Context.new([
          Context.user([
            ContentPart.file("a", "a.pdf", "application/pdf"),
            ContentPart.file("b", "b.pdf", "application/pdf"),
            ContentPart.file("c", "c.png", "image/png")
          ])
        ])

      assert {:error, message} = Defaults.validate_image_only_attachments(context)
      assert message =~ "Found unsupported file types: application/pdf."
    end
  end

  describe "default_encode_body/1" do
    test "encodes an OpenAI chat body as JSON options with a content-type header" do
      req =
        Req.new()
        |> Map.update!(:options, fn opts ->
          Map.merge(opts, %{
            operation: :chat,
            model: "gpt-4o-mini",
            context: Context.new([Context.user("Hi")]),
            temperature: 0.2
          })
        end)

      encoded = Defaults.default_encode_body(req)

      assert Req.Request.get_header(encoded, "content-type") == ["application/json"]
      assert encoded.options[:json][:model] == "gpt-4o-mini"
      assert encoded.options[:json][:temperature] == 0.2
      assert encoded.options[:json][:messages] == [%{role: "user", content: "Hi"}]
      assert Defaults.build_openai_chat_body(req) == Defaults.default_build_body(req)
    end
  end

  describe "prepare_speech_request/4" do
    test "merges provider options into the JSON body and skips nil values" do
      {:ok, request} =
        Defaults.prepare_speech_request(ReqLLM.Providers.OpenAI, "openai:tts-1", "Hello",
          api_key: "test-key",
          voice: "nova",
          speed: 1.25,
          provider_options: %{instructions: "Speak calmly", style: nil, language: "en"}
        )

      assert Jason.decode!(request.body) == %{
               "model" => "tts-1",
               "input" => "Hello",
               "voice" => "nova",
               "response_format" => "mp3",
               "speed" => 1.25,
               "instructions" => "Speak calmly",
               "language" => "en"
             }

      assert request.url.path == "/audio/speech"
    end

    test "ignores provider options that are neither a list nor a map" do
      {:ok, request} =
        Defaults.prepare_speech_request(ReqLLM.Providers.OpenAI, "openai:tts-1", "Hello",
          api_key: "test-key",
          provider_options: "invalid"
        )

      assert Jason.decode!(request.body) == %{
               "model" => "tts-1",
               "input" => "Hello",
               "voice" => "alloy",
               "response_format" => "mp3"
             }
    end
  end
end

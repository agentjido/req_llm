defmodule ReqLLM.TelemetryRedactionTest do
  use ExUnit.Case, async: false

  alias ReqLLM.{Context, Message, Response}
  alias ReqLLM.Message.ContentPart

  def handle_telemetry(event, _, metadata, pid),
    do: send(pid, {:telemetry_probe, event, metadata})

  test "public Anthropic generation redacts thinking blocks in stop and replayed start metadata" do
    id = "issue1068-anthropic"

    :ok =
      :telemetry.attach_many(
        id,
        [[:req_llm, :request, :start], [:req_llm, :request, :stop]],
        &__MODULE__.handle_telemetry/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(id) end)
    marker = "ISSUE1068_ANTHROPIC_THINKING"

    ReqLLM.HTTP.Test.stub(:issue1068_anthropic, fn _req ->
      ReqLLM.HTTP.Test.json(%{
        "id" => "msg_probe",
        "type" => "message",
        "role" => "assistant",
        "model" => "claude-sonnet-4-5",
        "content" => [
          %{
            "type" => "server_tool_use",
            "id" => "srv_probe",
            "name" => "tool_search_tool_regex",
            "input" => %{"pattern" => "probe"}
          },
          %{"type" => "thinking", "thinking" => marker, "signature" => "probe_signature"},
          %{"type" => "text", "text" => "done"}
        ],
        "stop_reason" => "end_turn",
        "usage" => %{"input_tokens" => 1, "output_tokens" => 2}
      })
    end)

    assert {:ok, response} =
             ReqLLM.generate_text("anthropic:claude-sonnet-4-5", "probe",
               api_key: "probe",
               telemetry: [payloads: :raw],
               http_options: [adapter: {ReqLLM.HTTP.Test, :issue1068_anthropic}]
             )

    assert_receive {:telemetry_probe, [:req_llm, :request, :stop], metadata}
    refute inspect(metadata, structs: false, limit: :infinity) =~ marker
    assert inspect(response.message, structs: false, limit: :infinity) =~ marker

    assert {:ok, _} =
             ReqLLM.generate_text("anthropic:claude-sonnet-4-5", response.context,
               api_key: "probe",
               telemetry: [payloads: :raw],
               http_options: [adapter: {ReqLLM.HTTP.Test, :issue1068_anthropic}]
             )

    assert_receive {:telemetry_probe, [:req_llm, :request, :start], first}
    refute inspect(first, structs: false, limit: :infinity) =~ marker
    assert_receive {:telemetry_probe, [:req_llm, :request, :start], replayed}
    refute inspect(replayed, structs: false, limit: :infinity) =~ marker
  end

  test "raw chat telemetry redacts data URLs whatever the case of their scheme" do
    id = "data-url-chat"

    :ok =
      :telemetry.attach(id, [:req_llm, :request, :start], &__MODULE__.handle_telemetry/4, self())

    on_exit(fn -> :telemetry.detach(id) end)
    encoded = Base.encode64("DATA_URL_IMAGE_BYTES")

    ReqLLM.HTTP.Test.stub(:data_url_chat, fn _req ->
      ReqLLM.HTTP.Test.json(%{
        "id" => "resp_probe",
        "object" => "response",
        "status" => "completed",
        "model" => "gpt-5",
        "output" => [
          %{
            "id" => "msg_probe",
            "type" => "message",
            "role" => "assistant",
            "status" => "completed",
            "content" => [%{"type" => "output_text", "text" => "done", "annotations" => []}]
          }
        ],
        "usage" => %{"input_tokens" => 1, "output_tokens" => 2, "total_tokens" => 3}
      })
    end)

    for url <- ["DaTa:image/png;base64,", "data:image/png;base64,", " DATA:image/png;base64,"] do
      context =
        Context.new([
          Context.user([ContentPart.text("describe"), ContentPart.image_url(url <> encoded)])
        ])

      assert {:ok, _} =
               ReqLLM.generate_text("openai:gpt-5", context,
                 api_key: "probe",
                 telemetry: [payloads: :raw],
                 http_options: [adapter: {ReqLLM.HTTP.Test, :data_url_chat}]
               )

      assert_receive {:telemetry_probe, [:req_llm, :request, :start], metadata}
      refute inspect(metadata, structs: false, limit: :infinity) =~ encoded

      assert %{messages: [%{content: [_text, image]}]} = metadata.request_payload

      assert %{type: :image_url, media_type: "image/png", bytes: 20} = image
    end
  end

  test "public OpenAI generation redacts nested reasoning summaries" do
    id = "issue1068-openai"

    :ok =
      :telemetry.attach(id, [:req_llm, :request, :stop], &__MODULE__.handle_telemetry/4, self())

    on_exit(fn -> :telemetry.detach(id) end)
    marker = "ISSUE1068_OPENAI_SUMMARY"

    ReqLLM.HTTP.Test.stub(:issue1068_openai, fn _req ->
      ReqLLM.HTTP.Test.json(%{
        "id" => "resp_probe",
        "object" => "response",
        "status" => "completed",
        "model" => "gpt-5",
        "output" => [
          %{
            "id" => "rs_probe",
            "type" => "reasoning",
            "summary" => [%{"type" => "summary_text", "text" => marker}]
          },
          %{
            "id" => "msg_probe",
            "type" => "message",
            "role" => "assistant",
            "status" => "completed",
            "content" => [%{"type" => "output_text", "text" => "done", "annotations" => []}]
          }
        ],
        "usage" => %{"input_tokens" => 1, "output_tokens" => 2, "total_tokens" => 3}
      })
    end)

    assert {:ok, _} =
             ReqLLM.generate_text("openai:gpt-5", "probe",
               api_key: "probe",
               telemetry: [payloads: :raw],
               http_options: [adapter: {ReqLLM.HTTP.Test, :issue1068_openai}]
             )

    assert_receive {:telemetry_probe, [:req_llm, :request, :stop], metadata}
    refute inspect(metadata, structs: false, limit: :infinity) =~ marker
  end

  test "raw maps and reasoning details retain only redacted metadata" do
    id = "reasoning-redaction-maps"

    :ok =
      :telemetry.attach_many(
        id,
        [[:req_llm, :request, :start], [:req_llm, :request, :stop]],
        &__MODULE__.handle_telemetry/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(id) end)
    marker = "PRIVATE_REASONING"

    message = %Message{
      role: :assistant,
      content: [
        ContentPart.provider_block(:anthropic, %{"type" => "thinking", "thinking" => marker}),
        ContentPart.provider_block(:openai, %{"type" => "reasoning", "text" => marker}),
        ContentPart.provider_block(:openrouter, %{"type" => "reasoning.text", "text" => marker}),
        ContentPart.provider_block(:google, %{"text" => marker, "thought" => true})
      ],
      reasoning_details: [
        %{
          "text" => marker,
          "provider_data" => %{"summary" => [%{"text" => marker}], "unknown" => marker}
        },
        %Message.ReasoningDetails{
          provider: :openai,
          provider_data: %{"summary" => [%{"text" => marker}], "unknown" => marker}
        }
      ]
    }

    response = %Response{
      id: "redaction",
      model: "probe",
      context: Context.new([message]),
      message: message,
      provider_meta: %{
        "nested" => %{"thinking" => [%{"text" => marker}]},
        :reasoning => %{"summary" => [%{"text" => marker}]},
        "reasoning" => %{"provider_specific_reasoning" => "OPAQUE_REASONING_SECRET"}
      }
    }

    model = %LLMDB.Model{provider: :openai, id: "probe"}

    telemetry =
      ReqLLM.Telemetry.new_context(model, context: response.context, telemetry: [payloads: :raw])

    telemetry = ReqLLM.Telemetry.start_request(telemetry, %{})
    ReqLLM.Telemetry.stop_request(telemetry, response)

    for event <- [[:req_llm, :request, :start], [:req_llm, :request, :stop]] do
      assert_receive {:telemetry_probe, ^event, metadata}
      refute inspect(metadata, structs: false, limit: :infinity) =~ marker
      refute inspect(metadata, structs: false, limit: :infinity) =~ "OPAQUE_REASONING_SECRET"
    end

    sanitized = telemetry.request_payload.messages |> hd()

    for detail <- sanitized.reasoning_details do
      assert detail.redacted?
      assert detail.text_bytes == byte_size(marker)
      refute Map.has_key?(detail, :provider_data)
      refute Map.has_key?(detail, "provider_data")
    end

    assert hd(sanitized.content).data.redacted?
    assert hd(sanitized.content).data.text_bytes == byte_size(marker)
    assert response.message == message
  end
end

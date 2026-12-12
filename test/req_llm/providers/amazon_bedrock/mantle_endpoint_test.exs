defmodule ReqLLM.Providers.AmazonBedrock.MantleEndpointTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.AmazonBedrockHelpers, only: [build_aws_event_stream_message: 1]

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Test.Helpers

  describe "bedrock-mantle endpoint" do
    setup do
      context = Context.new([Context.user("Hello")])

      opts = [
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        region: "eu-west-1",
        provider_options: [endpoint: :mantle]
      ]

      {:ok, gpt_oss} = ReqLLM.model("amazon-bedrock:openai.gpt-oss-120b")
      {:ok, gpt_5} = ReqLLM.model(%{provider: :amazon_bedrock, id: "openai.gpt-5.6-terra"})
      {:ok, claude} = ReqLLM.model("amazon-bedrock:anthropic.claude-3-haiku-20240307-v1:0")

      {:ok, context: context, opts: opts, gpt_oss: gpt_oss, gpt_5: gpt_5, claude: claude}
    end

    test "stays on bedrock-runtime unless asked", %{
      context: context,
      opts: opts,
      gpt_oss: model
    } do
      {:ok, request} =
        AmazonBedrock.prepare_request(
          :chat,
          model,
          context,
          Keyword.delete(opts, :provider_options)
        )

      uri = Request.build_uri(request)
      assert uri.host == "bedrock-runtime.eu-west-1.amazonaws.com"
      assert uri.path == "/model/openai.gpt-oss-120b/invoke"
      assert Request.get_private(request, :endpoint) == :runtime
    end

    test "preserves runtime token parameters", %{context: context, opts: opts} do
      {:ok, model} = ReqLLM.model(%{provider: :amazon_bedrock, id: "openai.gpt-5.4"})

      opts =
        opts
        |> Keyword.delete(:provider_options)
        |> Keyword.put(:max_tokens, 400)

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      body = Helpers.decoded_request_body(request)

      assert body["max_tokens"] == 400
      refute Map.has_key?(body, "max_completion_tokens")
    end

    test "sends chat completions to bedrock-mantle", %{
      context: context,
      opts: opts,
      gpt_oss: model
    } do
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      uri = Request.build_uri(request)

      assert uri.host == "bedrock-mantle.eu-west-1.api.aws"
      assert uri.path == "/v1/chat/completions"
      assert Request.get_private(request, :endpoint) == :mantle
      assert Request.get_private(request, :model_family) == "openai"
      assert Request.get_private(request, :use_converse) == false

      assert %{"model" => "openai.gpt-oss-120b", "messages" => [%{"role" => "user"}]} =
               Helpers.decoded_request_body(request)
    end

    test "sends every other family as chat completions too", %{context: context, opts: opts} do
      {:ok, model} =
        ReqLLM.model(%{provider: :amazon_bedrock, id: "mistral.voxtral-mini-3b-2507"})

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path == "/v1/chat/completions"
      assert Request.get_private(request, :model_family) == "openai"

      assert %{"model" => "mistral.voxtral-mini-3b-2507"} =
               Helpers.decoded_request_body(request)
    end

    test "keeps non-Responses OpenAI-compatible models on chat completions", %{
      context: context,
      opts: opts
    } do
      stream_opts = Keyword.put(opts, :stream, true)

      for id <- ["google.gemma-4-31b", "xai.grok-4.3"] do
        {:ok, model} = ReqLLM.model(%{provider: :amazon_bedrock, id: id})
        {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

        assert Request.build_uri(request).path == "/openai/v1/chat/completions"
        assert Request.get_private(request, :model_family) == "openai"
        assert %{"model" => ^id} = Helpers.decoded_request_body(request)

        {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
        assert Request.build_uri(stream).path == "/openai/v1/chat/completions"
      end
    end

    test "catalog shape does not move Gemma to Responses", %{
      context: context,
      opts: opts
    } do
      model =
        LLMDB.Model.new!(%{
          provider: :amazon_bedrock,
          id: "google.gemma-4-31b",
          extra: %{provider: %{shape: "responses"}}
        })

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      assert Request.build_uri(request).path == "/openai/v1/chat/completions"
    end

    test "routes GPT-6 models on /openai/v1", %{context: context, opts: opts} do
      stream_opts = Keyword.put(opts, :stream, true)

      for id <- ["openai.gpt-6.1-sol", "openai.gpt-6-luna"] do
        {:ok, model} = ReqLLM.model(%{provider: :amazon_bedrock, id: id})
        {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

        assert Request.build_uri(request).path == "/openai/v1/responses"
        assert %{"model" => ^id} = Helpers.decoded_request_body(request)

        {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
        assert Request.build_uri(stream).path == "/openai/v1/responses"
      end
    end

    test "sends any service tier through to Mantle", %{context: context, opts: opts} do
      {:ok, model} = ReqLLM.model(%{provider: :amazon_bedrock, id: "openai.gpt-6.1-sol"})
      opts = Keyword.put(opts, :service_tier, "ultrafast")
      stream_opts = Keyword.put(opts, :stream, true)

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      assert Helpers.decoded_request_body(request)["service_tier"] == "ultrafast"

      {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
      assert Helpers.decoded_request_body(stream)["service_tier"] == "ultrafast"
    end

    test "routes GPT-5 Responses bodies on both Mantle transports", %{
      context: context,
      opts: opts,
      gpt_5: model
    } do
      tool =
        ReqLLM.Tool.new!(
          name: "get_weather",
          description: "Get the weather",
          parameter_schema: [location: [type: :string, required: true]],
          callback: fn _args -> {:ok, "sunny"} end
        )

      opts =
        Keyword.merge(opts,
          max_tokens: 400,
          reasoning_effort: :high,
          tools: [tool]
        )

      stream_opts = Keyword.put(opts, :stream, true)

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      assert Regex.scan(~r/"model":/, request.body) == [["\"model\":"]]
      assert request.body =~ ~s("model":"openai.gpt-5.6-terra")
      body = Helpers.decoded_request_body(request)

      assert Request.build_uri(request).path == "/openai/v1/responses"
      assert [%{"role" => "user"}] = body["input"]
      refute Map.has_key?(body, "messages")
      assert [%{"type" => "function", "name" => "get_weather"}] = body["tools"]
      assert body["reasoning"] == %{"effort" => "high"}
      assert body["max_output_tokens"] == 400
      refute Map.has_key?(body, "max_tokens")

      {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
      assert Regex.scan(~r/"model":/, stream.body) == [["\"model\":"]]
      assert stream.body =~ ~s("model":"openai.gpt-5.6-terra")
      body = Helpers.decoded_request_body(stream)

      assert Request.build_uri(stream).path == "/openai/v1/responses"
      assert [%{"role" => "user"}] = body["input"]
      assert [%{"type" => "function", "name" => "get_weather"}] = body["tools"]
      assert body["max_output_tokens"] == 400
      refute Map.has_key?(body, "max_tokens")
    end

    test "uses model shape metadata and excludes GPT OSS", %{context: context, opts: opts} do
      for extra <- [
            %{"provider" => %{"shape" => "responses"}},
            %{provider: %{shape: "responses"}}
          ] do
        {:ok, model} =
          ReqLLM.model(%{
            provider: :amazon_bedrock,
            id: "xai.grok-4.3",
            extra: extra
          })

        {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
        assert Request.build_uri(request).path == "/openai/v1/responses"
      end

      {:ok, model} =
        ReqLLM.model(%{
          provider: :amazon_bedrock,
          id: "openai.gpt-oss-120b",
          extra: %{"provider" => %{"shape" => "responses"}}
        })

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      assert Request.build_uri(request).path == "/v1/chat/completions"
    end

    test "constrains object requests with a strict schema on both Mantle transports", %{
      context: context,
      opts: opts,
      gpt_5: model
    } do
      {:ok, compiled_schema} =
        ReqLLM.Schema.compile(location: [type: :string, required: true])

      opts = Keyword.merge(opts, operation: :object, compiled_schema: compiled_schema)
      stream_opts = Keyword.put(opts, :stream, true)
      {:ok, request} = AmazonBedrock.prepare_request(:object, model, context, opts)
      {:ok, stream} = AmazonBedrock.prepare_request(:object, model, context, stream_opts)

      for body <- [request.body, stream.body] do
        body = Jason.decode!(body)
        assert [tool] = body["tools"]
        assert tool["name"] == "structured_output"
        assert tool["strict"] == true
        assert tool["parameters"]["properties"]["location"]["type"] == "string"
        assert tool["parameters"]["required"] == ["location"]
        assert tool["parameters"]["additionalProperties"] == false
        assert body["tool_choice"] == %{"type" => "function", "name" => "structured_output"}
        assert body["parallel_tool_calls"] == false
      end

      payload = %{
        "id" => "resp_object",
        "status" => "completed",
        "output" => [
          %{
            "type" => "function_call",
            "call_id" => "call_object",
            "name" => "structured_output",
            "arguments" => ~s({"location":"Boston"})
          }
        ]
      }

      assert {:ok, response} =
               AmazonBedrock.decode_response(request, Helpers.http_response(200, payload))

      assert response.object == %{"location" => "Boston"}
      assert response.model == "openai.gpt-5.6-terra"
      assert Request.get_private(request, :compiled_schema) == compiled_schema
    end

    test "disables Responses storage by default and accepts explicit storage options", %{
      context: context,
      opts: opts,
      gpt_5: model
    } do
      for store <- [:default, false, true] do
        provider_opts = opts[:provider_options]

        provider_opts =
          if store == :default, do: provider_opts, else: Keyword.put(provider_opts, :store, store)

        opts = Keyword.put(opts, :provider_options, provider_opts)
        stream_opts = Keyword.put(opts, :stream, true)
        expected_store = store == true

        {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
        {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)

        assert Helpers.decoded_request_body(request)["store"] == expected_store
        assert Helpers.decoded_request_body(stream)["store"] == expected_store
      end
    end

    test "decodes runtime GPT-5 chat deltas through the runtime parser", %{
      context: context,
      opts: opts,
      gpt_5: model
    } do
      opts = opts |> Keyword.delete(:provider_options) |> Keyword.put(:stream, true)
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      assert Request.build_uri(request).path ==
               "/model/openai.gpt-5.6-terra/invoke-with-response-stream"

      assert Map.has_key?(Helpers.decoded_request_body(request), "messages")

      delta = %{
        "object" => "chat.completion.chunk",
        "choices" => [%{"index" => 0, "delta" => %{"content" => "Hello"}}]
      }

      payload = Jason.encode!(%{"bytes" => Base.encode64(Jason.encode!(delta))})
      parser = AmazonBedrock.stream_protocol_parser(model, opts)
      assert {:ok, [event], <<>>} = parser.(build_aws_event_stream_message(payload), nil)

      for event <- [event, %{data: event}] do
        assert {[%ReqLLM.StreamChunk{type: :content, text: "Hello"}], nil} =
                 AmazonBedrock.decode_stream_event(event, model, nil)
      end
    end

    test "preserves Anthropic token parameters on both Mantle transports", %{
      context: context,
      opts: opts,
      claude: model
    } do
      opts = Keyword.put(opts, :max_tokens, 400)
      stream_opts = Keyword.put(opts, :stream, true)

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      body = Helpers.decoded_request_body(request)

      assert body["max_tokens"] == 400
      refute Map.has_key?(body, "max_completion_tokens")

      {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
      body = Helpers.decoded_request_body(stream)

      assert body["max_tokens"] == 400
      refute Map.has_key?(body, "max_completion_tokens")
    end

    test "keeps a top-level service_tier on both Mantle transports", %{
      context: context,
      opts: opts,
      gpt_oss: model
    } do
      opts = Keyword.put(opts, :service_tier, "flex")
      stream_opts = Keyword.put(opts, :stream, true)

      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      body = Helpers.decoded_request_body(request)

      assert Request.build_uri(request).path == "/v1/chat/completions"
      assert body["service_tier"] == "flex"
      refute Map.has_key?(body, "serviceTier")

      {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
      body = Helpers.decoded_request_body(stream)

      assert Request.build_uri(stream).path == "/v1/chat/completions"
      assert body["service_tier"] == "flex"
      refute Map.has_key?(body, "serviceTier")
    end

    test "mantle_base_path overrides the base picked from the model id", %{
      context: context,
      opts: opts,
      gpt_oss: gpt_oss
    } do
      {:ok, gpt_5} = ReqLLM.model(%{provider: :amazon_bedrock, id: "openai.gpt-5.4"})

      to_openai =
        Keyword.put(opts, :provider_options, endpoint: :mantle, mantle_base_path: "/openai/v1")

      to_v1 = Keyword.put(opts, :provider_options, endpoint: :mantle, mantle_base_path: "/v1")

      {:ok, request} = AmazonBedrock.prepare_request(:chat, gpt_oss, context, to_openai)
      assert Request.build_uri(request).path == "/openai/v1/chat/completions"

      {:ok, request} = AmazonBedrock.prepare_request(:chat, gpt_5, context, to_v1)
      assert Request.build_uri(request).path == "/v1/responses"

      {:ok, stream} =
        AmazonBedrock.prepare_request(
          :chat,
          gpt_oss,
          context,
          Keyword.put(to_openai, :stream, true)
        )

      assert Request.build_uri(stream).path == "/openai/v1/chat/completions"
    end

    test "sends Claude through the Anthropic Messages API", %{
      context: context,
      opts: opts,
      claude: model
    } do
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      uri = Request.build_uri(request)

      assert uri.host == "bedrock-mantle.eu-west-1.api.aws"
      assert uri.path == "/anthropic/v1/messages"
      assert Request.get_private(request, :model_family) == "anthropic"
      assert Request.get_header(request, "anthropic-version") == "2023-06-01"

      body = Helpers.decoded_request_body(request)
      assert body["model"] == "anthropic.claude-3-haiku-20240307-v1:0"
      refute Map.has_key?(body, "anthropic_version")
      assert [%{"role" => "user"}] = body["messages"]
    end

    test "authenticates an API key the way each route expects", %{
      context: context,
      gpt_oss: gpt_oss,
      claude: claude
    } do
      opts = [api_key: "bedrock-key", region: "eu-west-1", provider_options: [endpoint: :mantle]]

      {:ok, chat} = AmazonBedrock.prepare_request(:chat, gpt_oss, context, opts)
      assert {:ok, signed_chat} = Request.run_before_attempt(chat)
      assert Request.get_header(signed_chat, "authorization") == "Bearer bedrock-key"

      {:ok, messages} = AmazonBedrock.prepare_request(:chat, claude, context, opts)
      assert {:ok, signed_messages} = Request.run_before_attempt(messages)
      assert Request.get_header(signed_messages, "x-api-key") == "bedrock-key"
      assert Request.get_header(signed_messages, "authorization") == nil
    end

    test "streams as server-sent events", %{
      context: context,
      opts: opts,
      gpt_oss: gpt_oss,
      claude: claude
    } do
      stream_opts = Keyword.put(opts, :stream, true)
      {:ok, chat} = AmazonBedrock.prepare_request(:chat, gpt_oss, context, stream_opts)
      assert {:ok, signed_chat} = Request.run_before_attempt(chat)
      chat_uri = Request.build_uri(chat)

      assert chat_uri.host == "bedrock-mantle.eu-west-1.api.aws"
      assert chat_uri.path == "/v1/chat/completions"
      assert Request.get_header(signed_chat, "accept") == "text/event-stream"
      assert Request.get_header(signed_chat, "authorization") =~ "AWS4-HMAC-SHA256"
      assert Request.get_header(signed_chat, "authorization") =~ "/bedrock-mantle/aws4_request"
      assert %{"stream" => true} = Helpers.decoded_request_body(chat)

      {:ok, messages} = AmazonBedrock.prepare_request(:chat, claude, context, stream_opts)

      assert Request.build_uri(messages).path == "/anthropic/v1/messages"
      assert Request.get_header(messages, "anthropic-version") == "2023-06-01"

      assert %{"stream" => true, "model" => "anthropic.claude-3-haiku-20240307-v1:0"} =
               Helpers.decoded_request_body(messages)
    end

    test "picks the stream parser from the endpoint", %{gpt_oss: model} do
      sse = AmazonBedrock.stream_protocol_parser(model, provider_options: [endpoint: :mantle])

      assert {:ok, [%{data: ~s({"a":1})}], %ServerSentEvents.Parser{} = state} =
               sse.(~s(data: {"a":1}\n\n), nil)

      assert {:ok, [%{data: ~s({"b":2})}], %ServerSentEvents.Parser{}} =
               sse.(~s(data: {"b":2}\n\n), state)

      event_stream = AmazonBedrock.stream_protocol_parser(model, [])
      assert {:incomplete, <<0, 0>>} = event_stream.(<<0, 0>>, nil)
    end

    test "decodes each Mantle stream wire format", %{
      gpt_oss: gpt_oss,
      gpt_5: gpt_5,
      claude: claude
    } do
      delta = %{data: %{"choices" => [%{"index" => 0, "delta" => %{"content" => "Hi"}}]}}

      assert {[%ReqLLM.StreamChunk{type: :content, text: "Hi"}], nil} =
               AmazonBedrock.decode_stream_event(delta, gpt_oss, nil)

      delta = %{data: %{"event" => "response.output_text.delta", "delta" => "Hi"}}

      assert {[%ReqLLM.StreamChunk{type: :content, text: "Hi"}], _state} =
               AmazonBedrock.decode_stream_event(delta, gpt_5, nil)

      delta = %{
        event: "content_block_delta",
        data: %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "text_delta", "text" => "Hi"}
        }
      }

      assert {[%ReqLLM.StreamChunk{type: :content, text: "Hi"}], _state} =
               AmazonBedrock.decode_stream_event(
                 delta,
                 claude,
                 AmazonBedrock.init_stream_state(claude)
               )
    end

    test "decodes buffered Responses payloads with the routed formatter", %{
      context: context,
      opts: opts,
      gpt_5: model
    } do
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)

      payload = %{
        "id" => "resp_123",
        "model" => "openai.gpt-5.6-terra",
        "status" => "completed",
        "output" => [
          %{
            "type" => "function_call",
            "call_id" => "call_123",
            "name" => "get_weather",
            "arguments" => ~s({"location":"Boston"})
          }
        ],
        "usage" => %{"input_tokens" => 8, "output_tokens" => 12}
      }

      assert {:ok, response} =
               AmazonBedrock.decode_response(request, Helpers.http_response(200, payload))

      assert [tool_call] = response.message.tool_calls
      assert tool_call.id == "call_123"
      assert tool_call.function.name == "get_weather"
    end

    test "sends the project header each bedrock-mantle route takes", %{
      context: context,
      opts: opts,
      gpt_oss: gpt_oss,
      claude: claude
    } do
      opts = put_in(opts, [:provider_options, :project], "proj_abc123")
      stream_opts = Keyword.put(opts, :stream, true)

      {:ok, chat} = AmazonBedrock.prepare_request(:chat, gpt_oss, context, opts)
      assert Request.get_header(chat, "openai-project") == "proj_abc123"

      {:ok, messages} = AmazonBedrock.prepare_request(:chat, claude, context, opts)
      assert Request.get_header(messages, "anthropic-workspace-id") == "proj_abc123"
      assert Request.get_header(messages, "openai-project") == nil

      {:ok, stream} = AmazonBedrock.prepare_request(:chat, gpt_oss, context, stream_opts)
      assert {:ok, signed_stream} = Request.run_before_attempt(stream)
      assert Request.get_header(signed_stream, "openai-project") == "proj_abc123"
      assert Request.get_header(signed_stream, "authorization") =~ "openai-project"
    end

    test "sends no project header off bedrock-mantle", %{
      context: context,
      opts: opts,
      gpt_oss: model
    } do
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
      assert Request.get_header(request, "openai-project") == nil

      runtime = Keyword.put(opts, :provider_options, project: "proj_abc123")
      {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, runtime)
      assert Request.build_uri(request).host == "bedrock-runtime.eu-west-1.amazonaws.com"
      assert Request.get_header(request, "openai-project") == nil
    end
  end

  describe "bedrock-runtime compatible APIs" do
    setup do
      opts = [
        access_key_id: "AKIATEST",
        secret_access_key: "secretTEST",
        region: "eu-west-1",
        provider_options: [runtime_api: :compatible]
      ]

      {:ok, context: Context.new([Context.user("Hello")]), opts: opts}
    end

    test "streams each route as server-sent events on bedrock-runtime", %{
      context: context,
      opts: opts
    } do
      stream_opts = Keyword.put(opts, :stream, true)

      for {id, path} <- [
            {"openai.gpt-oss-120b-1:0", "/openai/v1/chat/completions"},
            {"global.openai.gpt-6-luna", "/openai/v1/responses"},
            {"eu.anthropic.claude-haiku-4-5-20251001-v1:0", "/anthropic/v1/messages"}
          ] do
        {:ok, model} = ReqLLM.model(%{provider: :amazon_bedrock, id: id})

        {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
        uri = Request.build_uri(request)
        assert uri.host == "bedrock-runtime.eu-west-1.amazonaws.com"
        assert uri.path == path

        {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
        assert {:ok, signed_stream} = Request.run_before_attempt(stream)
        stream_uri = Request.build_uri(stream)

        assert {stream_uri.host, stream_uri.path} ==
                 {"bedrock-runtime.eu-west-1.amazonaws.com", path}

        assert Request.get_header(signed_stream, "accept") == "text/event-stream"
        assert Request.get_header(signed_stream, "authorization") =~ "/bedrock/aws4_request"
        assert %{"model" => ^id, "stream" => true} = Helpers.decoded_request_body(stream)

        sse = AmazonBedrock.stream_protocol_parser(model, opts)
        assert {:ok, [%{data: "{}"}], _state} = sse.("data: {}\n\n", nil)
      end
    end

    test "rejects application inference profiles on compatible routes", %{
      context: context,
      opts: opts
    } do
      arn = "arn:aws:bedrock:eu-west-1:123456789012:application-inference-profile/example"

      opts =
        Keyword.update!(opts, :provider_options, &Keyword.put(&1, :inference_profile_arn, arn))

      stream_opts = Keyword.put(opts, :stream, true)

      for id <- [
            "openai.gpt-oss-120b-1:0",
            "global.openai.gpt-6-luna",
            "eu.anthropic.claude-haiku-4-5-20251001-v1:0"
          ] do
        model = ReqLLM.model!(%{provider: :amazon_bedrock, id: id})

        assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
                 AmazonBedrock.prepare_request(:chat, model, context, opts)

        assert Exception.message(error) =~ "inference_profile_arn requires"

        assert {:error, %ReqLLM.Error.Invalid.Parameter{} = stream_error} =
                 AmazonBedrock.prepare_request(:chat, model, context, stream_opts)

        assert Exception.message(stream_error) =~ "inference_profile_arn requires"
      end
    end

    test "sends the project header on each route", %{context: context, opts: opts} do
      opts = Keyword.update!(opts, :provider_options, &(&1 ++ [project: "default"]))
      stream_opts = Keyword.put(opts, :stream, true)

      for {id, header} <- [
            {"openai.gpt-oss-120b-1:0", "openai-project"},
            {"global.openai.gpt-6-luna", "openai-project"},
            {"eu.anthropic.claude-haiku-4-5-20251001-v1:0", "anthropic-workspace-id"}
          ] do
        {:ok, model} = ReqLLM.model(%{provider: :amazon_bedrock, id: id})

        {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
        assert Request.get_header(request, header) == "default"

        {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
        assert Request.get_header(stream, header) == "default"
      end
    end

    test "sends guardrail headers on each route", %{context: context, opts: opts} do
      opts =
        Keyword.update!(
          opts,
          :provider_options,
          &(&1 ++ [guardrail_identifier: "g1", guardrail_version: "DRAFT"])
        )

      stream_opts = Keyword.put(opts, :stream, true)

      for id <- ["openai.gpt-oss-120b-1:0", "eu.anthropic.claude-haiku-4-5-20251001-v1:0"] do
        {:ok, model} = ReqLLM.model(%{provider: :amazon_bedrock, id: id})

        {:ok, request} = AmazonBedrock.prepare_request(:chat, model, context, opts)
        assert Request.get_header(request, "x-amzn-bedrock-guardrailidentifier") == "g1"
        assert Request.get_header(request, "x-amzn-bedrock-guardrailversion") == "DRAFT"

        {:ok, stream} = AmazonBedrock.prepare_request(:chat, model, context, stream_opts)
        assert Request.get_header(stream, "x-amzn-bedrock-guardrailidentifier") == "g1"
      end
    end
  end
end

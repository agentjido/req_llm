defmodule ReqLLM.Providers.Azure.FormatterBoundariesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReqLLM.Providers.Azure

  @base_url "https://my-resource.openai.azure.com/openai"

  describe "Azure.pre_validate_options/3 logprobs" do
    test "drops logprobs with a warning outside Chat Completions" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")

      for operation <- [:embedding, :image] do
        {opts, warnings} =
          Azure.pre_validate_options(operation, model,
            openai_logprobs: true,
            provider_options: [openai_top_logprobs: 2, dimensions: 8]
          )

        refute Keyword.has_key?(opts, :openai_logprobs)
        assert opts[:provider_options] == [dimensions: 8]
        assert [warning] = warnings
        assert warning =~ "logprobs will be ignored"
      end
    end

    test "keeps logprobs on Chat Completions and ignores a disabled flag elsewhere" do
      model = ReqLLM.Test.AzureModelHelpers.traditional_openai_model()

      assert {[provider_options: [openai_logprobs: true]], []} =
               Azure.pre_validate_options(:chat, model, provider_options: [openai_logprobs: true])

      assert {[openai_logprobs: false], []} =
               Azure.pre_validate_options(:embedding, model, openai_logprobs: false)
    end
  end

  describe "Azure.OpenAI formatter" do
    test "pre_validate_options accepts a model ID string" do
      log =
        capture_log(fn ->
          assert {opts, []} =
                   Azure.OpenAI.pre_validate_options(:chat, "gpt-4o",
                     provider_options: [anthropic_prompt_cache: true, service_tier: "priority"]
                   )

          assert opts[:provider_options] == [service_tier: "priority"]
        end)

      assert log =~ "Anthropic-specific"
    end

    test "sends DeepSeek thinking from string-keyed request fields" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hi")])

      body =
        Azure.OpenAI.format_request("deepseek-v3.1", context,
          provider_options: [
            additional_model_request_fields: %{"thinking" => %{"type" => "enabled"}}
          ]
        )

      assert body[:thinking] == %{"type" => "enabled"}
    end

    test "warns when the model does not look OpenAI-compatible" do
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hi")])

      log = capture_log(fn -> Azure.OpenAI.format_request("phi-4", context, []) end)

      assert log =~ "Model 'phi-4' does not appear to be OpenAI-compatible"
    end

    test "extract_usage reports no usage for bodies that are not maps" do
      assert Azure.OpenAI.extract_usage("not a map", nil) == {:error, :no_usage}
      assert Azure.OpenAI.extract_usage(%{"choices" => []}, nil) == {:error, :no_usage}
    end
  end

  describe "Azure.Anthropic formatter" do
    test "warns that a string-keyed json_schema response format is unsupported" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      log =
        capture_log(fn ->
          Azure.Anthropic.pre_validate_options(:chat, model,
            provider_options: [response_format: %{"type" => "json_schema"}]
          )
        end)

      assert log =~ "json_schema is not supported for Claude models on Azure"
    end

    test "parse_response falls back to a generic model id and extracts structured output" do
      body = %{
        "id" => "msg_1",
        "type" => "message",
        "role" => "assistant",
        "content" => [
          %{
            "type" => "tool_use",
            "id" => "toolu_1",
            "name" => "structured_output",
            "input" => %{"name" => "Ada"}
          }
        ],
        "stop_reason" => "tool_use",
        "usage" => %{"input_tokens" => 5, "output_tokens" => 3}
      }

      model = %LLMDB.Model{provider: :azure, id: nil}

      assert {:ok, response} = Azure.Anthropic.parse_response(body, model, operation: :object)
      assert response.model == "azure-anthropic"
      assert response.object == %{"name" => "Ada"}
    end

    test "decode_stream_event/2 decodes Anthropic SSE events" do
      model = ReqLLM.Test.AzureModelHelpers.chat_model("claude-3-5-sonnet-20241022")

      event = %{
        data: %{
          "type" => "content_block_delta",
          "index" => 0,
          "delta" => %{"type" => "text_delta", "text" => "Hi"}
        }
      }

      assert [%ReqLLM.StreamChunk{type: :content, text: "Hi"}] =
               Azure.Anthropic.decode_stream_event(event, model)
    end

    test "rejects embedding requests" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               Azure.Anthropic.format_embedding_request("claude-3-5-sonnet", "text", [])

      assert message =~ "do not support embeddings"
    end
  end

  describe "Azure.ResponsesAPI formatter" do
    test "format_compact_request sends the deployment ID and the context as input" do
      context =
        ReqLLM.Context.new([ReqLLM.Context.system("Be brief"), ReqLLM.Context.user("Summarize")])

      model = %LLMDB.Model{provider: :azure, id: "gpt-5.4", provider_model_id: "gpt-5.4"}

      body =
        Azure.ResponsesAPI.format_compact_request("my-deployment", context,
          provider_options: [],
          req_llm_model: model
        )

      assert body["model"] == "my-deployment"

      assert body["input"] == [
               %{
                 "role" => "system",
                 "content" => [%{"type" => "input_text", "text" => "Be brief"}]
               },
               %{
                 "role" => "user",
                 "content" => [%{"type" => "input_text", "text" => "Summarize"}]
               }
             ]
    end

    test "decode_stream_event/2 returns the decoded chunks" do
      model = %LLMDB.Model{provider: :azure, id: "gpt-5.4"}
      event = %{data: %{"type" => "response.output_text.delta", "delta" => "Hi"}}

      assert [%ReqLLM.StreamChunk{type: :content, text: "Hi"}] =
               Azure.ResponsesAPI.decode_stream_event(event, model)
    end

    test "extract_usage prefers top-level reasoning tokens" do
      body = %{
        "usage" => %{
          "input_tokens" => 7,
          "output_tokens" => 9,
          "reasoning_tokens" => 4,
          "output_tokens_details" => %{"reasoning_tokens" => 1}
        }
      }

      assert {:ok, usage} = Azure.ResponsesAPI.extract_usage(body, nil)
      assert usage.reasoning_tokens == 4
      assert usage.total_tokens == 16
    end

    test "rejects embedding requests" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               Azure.ResponsesAPI.format_embedding_request("gpt-5.4", "text", [])

      assert message =~ "do not support embeddings"
    end
  end

  describe "Azure provider" do
    test "rejects operations it does not implement" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               Azure.prepare_request(:rerank, model, "Hello", base_url: @base_url)

      assert message =~ "operation: :rerank not supported"
    end

    test "attach refuses models from another provider" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o")

      assert_raise ReqLLM.Error.Invalid.Provider, fn ->
        Azure.attach(Req.new(), model, api_key: "test-key", base_url: @base_url)
      end
    end

    test "drops service_tier for model families that do not support it" do
      {:ok, model} = ReqLLM.model("azure:deepseek-v3.1")

      log =
        capture_log(fn ->
          {:ok, request} =
            Azure.prepare_request(:chat, model, "Hello",
              deployment: "deepseek",
              base_url: "https://my-resource.services.ai.azure.com",
              api_key: "test-key",
              provider_options: [service_tier: "priority"]
            )

          body = request |> Azure.encode_body() |> ReqLLM.Test.Helpers.json_body()
          refute Map.has_key?(body, "service_tier")
        end)

      assert log =~ "service_tier is only supported for OpenAI models"
    end

    test "object requests keep caller tools after the structured output tool" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")
      {:ok, compiled_schema} = ReqLLM.Schema.compile(name: [type: :string, required: true])

      lookup =
        ReqLLM.Tool.new!(
          name: "lookup",
          description: "Look up a record",
          parameter_schema: [id: [type: :string]],
          callback: fn _ -> {:ok, "ok"} end
        )

      {:ok, request} =
        Azure.prepare_request(:object, model, "Who?",
          base_url: @base_url,
          deployment: "gpt-4o",
          api_key: "test-key",
          compiled_schema: compiled_schema,
          tools: [lookup]
        )

      assert Enum.map(request.options[:tools], & &1.name) == ["structured_output", "lookup"]
    end

    test "extract_usage returns Decisions usage for evaluation models" do
      model = %LLMDB.Model{
        provider: :azure,
        id: "decision-model",
        capabilities: %{evaluate: true}
      }

      usage = %{"input_tokens" => 3, "output_tokens" => 1}

      assert Azure.extract_usage(%{"answers" => [], "usage" => usage}, model) == {:ok, usage}
    end
  end

  describe "Azure.decode_response/1 error messages" do
    test "reads the message from each supported error shape" do
      {:ok, model} = ReqLLM.model("azure:gpt-4o")

      request =
        Azure.attach(Req.new(url: "/test", method: :post), model,
          api_key: "test-key",
          base_url: @base_url
        )

      for {body, reason} <- [
            {%{"error" => "quota exceeded"}, "quota exceeded"},
            {%{"message" => "service unavailable"}, "service unavailable"},
            {%{"detail" => "x"}, ~s(Azure API error: %{"detail" => "x"})},
            {"upstream timeout", "upstream timeout"},
            {nil, "Azure API error"}
          ] do
        {_req, error} = Azure.decode_response({request, %Req.Response{status: 503, body: body}})
        assert %ReqLLM.Error.API.Response{status: 503, reason: ^reason} = error
      end
    end
  end
end

defmodule ReqLLM.Providers.AlibabaContract do
  defmacro __using__(opts) do
    provider = Keyword.fetch!(opts, :provider)
    provider_id = Keyword.fetch!(opts, :provider_id)
    search_strategy = Keyword.fetch!(opts, :search_strategy)
    thinking_budget = Keyword.fetch!(opts, :thinking_budget)
    repetition_penalty = Keyword.fetch!(opts, :repetition_penalty)

    quote do
      use ReqLLM.ProviderCase, provider: unquote(provider), async: true

      @provider unquote(provider)
      @provider_id unquote(provider_id)
      @search_strategy unquote(search_strategy)
      @thinking_budget unquote(thinking_budget)
      @repetition_penalty unquote(repetition_penalty)

      defp model_fixture do
        ReqLLM.model!(%{provider: @provider_id, id: "qwen-plus"})
      end

      describe "provider contract" do
        test "provider schema includes DashScope-specific options" do
          schema_keys = @provider.provider_schema().schema |> Keyword.keys()

          expected_keys = [
            :enable_search,
            :search_options,
            :enable_thinking,
            :thinking_budget,
            :repetition_penalty,
            :enable_code_interpreter,
            :vl_high_resolution_images,
            :incremental_output
          ]

          for key <- expected_keys do
            assert key in schema_keys, "Expected #{key} in provider schema"
          end
        end
      end

      describe "request preparation & pipeline wiring" do
        test "prepare_request preserves DashScope provider options for encoding" do
          model = model_fixture()

          {:ok, request} =
            @provider.prepare_request(:chat, model, "Hello world",
              provider_options: [enable_search: true, enable_thinking: true]
            )

          assert request.private[:options][:dashscope_parameters] == %{
                   enable_search: true,
                   enable_thinking: true
                 }

          decoded = decoded_request_body(request)

          assert decoded["enable_search"] == true
          assert decoded["enable_thinking"] == true
        end

        test "prepare_request for :object includes response_format in final http request" do
          model = model_fixture()

          {:ok, compiled_schema} =
            ReqLLM.Schema.compile(
              name: [type: :string, required: true],
              age: [type: :integer]
            )

          {:ok, request} =
            @provider.prepare_request(:object, model, "Generate a person",
              compiled_schema: Map.put(compiled_schema, :name, "person_schema")
            )

          decoded = decoded_request_body(request)

          assert decoded["response_format"]["type"] == "json_schema"
          assert decoded["response_format"]["json_schema"]["name"] == "person_schema"
          assert decoded["response_format"]["json_schema"]["strict"] == true

          assert decoded["response_format"]["json_schema"]["schema"]["additionalProperties"] ==
                   false

          assert Enum.sort(decoded["response_format"]["json_schema"]["schema"]["required"]) ==
                   ["age", "name"]
        end

        test "rejects unsupported operations" do
          model = model_fixture()
          prompt = "Hello world"

          {:error, error} = @provider.prepare_request(:unsupported, model, prompt, [])
          assert %ReqLLM.Error.Invalid.Parameter{} = error
        end
      end

      describe "translate_options/3" do
        test "extracts DashScope-specific options into dashscope_parameters" do
          opts = [
            enable_search: true,
            enable_thinking: true,
            temperature: 0.7
          ]

          {translated, warnings} = @provider.translate_options(:chat, nil, opts)

          assert warnings == []

          assert translated[:dashscope_parameters] == %{
                   enable_search: true,
                   enable_thinking: true
                 }

          assert translated[:temperature] == 0.7
          refute Keyword.has_key?(translated, :enable_search)
          refute Keyword.has_key?(translated, :enable_thinking)
        end

        test "handles all DashScope-specific options" do
          opts = [
            enable_search: true,
            search_options: %{search_strategy: @search_strategy, enable_source: true},
            enable_thinking: true,
            thinking_budget: @thinking_budget,
            repetition_penalty: @repetition_penalty,
            enable_code_interpreter: true,
            vl_high_resolution_images: true,
            incremental_output: true
          ]

          {translated, warnings} = @provider.translate_options(:chat, nil, opts)

          assert warnings == []
          dashscope_params = translated[:dashscope_parameters]
          assert dashscope_params[:enable_search] == true

          assert dashscope_params[:search_options] == %{
                   search_strategy: @search_strategy,
                   enable_source: true
                 }

          assert dashscope_params[:enable_thinking] == true
          assert dashscope_params[:thinking_budget] == @thinking_budget
          assert dashscope_params[:repetition_penalty] == @repetition_penalty
          assert dashscope_params[:enable_code_interpreter] == true
          assert dashscope_params[:vl_high_resolution_images] == true
          assert dashscope_params[:incremental_output] == true
        end

        test "passes through non-DashScope options unchanged" do
          opts = [
            temperature: 0.7,
            max_tokens: 100,
            top_p: 0.9,
            seed: 42
          ]

          {translated, warnings} = @provider.translate_options(:chat, nil, opts)

          assert warnings == []
          assert translated[:temperature] == 0.7
          assert translated[:max_tokens] == 100
          assert translated[:top_p] == 0.9
          assert translated[:seed] == 42
          refute Keyword.has_key?(translated, :dashscope_parameters)
        end

        test "filters out nil DashScope option values" do
          opts = [
            enable_search: nil,
            enable_thinking: true,
            temperature: 0.5
          ]

          {translated, _warnings} = @provider.translate_options(:chat, nil, opts)

          dashscope_params = translated[:dashscope_parameters]
          refute Map.has_key?(dashscope_params, :enable_search)
          assert dashscope_params[:enable_thinking] == true
        end

        test "returns no dashscope_parameters when no DashScope options provided" do
          opts = [temperature: 0.7, max_tokens: 100]

          {translated, warnings} = @provider.translate_options(:chat, nil, opts)

          assert warnings == []
          refute Keyword.has_key?(translated, :dashscope_parameters)
          assert translated[:temperature] == 0.7
          assert translated[:max_tokens] == 100
        end
      end

      describe "body encoding" do
        test "build_body with minimal context" do
          model = model_fixture()
          context = context_fixture()

          body = @provider.build_body(:chat, model, context, stream: false)
          assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
          decoded = decoded_request_body(body)

          assert decoded["model"] == "qwen-plus"
          assert is_list(decoded["messages"])
          assert decoded["stream"] == false
          refute Map.has_key?(decoded, "enable_search")
          refute Map.has_key?(decoded, "enable_thinking")
        end

        test "build_body with search parameters" do
          model = model_fixture()
          context = context_fixture()

          body =
            @provider.build_body(:chat, model, context,
              stream: false,
              dashscope_parameters: %{
                enable_search: true,
                search_options: %{search_strategy: @search_strategy, enable_source: true}
              }
            )

          assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
          decoded = decoded_request_body(body)

          assert decoded["enable_search"] == true
          assert Map.has_key?(decoded, "search_options")
          search_opts = decoded["search_options"]
          assert search_opts["search_strategy"] == @search_strategy
          assert search_opts["enable_source"] == true
        end

        test "build_body with thinking parameters" do
          model = model_fixture()
          context = context_fixture()

          body =
            @provider.build_body(:chat, model, context,
              stream: false,
              dashscope_parameters: %{
                enable_thinking: true,
                thinking_budget: @thinking_budget
              }
            )

          assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
          decoded = decoded_request_body(body)

          assert decoded["enable_thinking"] == true
          assert decoded["thinking_budget"] == @thinking_budget
        end

        test "build_body with top_k sampling" do
          model = model_fixture()
          context = context_fixture()

          body = @provider.build_body(:chat, model, context, stream: false, top_k: 50)
          assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
          decoded = decoded_request_body(body)

          assert decoded["top_k"] == 50
        end

        test "build_body with tools and DashScope parameters" do
          model = model_fixture()
          context = context_fixture()

          tool =
            ReqLLM.Tool.new!(
              name: "search_tool",
              description: "Search the web",
              parameter_schema: [query: [type: :string, required: true]],
              callback: fn _ -> {:ok, "result"} end
            )

          body =
            @provider.build_body(:chat, model, context,
              stream: false,
              tools: [tool],
              dashscope_parameters: %{
                enable_search: true,
                repetition_penalty: @repetition_penalty
              }
            )

          decoded = decoded_request_body(body)

          assert is_list(decoded["tools"])
          assert decoded["enable_search"] == true
          assert decoded["repetition_penalty"] == @repetition_penalty
        end
      end

      describe "streaming request encoding" do
        test "prepare_request streaming translates DashScope options before encoding" do
          model = model_fixture()
          context = context_fixture()

          {:ok, request} =
            @provider.prepare_request(:chat, model, context,
              stream: true,
              enable_search: true,
              enable_thinking: true,
              incremental_output: true,
              top_k: 50
            )

          decoded = decoded_request_body(request)

          assert decoded["enable_search"] == true
          assert decoded["enable_thinking"] == true
          assert decoded["incremental_output"] == true
          assert decoded["top_k"] == 50
          assert decoded["stream"] == true
        end

        test "prepare_request streaming honors nested provider_options" do
          model = model_fixture()
          context = context_fixture()

          {:ok, request} =
            @provider.prepare_request(:chat, model, context,
              stream: true,
              provider_options: [
                enable_search: true,
                enable_thinking: true,
                incremental_output: true
              ],
              top_k: 50
            )

          decoded = decoded_request_body(request)

          assert decoded["enable_search"] == true
          assert decoded["enable_thinking"] == true
          assert decoded["incremental_output"] == true
          assert decoded["top_k"] == 50
          assert decoded["stream"] == true
        end
      end

      describe "response decoding" do
        test "decode_stream_event handles streaming chunks" do
          model = model_fixture()

          events = [
            %{data: %{"choices" => [%{"delta" => %{"content" => "Hello"}}]}},
            %{data: %{"choices" => [%{"delta" => %{"content" => " world"}}]}},
            %{data: %{"choices" => [%{"finish_reason" => "stop"}]}},
            %{data: "[DONE]"}
          ]

          chunks = Enum.flat_map(events, &@provider.decode_stream_event(&1, model))

          assert [
                   %ReqLLM.StreamChunk{type: :content, text: "Hello"},
                   %ReqLLM.StreamChunk{type: :content, text: " world"},
                   %ReqLLM.StreamChunk{type: :meta, metadata: %{finish_reason: :stop}},
                   %ReqLLM.StreamChunk{type: :meta, metadata: %{terminal?: true}}
                 ] = chunks
        end

        test "decode_response handles API errors" do
          error_body = %{
            "error" => %{
              "message" => "Invalid API key",
              "type" => "authentication_error"
            }
          }

          mock_resp = http_response(401, error_body)
          mock_req = http_request(private: %{context: context_fixture(), model: model_fixture()})

          assert {:error, %ReqLLM.Error.API.Response{} = error} =
                   @provider.decode_response(mock_req, mock_resp)

          assert error.status == 401
        end
      end
    end
  end
end

defmodule ReqLLM.Providers.AlibabaTest do
  use ReqLLM.Providers.AlibabaContract,
    provider: ReqLLM.Providers.Alibaba,
    provider_id: :alibaba,
    search_strategy: "agent",
    thinking_budget: 4096,
    repetition_penalty: 1.1
end

defmodule ReqLLM.Providers.AlibabaCNTest do
  use ReqLLM.Providers.AlibabaContract,
    provider: ReqLLM.Providers.AlibabaCN,
    provider_id: :alibaba_cn,
    search_strategy: "agent_max",
    thinking_budget: 8192,
    repetition_penalty: 1.2
end

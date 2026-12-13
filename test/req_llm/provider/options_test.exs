defmodule ReqLLM.Provider.OptionsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.OpenAI

  # Mock provider for testing - implements minimal Provider behavior
  defmodule MockProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :mock
    def default_base_url, do: "https://api.mock.com"
    def supported_provider_options, do: [:custom_option, :another_option]

    # Provider schema with custom options
    def provider_schema do
      NimbleOptions.new!(
        custom_option: [type: :string, doc: "Custom provider option"],
        another_option: [type: :integer, doc: "Another custom option"]
      )
    end

    # Translation function that renames max_tokens for o1 models
    def translate_options(:chat, %LLMDB.Model{id: <<"o1", _::binary>>}, opts) do
      case Keyword.pop(opts, :max_tokens) do
        {nil, rest} ->
          {rest, []}

        {value, rest} ->
          new_opts = Keyword.put(rest, :max_completion_tokens, value)
          warning = "Renamed :max_tokens to :max_completion_tokens for o1 model"
          {new_opts, [warning]}
      end
    end

    def translate_options(_operation, _model, opts), do: {opts, []}

    def prepare_request(_operation, _model, _input, _opts), do: {:error, :not_implemented}
    def decode_response(_request, _response), do: {:error, :not_implemented}
  end

  # Provider without custom schema for fallback testing
  defmodule SimpleProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :simple
    def default_base_url, do: "https://api.simple.com"
    def supported_provider_options, do: []

    def prepare_request(_operation, _model, _input, _opts), do: {:error, :not_implemented}
    def decode_response(_request, _response), do: {:error, :not_implemented}
  end

  # Provider for testing config-based base_url override
  defmodule BaseURLOverwriteProvider do
    use ReqLLM.Provider,
      id: :url_override,
      default_base_url: "https://example.com"
  end

  defmodule WarningPipelineProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :warning_pipeline
    def default_base_url, do: "https://api.warning-pipeline.test"
    def supported_provider_options, do: []

    def pre_validate_options(_operation, _model, opts) do
      {opts, ["pre-validation warning"]}
    end

    def translate_options(_operation, _model, opts) do
      {opts, ["translation warning"]}
    end

    def prepare_request(_operation, _model, _input, _opts), do: {:error, :not_implemented}
    def decode_response(_request, _response), do: {:error, :not_implemented}
  end

  defmodule UncachedProvider do
    def provider_schema, do: NimbleOptions.new!(custom_option: [type: :string])
  end

  test "compose_schema validates provider options before the first request" do
    schema = Options.compose_schema(Options.generation_schema(), UncachedProvider)
    options = [provider_options: [custom_option: "value"]]

    assert {:ok, validated} = NimbleOptions.validate(options, schema)
    assert validated[:provider_options] == [custom_option: "value"]

    assert {:error, %NimbleOptions.ValidationError{}} =
             NimbleOptions.validate([provider_options: [custom_option: 1]], schema)
  end

  describe "Options.process/4 - core functionality" do
    test "validates and passes through standard generation options" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}
      opts = [temperature: 0.7, max_tokens: 1000]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      assert processed[:max_tokens] == 1000
    end

    test "accepts additive model-call timeout controls" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      assert {:ok, processed} =
               Options.process(MockProvider, :chat, model,
                 connect_timeout: 3_000,
                 receive_timeout: 5_000,
                 total_timeout: 60_000,
                 stream_idle_timeout: 10_000
               )

      assert processed[:connect_timeout] == 3_000
      assert processed[:receive_timeout] == 5_000
      assert processed[:total_timeout] == 60_000
      assert processed[:stream_idle_timeout] == 10_000

      assert {:ok, unlimited} =
               Options.process(MockProvider, :chat, model,
                 receive_timeout: :infinity,
                 total_timeout: :infinity,
                 stream_idle_timeout: :infinity
               )

      assert unlimited[:receive_timeout] == :infinity
      assert unlimited[:total_timeout] == :infinity
      assert unlimited[:stream_idle_timeout] == :infinity
    end

    test "rejects invalid model-call timeout controls" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      for {key, value} <- [
            {:connect_timeout, 0},
            {:receive_timeout, 0},
            {:total_timeout, 0},
            {:total_timeout, -1},
            {:stream_idle_timeout, 0},
            {:stream_idle_timeout, "slow"}
          ] do
        assert {:error, %ReqLLM.Error.Unknown.Unknown{}} =
                 Options.process(MockProvider, :chat, model, [{key, value}])
      end
    end

    test "accepts retry_statuses for chat and rerank" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      for {operation, opts} <- [chat: [], rerank: [query: "q", documents: ["d"]]] do
        assert {:ok, processed} =
                 Options.process(
                   MockProvider,
                   operation,
                   model,
                   [retry_statuses: [429, 529]] ++ opts
                 )

        assert processed[:retry_statuses] == [429, 529]
      end

      assert {:error, %ReqLLM.Error.Unknown.Unknown{}} =
               Options.process(MockProvider, :chat, model, retry_statuses: [0])
    end

    test "returns error for invalid generation options" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}
      opts = [temperature: "invalid"]

      assert {:error, %ReqLLM.Error.Unknown.Unknown{}} =
               Options.process(MockProvider, :chat, model, opts)
    end

    test "handles empty options with defaults" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}
      opts = []

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:stream] == false
      assert processed[:n] == 1
    end

    test "rejects reasoning_summary for providers that do not support it" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}
      opts = [reasoning_summary: "auto"]

      assert {:error, %ReqLLM.Error.Unknown.Unknown{}} =
               Options.process(MockProvider, :chat, model, opts)
    end

    test "validates and auto-hoists reasoning_summary for OpenAI" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")
      opts = [reasoning_summary: "auto"]

      assert {:ok, processed} = Options.process(OpenAI, :chat, model, opts)
      assert processed[:provider_options][:reasoning_summary] == "auto"
    end

    test "validates and auto-hoists reasoning_summary for Azure" do
      {:ok, model} = ReqLLM.model("azure:gpt-5.4")
      opts = [reasoning_summary: "auto", base_url: "https://my-resource.openai.azure.com/openai"]

      assert {:ok, processed} = Options.process(ReqLLM.Providers.Azure, :chat, model, opts)
      assert processed[:provider_options][:reasoning_summary] == "auto"
    end

    test "rejects invalid reasoning_summary values for OpenAI" do
      {:ok, model} = ReqLLM.model("openai:gpt-5")
      opts = [reasoning_summary: :invalid]

      assert {:error, %ReqLLM.Error.Unknown.Unknown{}} =
               Options.process(OpenAI, :chat, model, opts)
    end

    test "does not hoist image schema keys that collide with OpenAI chat options" do
      model = %LLMDB.Model{provider: :openai, id: "dall-e-3"}
      opts = [response_format: :url, context: ReqLLM.Context.new()]

      assert {:ok, processed} = Options.process(OpenAI, :image, model, opts)
      assert processed[:response_format] == :url
      assert processed[:provider_options][:response_format] == nil
    end
  end

  describe "Options.process/4 - provider-specific options" do
    test "validates provider options nested under :provider_options key" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts = [
        temperature: 0.7,
        provider_options: [
          custom_option: "test_value",
          another_option: 42
        ]
      ]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      assert processed[:provider_options][:custom_option] == "test_value"
      assert processed[:provider_options][:another_option] == 42
    end

    test "rejects invalid provider options" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts = [
        temperature: 0.7,
        provider_options: [
          custom_option: "valid",
          another_option: "invalid_type"
        ]
      ]

      assert {:error, %ReqLLM.Error.Unknown.Unknown{}} =
               Options.process(MockProvider, :chat, model, opts)
    end

    test "works with providers that have no custom schema" do
      model = %LLMDB.Model{provider: :simple, id: "test-model"}
      opts = [temperature: 0.7]

      assert {:ok, processed} = Options.process(SimpleProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      refute Keyword.has_key?(processed, :provider_options)
    end

    test "supports nested provider options" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts = [
        temperature: 0.8,
        provider_options: [
          custom_option: "nested_value",
          another_option: 200
        ]
      ]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:temperature] == 0.8
      assert processed[:provider_options][:custom_option] == "nested_value"
      assert processed[:provider_options][:another_option] == 200
    end

    test "supports config-based override of `base_url`" do
      original_env = Application.get_env(:req_llm, :url_override)

      on_exit(fn ->
        if original_env do
          Application.put_env(:req_llm, :url_override, original_env)
        else
          Application.delete_env(:req_llm, :url_override)
        end
      end)

      model = %LLMDB.Model{provider: :url_override, id: "test-model"}
      opts = []
      Application.put_env(:req_llm, :url_override, base_url: "https://overriden.com")

      {:ok, processed} = Options.process(BaseURLOverwriteProvider, :chat, model, opts)

      assert "https://overriden.com" = processed[:base_url]
    end
  end

  describe "Options.process/4 - model options extraction" do
    test "extracts max_tokens from model.limit.output" do
      model = %LLMDB.Model{provider: :mock, id: "test-model", limits: %{output: 4}}
      opts = []

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:max_tokens] == 4
    end

    test "opts take precedence over model.limit.output" do
      model = %LLMDB.Model{provider: :mock, id: "test-model", limits: %{output: 4}}
      opts = [max_tokens: 100]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:max_tokens] == 100
    end

    test "merges model limit.output with other opts" do
      model = %LLMDB.Model{provider: :mock, id: "test-model", limits: %{output: 4}}
      opts = [temperature: 0.7, top_p: 0.9]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:max_tokens] == 4
      assert processed[:temperature] == 0.7
      assert processed[:top_p] == 0.9
    end

    test "handles model without limit.output gracefully" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}
      opts = [temperature: 0.7]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      refute Keyword.has_key?(processed, :max_tokens)
    end

    test "does not extract max_tokens for :video operation" do
      model = %LLMDB.Model{provider: :mock, id: "test-model", limits: %{output: 4}}
      opts = [duration: 5, resolution: "2K"]

      assert {:ok, processed} = Options.process(MockProvider, :video, model, opts)
      refute Keyword.has_key?(processed, :max_tokens)
      assert processed[:duration] == 5
    end

    test "uses provider base_url when model has no base_url" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}
      opts = []

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:base_url] == "https://api.mock.com"
    end

    test "model base_url overrides provider base_url" do
      model = %LLMDB.Model{
        provider: :mock,
        id: "test-model",
        base_url: "http://localhost:8001/v1"
      }

      opts = []

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:base_url] == "http://localhost:8001/v1"
    end

    test "works across different providers" do
      model1 = %LLMDB.Model{provider: :mock, id: "test-model", limits: %{output: 50}}
      assert {:ok, processed1} = Options.process(MockProvider, :chat, model1, [])
      assert processed1[:max_tokens] == 50

      model2 = %LLMDB.Model{provider: :simple, id: "test-model", limits: %{output: 75}}
      assert {:ok, processed2} = Options.process(SimpleProvider, :chat, model2, [])
      assert processed2[:max_tokens] == 75
    end

    test "extraction happens before provider translation" do
      model = %LLMDB.Model{provider: :mock, id: "o1-preview", limits: %{output: 1000}}
      opts = []

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)

      assert processed[:max_completion_tokens] == 1000
      refute Keyword.has_key?(processed, :max_tokens)
    end

    test "does not extract max_tokens: 0 (embedding models)" do
      model = %LLMDB.Model{provider: :mock, id: "embedding-model", limits: %{output: 0}}
      opts = [temperature: 0.5]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)

      refute Keyword.has_key?(processed, :max_tokens)
      assert processed[:temperature] == 0.5
    end

    test "does not synthesize max_tokens when max_completion_tokens is already provided" do
      {:ok, model} = ReqLLM.model("openai:gpt-4.1-mini")

      log =
        capture_log(fn ->
          assert {:ok, processed} =
                   Options.process(OpenAI, :object, model,
                     max_completion_tokens: 123,
                     operation: :object
                   )

          assert processed[:max_completion_tokens] == 123
          refute Keyword.has_key?(processed, :max_tokens)
        end)

      refute log =~ "Renamed :max_tokens to :max_completion_tokens"
    end

    test "does not synthesize max_tokens when max_output_tokens is already provided" do
      model = %LLMDB.Model{provider: :mock, id: "test-model", limits: %{output: 1000}}

      processed =
        Options.put_model_max_tokens_default(
          [max_output_tokens: 123],
          model,
          fallback: 4096
        )

      assert processed[:max_output_tokens] == 123
      refute Keyword.has_key?(processed, :max_tokens)
    end

    test "does not synthesize max_tokens when provider_options already include a token limit" do
      model = %LLMDB.Model{provider: :mock, id: "test-model", limits: %{output: 1000}}

      processed =
        Options.put_model_max_tokens_default(
          [provider_options: [max_completion_tokens: 123]],
          model,
          fallback: 4096
        )

      assert processed[:provider_options][:max_completion_tokens] == 123
      refute Keyword.has_key?(processed, :max_tokens)

      processed =
        Options.put_model_max_tokens_default(
          [provider_options: %{"max_output_tokens" => 456}],
          model,
          fallback: 4096
        )

      assert processed[:provider_options]["max_output_tokens"] == 456
      refute Keyword.has_key?(processed, :max_tokens)
    end

    test "public max token default helper uses metadata before fallback" do
      model = %LLMDB.Model{provider: :mock, id: "test-model", limits: %{output: 1000}}

      assert Options.put_model_max_tokens_default([], model, fallback: 4096)[:max_tokens] == 1000

      fallback_model = %LLMDB.Model{provider: :mock, id: "fallback-model"}

      assert Options.put_model_max_tokens_default([], fallback_model, fallback: 4096)[:max_tokens] ==
               4096
    end

    test "process_stream strips prepared request options before validation" do
      model = %LLMDB.Model{provider: :mock, id: "test-model", limits: %{output: 1000}}
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      processed =
        Options.process_stream!(
          MockProvider,
          :chat,
          model,
          context,
          auth: {:bearer, "token"},
          finch: ReqLLM.Finch,
          json: %{},
          model: model,
          model_family: "anthropic",
          response_formatter: ReqLLM.Providers.AmazonBedrock.Anthropic,
          retry: :transient,
          temperature: 0.3
        )

      assert processed[:context] == context
      assert processed[:stream] == true
      assert processed[:max_tokens] == 1000
      assert processed[:temperature] == 0.3
      refute Keyword.has_key?(processed, :model_family)
      refute Keyword.has_key?(processed, :response_formatter)
      refute Keyword.has_key?(processed, :auth)
      refute Keyword.has_key?(processed, :json)
      refute Keyword.has_key?(processed, :retry)
    end

    test "process_stream defaults direct adaptive thinking display to summarized" do
      {:ok, model} = ReqLLM.model("anthropic:claude-opus-4-8")
      context = ReqLLM.Context.new([ReqLLM.Context.user("Hello")])

      processed =
        Options.process_stream!(
          ReqLLM.Providers.Anthropic,
          :chat,
          model,
          context,
          thinking: %{type: "adaptive"},
          output_config: %{effort: "low"},
          top_p: 0.5,
          temperature: 0.0
        )

      assert processed[:thinking] == %{type: "adaptive", display: "summarized"}
      assert processed[:output_config] == %{effort: "low"}
      assert processed[:stream] == true
      refute Keyword.has_key?(processed, :top_p)
      refute Keyword.has_key?(processed, :temperature)
    end

    test "accepts max_output_tokens for responses-style providers" do
      {:ok, openai_model} = ReqLLM.model("openai:gpt-4o")

      assert {:ok, processed} =
               Options.process(OpenAI, :chat, openai_model, max_output_tokens: 123)

      assert processed[:max_output_tokens] == 123
      refute Keyword.has_key?(processed, :max_tokens)

      azure_model = %LLMDB.Model{provider: :azure, id: "gpt-4o", limits: %{output: 1000}}

      assert {:ok, processed} =
               Options.process(ReqLLM.Providers.Azure, :chat, azure_model, max_output_tokens: 456)

      assert processed[:max_output_tokens] == 456
      refute Keyword.has_key?(processed, :max_tokens)

      xai_model = %LLMDB.Model{provider: :xai, id: "grok-4", limits: %{output: 1000}}

      assert {:ok, processed} =
               Options.process(ReqLLM.Providers.XAI, :chat, xai_model, max_output_tokens: 789)

      assert processed[:max_output_tokens] == 789
      refute Keyword.has_key?(processed, :max_tokens)
    end
  end

  describe "Options.process/4 - http_options handling" do
    test "preserves http_options for ReqLLM.HTTP.Client" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts = [
        temperature: 0.7,
        http_options: [
          receive_timeout: 60_000,
          max_retries: 5
        ]
      ]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      assert processed[:http_options][:receive_timeout] == 60_000
      assert processed[:http_options][:max_retries] == 5
    end

    test "normalizes map http_options into a keyword list" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts = [
        temperature: 0.7,
        http_options: %{receive_timeout: 15_000}
      ]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      assert processed[:http_options] == [receive_timeout: 15_000]
    end

    test "handles missing http_options gracefully" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}
      opts = [temperature: 0.7]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      refute Keyword.has_key?(processed, :http_options)
    end

    test "the direct OpenAI HTTP compatibility check accepts omitted options" do
      assert :ok = OpenAI.validate_http_options(nil)

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               OpenAI.validate_http_options(req_http_options: [])
    end

    test "rejects removed req_http_options with actionable error" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: msg}} =
               Options.process(MockProvider, :chat, model,
                 temperature: 0.7,
                 req_http_options: [timeout: 60_000]
               )

      assert msg =~ ":req_http_options was removed"
      assert msg =~ ":http_options"
    end
  end

  defmodule ProviderOptionsTranslator do
    @behaviour ReqLLM.Provider

    def provider_id, do: :translator
    def default_base_url, do: "https://api.translator.com"
    def supported_provider_options, do: [:custom_option, :deprecated_option, :removable_option]

    def provider_schema do
      NimbleOptions.new!(
        custom_option: [type: :string, doc: "Custom provider option"],
        deprecated_option: [type: :string, doc: "Will be renamed to new_option"],
        removable_option: [type: :string, doc: "Will be removed during translation"]
      )
    end

    def translate_options(_operation, _model, opts) do
      opts =
        case Keyword.pop(opts, :deprecated_option) do
          {nil, rest} -> rest
          {value, rest} -> Keyword.put(rest, :new_option, "translated_" <> value)
        end

      opts =
        case Keyword.pop(opts, :removable_option) do
          {nil, rest} -> rest
          {_value, rest} -> rest
        end

      opts =
        case Keyword.get(opts, :custom_option) do
          nil -> opts
          value -> Keyword.put(opts, :custom_option, String.upcase(value))
        end

      {opts, []}
    end

    def prepare_request(_operation, _model, _input, _opts), do: {:error, :not_implemented}
    def decode_response(_request, _response), do: {:error, :not_implemented}
  end

  describe "Options.process/4 - translate_options preserves provider_options changes" do
    test "translate_options can modify provider_options values" do
      model = %LLMDB.Model{provider: :translator, id: "test-model"}

      opts = [
        temperature: 0.7,
        provider_options: [custom_option: "lowercase"]
      ]

      assert {:ok, processed} = Options.process(ProviderOptionsTranslator, :chat, model, opts)
      assert processed[:temperature] == 0.7
      assert processed[:provider_options][:custom_option] == "LOWERCASE"
    end

    test "translate_options can remove provider_options keys" do
      model = %LLMDB.Model{provider: :translator, id: "test-model"}

      opts = [
        temperature: 0.7,
        provider_options: [removable_option: "will be removed", custom_option: "keep"]
      ]

      assert {:ok, processed} = Options.process(ProviderOptionsTranslator, :chat, model, opts)
      assert processed[:temperature] == 0.7
      refute Keyword.has_key?(processed[:provider_options], :removable_option)
      assert processed[:provider_options][:custom_option] == "KEEP"
    end

    test "translate_options removes provider_options key when all options removed" do
      model = %LLMDB.Model{provider: :translator, id: "test-model"}

      opts = [
        temperature: 0.7,
        provider_options: [removable_option: "will be removed"]
      ]

      assert {:ok, processed} = Options.process(ProviderOptionsTranslator, :chat, model, opts)
      assert processed[:temperature] == 0.7
      refute Keyword.has_key?(processed, :provider_options)
    end

    test "empty provider_options still works normally" do
      model = %LLMDB.Model{provider: :translator, id: "test-model"}
      opts = [temperature: 0.7]

      assert {:ok, processed} = Options.process(ProviderOptionsTranslator, :chat, model, opts)
      assert processed[:temperature] == 0.7
      refute Keyword.has_key?(processed, :provider_options)
    end

    test "standard options still work normally alongside provider_options" do
      model = %LLMDB.Model{provider: :translator, id: "test-model"}

      opts = [
        temperature: 0.7,
        max_tokens: 1000,
        provider_options: [custom_option: "test"]
      ]

      assert {:ok, processed} = Options.process(ProviderOptionsTranslator, :chat, model, opts)
      assert processed[:temperature] == 0.7
      assert processed[:max_tokens] == 1000
      assert processed[:provider_options][:custom_option] == "TEST"
    end
  end

  describe "Options.process/4 - provider translation" do
    test "applies provider-specific option translation" do
      model = %LLMDB.Model{provider: :mock, id: "o1-preview"}
      opts = [temperature: 0.7, max_tokens: 1000]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)

      assert processed[:temperature] == 0.7
      assert processed[:max_completion_tokens] == 1000
      refute Keyword.has_key?(processed, :max_tokens)
    end

    test "handles translation warnings based on on_unsupported setting" do
      import ExUnit.CaptureLog

      model = %LLMDB.Model{provider: :mock, id: "o1-preview"}
      opts = [max_tokens: 1000, on_unsupported: :warn]

      log_output =
        capture_log(fn ->
          assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
          assert processed[:max_completion_tokens] == 1000
        end)

      assert log_output =~ "Renamed :max_tokens to :max_completion_tokens"
    end

    test "translation works correctly for o1 models" do
      model = %LLMDB.Model{provider: :mock, id: "o1-preview"}

      opts = [
        max_tokens: 1000,
        context: %ReqLLM.Context{messages: []}
      ]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)

      assert processed[:max_completion_tokens] == 1000
      refute Keyword.has_key?(processed, :max_tokens)
      assert %ReqLLM.Context{} = processed[:context]
    end

    test "keeps warning stages ordered and local to one call" do
      model = %LLMDB.Model{provider: :warning_pipeline, id: "test-model"}

      log =
        capture_log([colors: [enabled: false]], fn ->
          assert {:ok, _processed} =
                   Options.process(WarningPipelineProvider, :chat, model, [])
        end)

      assert warning_lines(log) == ["pre-validation warning", "translation warning"]
      refute Process.get(:req_llm_warnings)
    end

    test "does not retain pre-validation warnings after validation fails" do
      model = %LLMDB.Model{provider: :warning_pipeline, id: "test-model"}

      assert {:error, %ReqLLM.Error.Unknown.Unknown{}} =
               Options.process(WarningPipelineProvider, :chat, model, temperature: "invalid")

      refute Process.get(:req_llm_warnings)

      log =
        capture_log([colors: [enabled: false]], fn ->
          assert {:ok, _processed} =
                   Options.process(WarningPipelineProvider, :chat, model, [])
        end)

      assert warning_lines(log) == ["pre-validation warning", "translation warning"]
    end

    test "does not make newly visible pre-validation warnings strict" do
      model = %LLMDB.Model{provider: :warning_pipeline, id: "test-model"}

      assert {:error, %ReqLLM.Error.Validation.Error{} = error} =
               Options.process(WarningPipelineProvider, :chat, model, on_unsupported: :error)

      assert Exception.message(error) =~ "translation warning"
      refute Exception.message(error) =~ "pre-validation warning"
    end
  end

  describe "Options.process/4 - internal keys handling" do
    test "preserves internal keys and bypasses validation" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts = [
        temperature: 0.7,
        http_options: %{unknown: "value"},
        fixture: :test_fixture,
        operation: :embedding,
        text: "input text",
        context: %ReqLLM.Context{messages: []}
      ]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)

      assert processed[:temperature] == 0.7
      assert processed[:http_options] == [unknown: "value"]
      assert processed[:fixture] == :test_fixture
      assert processed[:operation] == :embedding
      assert processed[:text] == "input text"
      assert %ReqLLM.Context{} = processed[:context]
    end

    test "validates context when provided" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      valid_opts = [temperature: 0.7, context: %ReqLLM.Context{messages: []}]
      assert {:ok, processed} = Options.process(MockProvider, :chat, model, valid_opts)
      assert %ReqLLM.Context{} = processed[:context]

      invalid_opts = [temperature: 0.7, context: "invalid"]

      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        Options.process!(MockProvider, :chat, model, invalid_opts)
      end
    end
  end

  describe "Options.process/4 - error handling" do
    test "process/4 returns error tuples while process!/4 raises" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}
      invalid_opts = [temperature: "invalid"]

      assert {:error, %ReqLLM.Error.Unknown.Unknown{}} =
               Options.process(MockProvider, :chat, model, invalid_opts)

      assert_raise NimbleOptions.ValidationError, fn ->
        Options.process!(MockProvider, :chat, model, invalid_opts)
      end
    end
  end

  describe "Options.process/4 - provider key collision detection" do
    # Provider that defines options conflicting with core generation options
    defmodule ConflictingProvider do
      @behaviour ReqLLM.Provider

      def provider_id, do: :conflicting
      def default_base_url, do: "https://api.conflicting.com"
      # These conflict!
      def supported_provider_options, do: [:temperature, :max_tokens]

      # Provider schema with conflicting options
      def provider_schema do
        NimbleOptions.new!(
          temperature: [type: :string, doc: "Conflicting temperature option"],
          max_tokens: [type: :string, doc: "Conflicting max_tokens option"],
          safe_option: [type: :integer, doc: "Non-conflicting option"]
        )
      end

      def prepare_request(_operation, _model, _input, _opts), do: {:error, :not_implemented}
      def decode_response(_request, _response), do: {:error, :not_implemented}
    end

    test "detects when provider options shadow core generation options" do
      model = %LLMDB.Model{provider: :conflicting, id: "test-model"}
      opts = [temperature: 0.7]

      assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
        Options.process!(ConflictingProvider, :chat, model, opts)
      end
    end

    test "provides helpful error message about conflicting keys" do
      model = %LLMDB.Model{provider: :conflicting, id: "test-model"}
      opts = [temperature: 0.7]

      error =
        assert_raise ReqLLM.Error.Invalid.Parameter, fn ->
          Options.process!(ConflictingProvider, :chat, model, opts)
        end

      assert error.parameter =~
               "Provider conflicting defines options that shadow core generation options"

      assert error.parameter =~ "max_tokens, temperature"
      assert error.parameter =~ "Provider-specific options must not conflict"
    end

    test "allows providers with non-conflicting options to work normally" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts = [
        temperature: 0.7,
        provider_options: [custom_option: "test", another_option: 42]
      ]

      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      assert processed[:provider_options][:custom_option] == "test"
    end
  end

  describe "Options.process/4 - enhanced error messages" do
    test "suggests provider_options for unknown options that match provider schema" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts = [
        temperature: 0.7,
        custom_option: "should be nested",
        unknown_option: "totally unknown"
      ]

      case Options.process(MockProvider, :chat, model, opts) do
        {:error,
         %ReqLLM.Error.Unknown.Unknown{error: %NimbleOptions.ValidationError{message: message}}} ->
          assert message =~ "Suggestion: The following options appear to be provider-specific"
          assert message =~ "custom_option"
          assert message =~ "provider_options"

        other ->
          flunk("Expected enhanced validation error, got: #{inspect(other)}")
      end
    end

    test "provides helpful suggestions for similar option names" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts = [
        temperature: 0.7,
        custon_option: "typo in custom_option"
      ]

      case Options.process(MockProvider, :chat, model, opts) do
        {:error,
         %ReqLLM.Error.Unknown.Unknown{error: %NimbleOptions.ValidationError{message: message}}} ->
          assert message =~ "Did you mean one of these provider-specific options"
          assert message =~ "custon_option -> custom_option"

        other ->
          flunk("Expected enhanced validation error, got: #{inspect(other)}")
      end
    end

    test "provides tips for invalid value errors" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}
      opts = [temperature: "invalid"]

      case Options.process(MockProvider, :chat, model, opts) do
        {:error,
         %ReqLLM.Error.Unknown.Unknown{error: %NimbleOptions.ValidationError{message: message}}} ->
          assert message =~ "Tip: Check the documentation for valid parameter ranges"
          assert message =~ "provider_options key"

        other ->
          flunk("Expected enhanced validation error, got: #{inspect(other)}")
      end
    end
  end

  describe "Options.process/4 - embedding operation schema" do
    test "uses embedding schema for :embedding operations" do
      model = %LLMDB.Model{provider: :simple, id: "embedding-model"}
      opts = [dimensions: 512, encoding_format: "float"]

      assert {:ok, processed} = Options.process(SimpleProvider, :embedding, model, opts)
      assert processed[:dimensions] == 512
      assert processed[:encoding_format] == "float"
    end

    test "does not include return_usage in processed embedding transport options" do
      model = %LLMDB.Model{provider: :simple, id: "embedding-model"}
      opts = [dimensions: 512, encoding_format: "float"]

      assert {:ok, processed} = Options.process(SimpleProvider, :embedding, model, opts)
      refute Keyword.has_key?(processed, :return_usage)
    end

    test "rejects generation-specific options for :embedding operations" do
      model = %LLMDB.Model{provider: :simple, id: "embedding-model"}
      opts = [temperature: 0.7]

      assert {:error, _} = Options.process(SimpleProvider, :embedding, model, opts)
    end

    test "accepts embedding options with provider_options" do
      model = %LLMDB.Model{provider: :mock, id: "embedding-model"}

      opts = [
        dimensions: 256,
        provider_options: [custom_option: "test"]
      ]

      assert {:ok, processed} = Options.process(MockProvider, :embedding, model, opts)
      assert processed[:dimensions] == 256
      assert processed[:provider_options][:custom_option] == "test"
    end

    test "uses generation schema for non-embedding operations" do
      model = %LLMDB.Model{provider: :simple, id: "test-model"}
      opts = [temperature: 0.7, max_tokens: 100]

      assert {:ok, processed} = Options.process(SimpleProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      assert processed[:max_tokens] == 100
    end
  end

  describe "Options.process/4 - edge cases" do
    test "handles stream/stream? alias conversion" do
      model = %LLMDB.Model{provider: :mock, id: "test-model"}

      opts_with_alias = [stream?: true, temperature: 0.7]
      assert {:ok, processed} = Options.process(MockProvider, :chat, model, opts_with_alias)
      assert processed[:stream] == true
      refute Keyword.has_key?(processed, :stream?)
    end

    test "handles provider without translate_options callback" do
      model = %LLMDB.Model{provider: :simple, id: "test-model"}
      opts = [temperature: 0.7, max_tokens: 1000]

      assert {:ok, processed} = Options.process(SimpleProvider, :chat, model, opts)
      assert processed[:temperature] == 0.7
      assert processed[:max_tokens] == 1000
    end
  end

  defp warning_lines(log) do
    log
    |> String.split("\n", trim: true)
    |> Enum.filter(&String.ends_with?(&1, "warning"))
    |> Enum.map(&String.replace(&1, ~r/^.*\[warning\] /, ""))
  end

  test "operation defaults keep a caller's limit even for an unknown model" do
    schema =
      Options.common_operation_options(
        exclude: [:fixture],
        receive_timeout_default: 1000,
        receive_timeout_type: :integer
      )

    refute Keyword.has_key?(schema, :fixture)
    assert schema[:receive_timeout][:default] == 1000
    assert schema[:receive_timeout][:type] == :integer
    assert Options.common_operation_options()[:receive_timeout][:type] == :pos_integer

    model = "absent_provider:missing"

    assert Options.put_model_max_tokens_default([], model,
             key: :max_completion_tokens,
             fallback: 12
           ) == [max_completion_tokens: 12]

    for opts <- [[max_output_tokens: 9], [provider_options: [max_tokens: 12]]] do
      assert Options.put_model_max_tokens_default(opts, model, fallback: 23) == opts
    end

    assert Options.put_model_max_tokens_default([], model, fallback: -1) == []
  end

  test "map keys must match the schema and normalize without collisions" do
    for {map, reason} <- [
          {%{"unknown" => true}, "unknown string"},
          {%{1 => true}, "invalid provider option key"},
          {%{"custom_option" => "x", custom_option: "y"}, "duplicate"}
        ] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               Options.normalize_flat_provider_options(MockProvider, provider_options: map)

      assert parameter =~ reason
    end

    assert Options.provider_option([provider_options: %{"custom_option" => "ok"}], :custom_option) ==
             "ok"

    assert {:ok, normalized} =
             Options.normalize_flat_provider_options(MockProvider,
               provider_options: %{"custom_option" => false}
             )

    refute Options.provider_option(normalized, :custom_option, true)

    for invalid <- [nil, ["value"]] do
      assert Options.provider_option([provider_options: invalid], :custom_option, :missing) ==
               :missing
    end
  end

  test "HTTP option normalization drops nil and rejects lists with missing keys" do
    assert Options.normalize_http_options!(http_options: nil, stream: true) == [stream: true]

    assert_raise ReqLLM.Error.Invalid.Parameter, ~r/keyword list or map/, fn ->
      Options.normalize_http_options!(http_options: ["value"])
    end
  end
end

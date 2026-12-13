defmodule ReqLLM.Provider.Options.NamespaceTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ReqLLM.Provider.Options
  alias ReqLLM.Provider.Options.Namespace

  defmodule MockProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :mock_namespace
    def default_base_url, do: "https://mock.namespace.test"
    def supported_provider_options, do: [:custom_option, :another_option, :payload, :dimensions]

    def provider_schema do
      NimbleOptions.new!(
        custom_option: [type: :string],
        another_option: [type: :integer],
        payload: [type: :map],
        dimensions: [type: :pos_integer]
      )
    end

    def prepare_request(_operation, _model, _input, opts), do: {:error, {:captured, opts}}
    def prepare_planned_request(_, _), do: raise("custom provider called through a private API")
    def decode_response(_request, _response), do: {:error, :not_implemented}
  end

  defmodule ProviderNameOptionProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :provider_name_option
    def default_base_url, do: "https://provider-name-option.test"
    def supported_provider_options, do: [:openai]
    def provider_schema, do: NimbleOptions.new!(openai: [type: :any])
    def prepare_request(_operation, _model, _input, _opts), do: {:error, :not_implemented}
    def decode_response(_request, _response), do: {:error, :not_implemented}
  end

  describe "namespace normalization" do
    test "keeps undeclared atom keys in legacy maps and rejects a malformed option list" do
      model = model(:mock_namespace)

      assert {:ok, [provider_options: [legacy: 1]], []} =
               Options.routing_options(MockProvider, :chat, model, provider_options: %{legacy: 1})

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Namespace.normalize(MockProvider, :chat, model, %{})
    end

    test "preserves unambiguous legacy keyword and map containers" do
      model = model(:mock_namespace)

      keyword_opts = [provider_options: [custom_option: "legacy"]]
      map_opts = [provider_options: %{"custom_option" => "legacy"}]

      assert {:ok, ^keyword_opts, []} =
               Namespace.normalize(MockProvider, :chat, model, keyword_opts)

      assert {:ok, ^map_opts, []} = Namespace.normalize(MockProvider, :chat, model, map_opts)
    end

    test "normalizes atom and string provider namespaces to the legacy flat shape" do
      model = model(:mock_namespace)

      assert {:ok, atom_opts, []} =
               Namespace.normalize(MockProvider, :chat, model,
                 provider_options: [mock_namespace: [custom_option: "atom"]]
               )

      assert atom_opts[:provider_options] == [custom_option: "atom"]

      assert {:ok, string_opts, []} =
               Namespace.normalize(MockProvider, :chat, model,
                 provider_options: %{
                   "mock_namespace" => %{"custom_option" => "string"}
                 }
               )

      assert string_opts[:provider_options] == [custom_option: "string"]
    end

    test "uses the same normalization contract across every V1 request operation" do
      operations = [:chat, :object, :embedding, :image, :transcription, :speech, :rerank, :ocr]

      Enum.each(operations, fn operation ->
        assert {:ok, normalized} =
                 Options.normalize_namespaced_provider_options(
                   MockProvider,
                   operation,
                   model(:mock_namespace),
                   provider_options: [mock_namespace: [custom_option: "value"]]
                 )

        assert normalized[:provider_options] == [custom_option: "value"]
      end)
    end

    test "keeps provider-schema keys ahead of namespace detection" do
      model = model(:provider_name_option)
      opts = [provider_options: [openai: [custom: true]]]

      assert {:ok, ^opts, []} =
               Namespace.normalize(ProviderNameOptionProvider, :chat, model, opts)
    end

    test "preserves atom-keyed options for schema-less providers" do
      elevenlabs_model = model(:elevenlabs, "eleven_multilingual_v2")

      assert {:ok, normalized, []} =
               Namespace.normalize(
                 ReqLLM.Providers.ElevenLabs,
                 :speech,
                 elevenlabs_model,
                 provider_options: [
                   elevenlabs: [stability: 0.5, future_voice_setting: true]
                 ]
               )

      assert normalized[:provider_options] == [stability: 0.5, future_voice_setting: true]
    end

    test "rejects foreign provider namespaces before translation" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               Namespace.normalize(MockProvider, :chat, model(:mock_namespace),
                 provider_options: [anthropic: [custom_option: "foreign"]]
               )

      assert Exception.message(error) =~ "namespace :anthropic"
      assert Exception.message(error) =~ "selected provider :mock_namespace"
    end

    test "rejects malformed selected namespaces" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               Namespace.normalize(MockProvider, :chat, model(:mock_namespace),
                 provider_options: [mock_namespace: "invalid"]
               )

      assert Exception.message(error) =~ "must contain a keyword list or map"
    end

    test "rejects unknown and misplaced canonical keys inside a namespace" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = unknown_error} =
               Namespace.normalize(MockProvider, :chat, model(:mock_namespace),
                 provider_options: [mock_namespace: [unknown: true]]
               )

      assert Exception.message(unknown_error) =~ "unknown provider option"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = canonical_error} =
               Namespace.normalize(MockProvider, :chat, model(:mock_namespace),
                 provider_options: [mock_namespace: [temperature: 0.2]]
               )

      assert Exception.message(canonical_error) =~ "temperature"
      assert Exception.message(canonical_error) =~ "top-level"
    end

    test "rejects duplicate selected namespaces and duplicate nested keys" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = container_error} =
               Namespace.normalize(MockProvider, :chat, model(:mock_namespace),
                 provider_options: [mock_namespace: [custom_option: "one"]],
                 provider_options: [mock_namespace: [custom_option: "two"]]
               )

      assert Exception.message(container_error) =~ "provider_options more than once"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = namespace_error} =
               Namespace.normalize(MockProvider, :chat, model(:mock_namespace),
                 provider_options: [
                   mock_namespace: [custom_option: "one"],
                   mock_namespace: [custom_option: "two"]
                 ]
               )

      assert Exception.message(namespace_error) =~ "more than once"

      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = key_error} =
               Namespace.normalize(MockProvider, :chat, model(:mock_namespace),
                 provider_options: [
                   mock_namespace: [custom_option: "one", custom_option: "two"]
                 ]
               )

      assert Exception.message(key_error) =~ "duplicate"
      assert Exception.message(key_error) =~ ":custom_option"
    end
  end

  describe "application, model and caller options" do
    setup do
      old = Application.fetch_env(:req_llm, :mock_namespace)

      on_exit(fn ->
        case old do
          {:ok, config} -> Application.put_env(:req_llm, :mock_namespace, config)
          :error -> Application.delete_env(:req_llm, :mock_namespace)
        end
      end)

      Application.put_env(:req_llm, :mock_namespace, %{
        "provider_options" => %{
          "custom_option" => "app",
          "another_option" => 1,
          "payload" => %{foo: 7}
        }
      })

      :ok
    end

    test "applies each layer in order and keeps explicit top-level values" do
      model = %{
        model(:mock_namespace)
        | extra: %{
            "provider_options" => %{
              "mock_namespace" => %{
                "another_option" => 2,
                "custom_option" => "model",
                "dimensions" => 512
              }
            }
          }
      }

      opts = [dimensions: 128, provider_options: %{"custom_option" => "caller"}]

      assert {:ok, values, [warning]} =
               Options.routing_options(MockProvider, :embedding, model, opts)

      assert values[:dimensions] == 128

      assert Map.new(values[:provider_options]) == %{
               payload: %{foo: 7},
               another_option: 2,
               custom_option: "caller"
             }

      assert warning =~ ":dimensions"

      assert {:ok, _, []} =
               Namespace.normalize(
                 MockProvider,
                 :embedding,
                 model,
                 [on_unsupported: :ignore] ++ opts
               )

      assert {:error, %ReqLLM.Error.Validation.Error{}} =
               Namespace.normalize(
                 MockProvider,
                 :embedding,
                 model,
                 [on_unsupported: :error] ++ opts
               )
    end

    test "keeps the direct defaults and explicit normalization entry points independent" do
      model = model(:mock_namespace)
      opts = [provider_options: %{"mock_namespace" => %{"custom_option" => "request"}}]
      assert {:ok, explicit, []} = Namespace.normalize_explicit(MockProvider, :chat, model, opts)
      assert explicit == [provider_options: [custom_option: "request"]]
      assert {:ok, merged, []} = Options.Defaults.merge(MockProvider, :chat, model, explicit)

      assert Map.new(merged[:provider_options]) == %{
               custom_option: "request",
               another_option: 1,
               payload: %{foo: 7}
             }

      assert {^merged, []} = Namespace.normalize!(MockProvider, :chat, model, opts)
    end

    test "rejects invalid defaults and reports an invalid explicit namespace first" do
      model = %{model(:mock_namespace) | extra: %{provider_options: :bad}}
      assert {:error, invalid} = Namespace.normalize(MockProvider, :chat, model, [])
      assert Exception.message(invalid) =~ "keyword lists or maps"

      assert {:error, foreign} =
               Namespace.normalize(MockProvider, :chat, model, provider_options: [openai: []])

      assert Exception.message(foreign) =~ "namespace :openai"
    end
  end

  describe "precedence and warning policy" do
    test "explicit namespace overrides model defaults and retains unspecified values" do
      model = %{
        model(:mock_namespace)
        | extra: %{provider_options: [custom_option: "default", another_option: 7]}
      }

      opts = [provider_options: %{"mock_namespace" => %{"custom_option" => "request"}}]
      assert {:ok, normalized, []} = Namespace.normalize(MockProvider, :chat, model, opts)
      assert {:ok, processed} = Options.process(MockProvider, :chat, model, normalized)

      assert Map.new(processed[:provider_options]) == %{
               custom_option: "request",
               another_option: 7
             }
    end

    test "namespaced provider values win collisions with mixed legacy values" do
      model = model(:mock_namespace)

      log =
        capture_log(fn ->
          assert {:ok, processed} =
                   Options.process(MockProvider, :chat, model,
                     provider_options: [
                       custom_option: "legacy",
                       mock_namespace: [custom_option: "namespaced", another_option: 2]
                     ]
                   )

          assert processed[:provider_options] == [
                   custom_option: "namespaced",
                   another_option: 2
                 ]
        end)

      assert log =~ "namespaced values took precedence for :custom_option"
    end

    test "explicit canonical values win collisions with namespaced values" do
      model = model(:mock_namespace)

      log =
        capture_log(fn ->
          assert {:ok, processed} =
                   Options.process(MockProvider, :embedding, model,
                     dimensions: 128,
                     provider_options: [mock_namespace: [dimensions: 256]]
                   )

          assert processed[:dimensions] == 128
          assert processed[:provider_options][:dimensions] == 128
        end)

      assert log =~ "explicit top-level canonical options take precedence"
      assert log =~ ":dimensions"
    end

    test "strict policy rejects ambiguous mixed input" do
      assert {:error, %ReqLLM.Error.Validation.Error{} = error} =
               Options.process(MockProvider, :chat, model(:mock_namespace),
                 on_unsupported: :error,
                 provider_options: [
                   custom_option: "legacy",
                   mock_namespace: [custom_option: "namespaced"]
                 ]
               )

      assert Exception.message(error) =~ "namespaced values took precedence"
    end

    test "ignore policy keeps deterministic precedence without logging" do
      log =
        capture_log(fn ->
          assert {:ok, processed} =
                   Options.process(MockProvider, :chat, model(:mock_namespace),
                     on_unsupported: :ignore,
                     provider_options: [
                       custom_option: "legacy",
                       mock_namespace: [custom_option: "namespaced"]
                     ]
                   )

          assert processed[:provider_options][:custom_option] == "namespaced"
        end)

      assert log == ""
    end
  end

  describe "request plan reuse" do
    alias ReqLLM.Operation
    alias ReqLLM.Providers.OpenAI
    alias ReqLLM.RequestPlan

    test "routing and preparation share the same defaults and report a conflict once" do
      model = %{
        model(:openai, "gpt-4o-mini")
        | extra: %{
            provider_options: [
              openai_stream_transport: :websocket,
              openai: [openai_stream_transport: :sse]
            ]
          }
      }

      log =
        capture_log(fn ->
          assert {:ok, input, OpenAI} = Operation.resolve(:chat, model, "hello", [])
          assert {:ok, plan} = RequestPlan.from_input(input, OpenAI, :stream)
          assert plan.transport == :finch
          assert {:ok, values} = Options.process_plan(plan, :chat, plan.options)
          assert values[:openai_stream_transport] == :sse
          refute Keyword.has_key?(values, :resolved_provider_options)
          refute Map.has_key?(RequestPlan.metadata(plan), :resolved_provider_options)
        end)

      assert length(Regex.scan(~r/namespaced values took precedence/, log)) == 1

      assert {:error, %ReqLLM.Error.Validation.Error{}} =
               Operation.resolve(:chat, model, "hello", on_unsupported: :error)
    end

    test "does not reuse options after the provider, model, operation or values change" do
      opts = [provider_options: %{"openai_stream_transport" => :sse}]
      assert {:ok, input, OpenAI} = Operation.resolve(:chat, "openai:gpt-4o-mini", "hello", opts)
      assert {:ok, plan} = RequestPlan.from_input(input, OpenAI, :finch)

      assert {:ok, normalized} = Options.process_plan(plan, :chat, plan.options)
      assert normalized[:openai_stream_transport] == :sse

      changed = %{plan.model | extra: %{provider_options: [openai_json_schema_strict: false]}}
      assert {:ok, updated} = Options.process_plan(%{plan | model: changed}, :chat, plan.options)
      assert updated[:openai_json_schema_strict] == false

      for invalid <- [
            [provider_options: [anthropic: []]],
            plan.options ++ [provider_options: []],
            [provider_options: %{"unknown_private_option" => "secret"}]
          ] do
        assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
                 Options.process_plan(plan, :chat, invalid)

        assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
                 RequestPlan.from_input(%{input | options: invalid}, OpenAI, :stream)
      end

      refute Namespace.resolved?(plan, MockProvider, :chat, plan.model, plan.options)
      refute Namespace.resolved?(plan, OpenAI, :object, plan.model, plan.options)
    end

    test "planned namespaces match direct flat options for chat and object requests" do
      assert {:ok, schema} = ReqLLM.Schema.compile(value: [type: :integer])

      providers =
        ~w(atlascloud cerebras cheaperinference deepseek groq mistral moonshotai nearai uberllm venice vllm)a

      cases =
        Enum.map(providers, &{&1, "offline", []}) ++
          [
            {:openrouter, "openai/gpt-4o-mini",
             [app_title: "example", openrouter_structured_output_mode: :json_schema]},
            {:openrouter, "openai/gpt-4o-mini", [app_referer: "https://example.org"]},
            {:xai, "grok-3", [xai_api: :chat, xai_structured_output_mode: :tool_strict]},
            {:xai, "grok-3", [xai_api: :responses, xai_structured_output_mode: :json_schema]},
            {:github_copilot, "gpt-4o",
             [github_copilot_auth: :token, github_copilot_integration_id: "example"]}
          ]

      for {provider, id, values} <- cases, operation <- [:chat, :object] do
        model = %{model(provider, id) | capabilities: %{json: %{schema: true}}}
        module = ReqLLM.Providers.get!(provider)

        opts = [
          api_key: "offline",
          base_url: "http://127.0.0.1:1",
          max_tokens: 80,
          on_unsupported: :ignore
        ]

        opts =
          if operation == :object, do: Keyword.put(opts, :compiled_schema, schema), else: opts

        direct = Keyword.put(opts, :provider_options, values)
        scoped = Keyword.put(opts, :provider_options, [{provider, values}])

        assert {:ok, raw} = module.prepare_request(operation, model, "hello", direct)
        assert {:ok, planned, _input} = Operation.prepare(operation, model, "hello", scoped)
        assert %{json: body} = planned.options
        assert raw.options.json == body, "different #{operation} request for #{provider}"
        assert raw.headers == planned.headers
        assert raw.url == planned.url
      end
    end

    test "direct object callbacks still select their output mode before model defaults" do
      assert {:ok, schema} = ReqLLM.Schema.compile(value: [type: :integer])

      model = %{
        model(:openai, "gpt-4o-mini")
        | extra: %{provider_options: [openai_structured_output_mode: :json_schema]}
      }

      opts = [api_key: "offline", compiled_schema: schema]
      assert {:ok, plan} = RequestPlan.declared(model, :object, OpenAI, "hello", opts)
      assert plan.options == opts
      assert {:ok, request} = OpenAI.prepare_request(:object, model, "hello", opts)
      assert %{"tool_choice" => _, "tools" => [_]} = request.options.json
    end

    test "a direct provider call reports each namespace conflict once and preserves strict handling" do
      opts = [
        api_key: "offline",
        provider_options: [
          openai_stream_transport: :websocket,
          openai: [openai_stream_transport: :sse]
        ]
      ]

      log =
        capture_log(fn ->
          assert {:ok, _} = OpenAI.prepare_request(:chat, "openai:gpt-4o-mini", "hello", opts)
        end)

      assert length(Regex.scan(~r/namespaced values took precedence/, log)) == 1

      assert {:error, %ReqLLM.Error.Validation.Error{}} =
               OpenAI.prepare_request(
                 :chat,
                 "openai:gpt-4o-mini",
                 "hello",
                 Keyword.put(opts, :on_unsupported, :error)
               )
    end

    test "custom callbacks still receive the caller's flat map" do
      opts = [provider_options: %{"custom_option" => "value"}]

      ReqLLM.Test.ProviderRegistration.register_provider(MockProvider)

      assert {:ok, input, MockProvider} =
               Operation.resolve(:chat, model(:mock_namespace), "hello", opts)

      assert is_nil(input.resolved_provider_options)
      assert {:error, {:captured, ^opts}} = Operation.prepare_plan(input, MockProvider)

      assert {:ok, processed} = Options.process(MockProvider, :chat, input.model, opts)
      assert processed[:custom_option] == "value"
    end
  end

  describe "provider processing and planning" do
    test "accepts flat provider option maps with known string keys" do
      assert {:ok, processed} =
               Options.process(MockProvider, :chat, model(:mock_namespace),
                 provider_options: %{
                   "custom_option" => "map",
                   "another_option" => 7
                 }
               )

      assert processed[:provider_options][:custom_option] == "map"
      assert processed[:provider_options][:another_option] == 7
    end

    test "produces equivalent options for OpenAI, Anthropic, and OpenRouter" do
      cases = [
        {ReqLLM.Providers.OpenAI, model(:openai, "gpt-4.1-mini"), [reasoning_summary: "auto"]},
        {ReqLLM.Providers.Anthropic, model(:anthropic, "claude-sonnet-4-5-20250929"),
         [anthropic_top_k: 20]},
        {ReqLLM.Providers.OpenRouter, model(:openrouter, "openai/gpt-4.1-mini"),
         [openrouter_route: "fallback"]}
      ]

      Enum.each(cases, fn {provider_mod, provider_model, provider_options} ->
        provider = provider_model.provider

        assert {:ok, legacy} =
                 Options.process(provider_mod, :chat, provider_model,
                   provider_options: provider_options
                 )

        assert {:ok, namespaced} =
                 Options.process(provider_mod, :chat, provider_model,
                   provider_options: [{provider, provider_options}]
                 )

        assert comparable_options(namespaced) == comparable_options(legacy)
      end)
    end

    test "uses hosted and compatible provider identities instead of upstream protocols" do
      azure_model = model(:azure, "gpt-4o")
      vertex_model = model(:google_vertex, "gemini-2.5-flash")
      openrouter_model = model(:openrouter, "openai/gpt-4.1-mini")

      assert {:ok, azure_opts, []} =
               Namespace.normalize(ReqLLM.Providers.Azure, :chat, azure_model,
                 provider_options: [azure: [deployment: "deployment"]]
               )

      assert azure_opts[:provider_options] == [deployment: "deployment"]

      assert {:ok, vertex_opts, []} =
               Namespace.normalize(ReqLLM.Providers.GoogleVertex, :chat, vertex_model,
                 provider_options: [google_vertex: [project_id: "project"]]
               )

      assert vertex_opts[:provider_options] == [project_id: "project"]

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Namespace.normalize(ReqLLM.Providers.Azure, :chat, azure_model,
                 provider_options: [openai: [deployment: "deployment"]]
               )

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Namespace.normalize(ReqLLM.Providers.GoogleVertex, :chat, vertex_model,
                 provider_options: [google: [project_id: "project"]]
               )

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Namespace.normalize(ReqLLM.Providers.OpenRouter, :chat, openrouter_model,
                 provider_options: [openai: [openrouter_route: "fallback"]]
               )
    end

    test "makes normalized provider options available to request planning" do
      openai_model = ReqLLM.model!("openai:gpt-4o-mini")

      ws_input = %ReqLLM.RequestPlan.Input{
        operation: :chat,
        model: openai_model,
        input: nil,
        options: [
          stream: true,
          provider_options: [openai: [openai_stream_transport: :websocket]]
        ]
      }

      assert {:ok, plan} =
               ReqLLM.RequestPlan.from_input(
                 ws_input,
                 ReqLLM.Providers.OpenAI,
                 :declared
               )

      assert plan.transport == :websocket
      assert plan.options[:provider_options] == [openai_stream_transport: :websocket]

      assert {:ok, diagnostic} =
               ReqLLM.plan("openai:gpt-4o-mini", :chat,
                 stream: true,
                 provider_options: [openai: [openai_stream_transport: :websocket]]
               )

      assert diagnostic.transport == :websocket
      assert :openai_stream_transport in diagnostic.options.canonical
      refute :openai in diagnostic.options.canonical

      flat_input = %ReqLLM.RequestPlan.Input{
        operation: :chat,
        model: openai_model,
        input: nil,
        options: [provider_options: %{"reasoning_summary" => "auto"}]
      }

      assert {:ok, flat_map_plan} =
               ReqLLM.RequestPlan.from_input(
                 flat_input,
                 ReqLLM.Providers.OpenAI,
                 :declared
               )

      assert flat_map_plan.options[:provider_options] == [reasoning_summary: "auto"]
    end

    test "keeps namespace validation actionable in sanitized planning errors" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{} = error} =
               ReqLLM.plan("openai:gpt-4o-mini", :chat,
                 provider_options: [anthropic: [anthropic_top_k: 20]]
               )

      assert Exception.message(error) =~ "namespace :anthropic"
      assert Exception.message(error) =~ "selected provider :openai"
    end
  end

  defp model(provider, id \\ "model") do
    %LLMDB.Model{provider: provider, id: id}
  end

  defp comparable_options(options) do
    Keyword.drop(options, [:base_url, :telemetry_original_opts])
  end
end

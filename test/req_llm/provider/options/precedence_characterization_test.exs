defmodule ReqLLM.Provider.Options.PrecedenceCharacterizationTest do
  @moduledoc """
  Characterization of how tuple defaults, application and model defaults, flat and
  namespaced provider options, canonical options, stream aliases and Req overrides
  combine, observed through every entry point that applies them.

  These tests record today's behavior, not desired behavior. Several assertions
  document known gaps, such as default-layer warnings that repeat on every pass; a
  change that removes a gap should update the assertion in the same commit.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [with_io: 2]
  import ExUnit.CaptureLog

  alias ReqLLM.Provider.Options
  alias ReqLLM.Provider.Options.Namespace
  alias ReqLLM.RequestPlan

  @moduletag contract: :provider_extension

  @mixed_warning "Mixed legacy flat provider_options with the :precedence_probe namespace; both forms were merged. Prefer provider_options: [precedence_probe: [...]] without flat provider keys."

  defmodule ProbeProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :precedence_probe
    def default_base_url, do: "https://precedence-probe.test"
    def supported_provider_options, do: [:custom_option, :another_option, :payload, :dimensions]

    def provider_schema do
      NimbleOptions.new!(
        custom_option: [type: :string],
        another_option: [type: :integer],
        payload: [type: :map],
        dimensions: [type: :pos_integer]
      )
    end

    def pre_validate_options(operation, model, opts) do
      send(self(), {:callback, :pre_validate_options, operation, model.id, opts})
      opts
    end

    def translate_options(operation, model, opts) do
      send(self(), {:callback, :translate_options, operation, model.id, opts})
      {opts, []}
    end

    def prepare_request(operation, model, context, opts) do
      send(self(), {:callback, :prepare_request, operation, model.id, opts})

      result =
        ReqLLM.Provider.Options.process(
          __MODULE__,
          operation,
          model,
          Keyword.put(opts, :context, context)
        )

      send(self(), {:processed, result})
      {:error, :stop_after_options}
    end

    def attach(request, _model, _opts), do: request
    def encode_body(request), do: request
    def decode_response(response), do: response
  end

  defmodule StatefulSchemaProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :precedence_stateful
    def default_base_url, do: "https://precedence-stateful.test"
    def supported_provider_options, do: [:mode]

    def provider_schema do
      default = if Process.get(:stateful_schema_ready), do: "after", else: "before"
      NimbleOptions.new!(mode: [type: :string, default: default])
    end

    def pre_validate_options(_operation, _model, opts) do
      Process.put(:stateful_schema_ready, true)
      opts
    end

    def translate_options(_operation, _model, opts) do
      send(self(), {:translated, opts})
      opts
    end

    def prepare_request(_operation, _model, _context, _opts), do: {:error, :unused}
    def attach(request, _model, _opts), do: request
    def encode_body(request), do: request
    def decode_response(response), do: response
  end

  setup_all do
    assert {:ok, :precedence_probe} = ReqLLM.Providers.register(ProbeProvider)
    assert {:ok, :precedence_stateful} = ReqLLM.Providers.register(StatefulSchemaProvider)

    on_exit(fn ->
      ReqLLM.Providers.unregister(:precedence_probe)
      ReqLLM.Providers.unregister(:precedence_stateful)
    end)

    :ok
  end

  setup do
    previous = Application.fetch_env(:req_llm, :precedence_probe)
    Application.delete_env(:req_llm, :precedence_probe)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:req_llm, :precedence_probe, value)
        :error -> Application.delete_env(:req_llm, :precedence_probe)
      end
    end)

    %{model: %LLMDB.Model{provider: :precedence_probe, id: "m"}}
  end

  defp put_app_defaults(nil), do: Application.delete_env(:req_llm, :precedence_probe)

  defp put_app_defaults(provider_options),
    do: Application.put_env(:req_llm, :precedence_probe, provider_options: provider_options)

  defp error_message({:error, error}), do: {:error, Exception.message(error)}

  defp warning_count(log), do: log |> String.split("[warning]") |> length() |> Kernel.-(1)

  defp callbacks do
    receive do
      {:callback, name, operation, model_id, opts} ->
        [{name, operation, model_id, opts} | callbacks()]
    after
      0 -> []
    end
  end

  defp callback_inputs(all, name),
    do: for({^name, operation, _model_id, opts} <- all, do: {operation, opts})

  defp generate(model, opts) do
    with_log(fn -> ReqLLM.generate_text(model, "Hello", opts) end)
  end

  describe "caller options over tuple defaults" do
    @tuple {:openai, "gpt-4o-mini",
            [temperature: 0.9, top_p: 0.5, req_http_options: [retry: false, receive_timeout: 5]]}

    test "a caller value replaces the default in place of its own key and keeps the rest" do
      assert ReqLLM.ModelInput.merge_tuple_defaults(@tuple, :chat,
               max_tokens: 4,
               temperature: 0.1
             ) ==
               [
                 top_p: 0.5,
                 req_http_options: [retry: false, receive_timeout: 5],
                 max_tokens: 4,
                 temperature: 0.1
               ]
    end

    test "a caller req_http_options replaces the default value without merging into it" do
      merged =
        ReqLLM.ModelInput.merge_tuple_defaults(@tuple, :chat,
          req_http_options: [headers: [{"x-custom", "1"}]]
        )

      assert merged[:req_http_options] == [headers: [{"x-custom", "1"}]]
      assert merged[:temperature] == 0.9
    end

    test "the warning policy of the caller decides, falling back to the policy in the tuple" do
      tuple = {:openai, "gpt-4o-mini", [on_unsupported: :ignore, unsupported_default: true]}

      {quiet, quiet_io} =
        with_io(:stderr, fn -> ReqLLM.ModelInput.merge_tuple_defaults(tuple, :chat, []) end)

      assert quiet == [on_unsupported: :ignore]
      assert quiet_io == ""

      {_loud, loud_io} =
        with_io(:stderr, fn ->
          ReqLLM.ModelInput.merge_tuple_defaults(tuple, :chat, on_unsupported: :warn)
        end)

      assert loud_io =~ ":unsupported_default is not accepted by this operation"
    end

    test "plan building reports tuple default warnings instead of printing them" do
      tuple = {:openai, "gpt-4o-mini", [temperature: 0.9, unsupported_default: true]}

      {{result, io}, log} =
        with_log(fn ->
          with_io(:stderr, fn -> RequestPlan.build(tuple, :chat, max_tokens: 4) end)
        end)

      assert {:ok, %RequestPlan{} = plan} = result
      assert io == ""
      assert log == ""
      assert plan.options[:temperature] == 0.9
      assert plan.options[:max_tokens] == 4

      assert [warning] = plan.warnings
      assert warning =~ ":unsupported_default is not accepted by this operation"
    end

    test "the public default merge puts caller values over defaults and keeps default order" do
      assert Options.merge_with_defaults([temperature: 0.9], temperature: 0.7, max_tokens: 1000) ==
               [max_tokens: 1000, temperature: 0.9]
    end
  end

  describe "defaults and explicit options across entry points" do
    @cases [
      {"no defaults, flat explicit", nil, nil, [provider_options: [custom_option: "flat"]],
       [custom_option: "flat"], 0},
      {"app defaults only", [custom_option: "app", another_option: 1], nil, [],
       [custom_option: "app", another_option: 1], 0},
      {"app defaults under flat explicit", [custom_option: "app", another_option: 1], nil,
       [provider_options: [custom_option: "flat"]], [another_option: 1, custom_option: "flat"],
       0},
      {"model defaults over app defaults", [custom_option: "app", another_option: 1],
       [custom_option: "model", payload: %{a: 1}], [],
       [another_option: 1, custom_option: "model", payload: %{a: 1}], 0},
      {"namespaced explicit over both defaults", [custom_option: "app", another_option: 1],
       [custom_option: "model"], [provider_options: [precedence_probe: [custom_option: "ns"]]],
       [another_option: 1, custom_option: "ns"], 0},
      {"string keyed map explicit over defaults", [custom_option: "app", another_option: 1], nil,
       [provider_options: %{"custom_option" => "string"}],
       [another_option: 1, custom_option: "string"], 0},
      {"map defaults under keyword explicit", %{custom_option: "app", another_option: 1}, nil,
       [provider_options: [another_option: 2]], [custom_option: "app", another_option: 2], 0},
      {"mixed shaped app defaults",
       [{:custom_option, "app"}, {:precedence_probe, [another_option: 1]}], nil, [],
       [custom_option: "app", another_option: 1], 1},
      {"mixed shaped explicit with defaults", [custom_option: "app"], nil,
       [
         provider_options: [
           another_option: 3,
           precedence_probe: [custom_option: "ns"]
         ]
       ], [another_option: 3, custom_option: "ns"], 1}
    ]

    for {name, app, model_defaults, explicit, expected, warnings} <- @cases do
      test name, %{model: model} do
        run_case(
          model,
          unquote(Macro.escape({app, model_defaults, explicit, expected, warnings}))
        )
      end
    end

    defp run_case(model, {app, model_defaults, explicit, expected, expected_warnings}) do
      put_app_defaults(app)
      model = put_model_defaults(model, model_defaults)

      assert {:ok, normalized, warnings} =
               Namespace.normalize(ProbeProvider, :chat, model, explicit)

      assert length(warnings) == expected_warnings
      assert Enum.to_list(normalized[:provider_options]) == expected

      {boundary, boundary_log} =
        with_log(fn ->
          Options.normalize_namespaced_provider_options(ProbeProvider, :chat, model, explicit)
        end)

      assert boundary == {:ok, normalized}
      assert warning_count(boundary_log) == expected_warnings

      {processed, process_log} =
        with_log(fn -> Options.process(ProbeProvider, :chat, model, explicit) end)

      assert {:ok, processed_opts} = processed
      assert Enum.to_list(processed_opts[:provider_options]) == expected
      assert warning_count(process_log) == expected_warnings
    end

    defp put_model_defaults(model, nil), do: model
    defp put_model_defaults(model, defaults), do: %{model | extra: %{provider_options: defaults}}

    test "request plans apply the same precedence as processing for a first-party provider" do
      previous = Application.fetch_env(:req_llm, :openai)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:req_llm, :openai, value)
          :error -> Application.delete_env(:req_llm, :openai)
        end
      end)

      Application.put_env(:req_llm, :openai,
        provider_options: [service_tier: "flex", reasoning_summary: "auto"]
      )

      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")

      opts = [
        max_tokens: 5,
        provider_options: [openai: [reasoning_summary: "detailed"]]
      ]

      assert {:ok, plan} = RequestPlan.build(model, :chat, opts)

      assert {:ok, processed} =
               Options.process(ReqLLM.Providers.OpenAI, :chat, model, opts)

      assert plan.options[:provider_options] ==
               [reasoning_summary: "detailed", service_tier: "flex"]

      assert processed[:provider_options]
             |> Keyword.take([:reasoning_summary, :service_tier])
             |> Enum.sort() == [reasoning_summary: "detailed", service_tier: "flex"]

      assert plan.warnings == []
    end

    test "a top-level option named like a default removes that default", %{model: model} do
      put_app_defaults(custom_option: "app", dimensions: 512)

      assert {:ok, embedding, []} =
               Namespace.normalize(ProbeProvider, :embedding, model, dimensions: 128)

      assert embedding == [provider_options: [custom_option: "app"], dimensions: 128]

      assert {:ok, chat, []} = Namespace.normalize(ProbeProvider, :chat, model, dimensions: 128)
      assert chat == [provider_options: [custom_option: "app"], dimensions: 128]

      assert {:ok, bare, []} = Namespace.normalize(ProbeProvider, :chat, model, [])
      assert bare == [provider_options: [custom_option: "app", dimensions: 512]]
    end

    test "explicit values listed in a flat container keep their own order after the defaults",
         %{model: model} do
      put_app_defaults(custom_option: "app", another_option: 1, payload: %{a: 1})

      assert {:ok, normalized, []} =
               Namespace.normalize(ProbeProvider, :chat, model,
                 provider_options: [payload: %{b: 2}, custom_option: "flat"]
               )

      assert normalized == [
               provider_options: [another_option: 1, payload: %{b: 2}, custom_option: "flat"]
             ]
    end
  end

  describe "canonical, flat and namespaced collisions" do
    test "an explicit top-level canonical option beats a namespaced one", %{model: model} do
      assert {:ok, normalized, [warning]} =
               Namespace.normalize(ProbeProvider, :embedding, model,
                 dimensions: 128,
                 provider_options: [precedence_probe: [dimensions: 256, custom_option: "a"]]
               )

      assert normalized == [provider_options: [custom_option: "a"], dimensions: 128]

      assert warning ==
               "Ignored namespaced :precedence_probe values for :dimensions because explicit top-level canonical options take precedence."

      assert {:ok, ^normalized, []} =
               Namespace.normalize(ProbeProvider, :embedding, model, normalized)
    end

    test "namespaced values beat flat values and the warning names the keys", %{model: model} do
      assert {:ok, normalized, [warning]} =
               Namespace.normalize(ProbeProvider, :chat, model,
                 provider_options: [
                   custom_option: "flat",
                   another_option: 1,
                   precedence_probe: [custom_option: "ns", another_option: 2]
                 ]
               )

      assert normalized == [provider_options: [custom_option: "ns", another_option: 2]]

      assert warning ==
               "Mixed legacy flat provider_options with the :precedence_probe namespace; namespaced values took precedence for :another_option, :custom_option. Prefer provider_options: [precedence_probe: [...]] without flat provider keys."
    end

    test "every collision error is the same for the namespace, boundary and process entry points",
         %{model: model} do
      cases = [
        [provider_options: [precedence_probe: [custom_option: "a"], precedence_probe: []]],
        [provider_options: [custom_option: "a"], provider_options: [custom_option: "b"]],
        [provider_options: [precedence_probe: [custom_option: "a", custom_option: "b"]]],
        [provider_options: [anthropic: [custom_option: "a"]]],
        [provider_options: [precedence_probe: [temperature: 0.1]]],
        [provider_options: [precedence_probe: [unknown_thing: 1]]],
        [provider_options: [precedence_probe: :bad]],
        [provider_options: %{"custom_option" => "a", custom_option: "b"}],
        [provider_options: %{"nope" => 1}]
      ]

      for opts <- cases do
        namespace_error = Namespace.normalize(ProbeProvider, :chat, model, opts)

        boundary_error =
          Options.normalize_namespaced_provider_options(ProbeProvider, :chat, model, opts)

        process_error = Options.process(ProbeProvider, :chat, model, opts)

        case namespace_error do
          {:error, _error} ->
            assert error_message(boundary_error) == error_message(namespace_error)
            assert error_message(process_error) == error_message(namespace_error)

          {:ok, _normalized, _warnings} ->
            assert {:ok, _} = boundary_error
        end
      end
    end

    test "invalid default containers fail the entry points with the same error", %{model: model} do
      put_app_defaults("not a container")

      assert {:error, error} = namespace = Namespace.normalize(ProbeProvider, :chat, model, [])

      assert Exception.message(error) ==
               "Invalid parameter: provider options and defaults must be keyword lists or maps"

      boundary = Options.normalize_namespaced_provider_options(ProbeProvider, :chat, model, [])
      assert error_message(boundary) == error_message(namespace)

      assert error_message(Options.process(ProbeProvider, :chat, model, [])) ==
               error_message(namespace)
    end
  end

  describe "ordered keywords and stream aliases" do
    test "plan options sort keys while processing keeps caller order" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")
      opts = [temperature: 0.2, max_tokens: 5, top_p: 0.5]

      assert {:ok, plan} = RequestPlan.build(model, :chat, opts)
      assert Keyword.keys(plan.options) == [:max_tokens, :temperature, :top_p]

      assert {:ok, processed} = Options.process(ReqLLM.Providers.OpenAI, :chat, model, opts)

      assert processed
             |> Keyword.keys()
             |> Enum.filter(&(&1 in [:temperature, :max_tokens, :top_p])) ==
               [:temperature, :max_tokens, :top_p]
    end

    test "stream? becomes stream in plans, processing and generation option extraction" do
      {:ok, model} = ReqLLM.model("openai:gpt-4o-mini")

      assert {:ok, plan} = RequestPlan.build(model, :chat, stream?: true)
      assert plan.options[:stream] == true
      refute Keyword.has_key?(plan.options, :stream?)
      assert plan.transport == :finch

      assert {:ok, processed} =
               Options.process(ReqLLM.Providers.OpenAI, :chat, model, stream?: true)

      assert processed[:stream] == true
      refute Keyword.has_key?(processed, :stream?)

      assert Options.extract_provider_options(stream?: true, custom: 1) ==
               {[stream: true], [custom: 1]}
    end

    test "a non-nil stream? replaces an explicit stream and moves to the end", %{model: model} do
      {:ok, plan_model} = ReqLLM.model("openai:gpt-4o-mini")

      assert {:ok, plan} = RequestPlan.build(plan_model, :chat, stream: false, stream?: true)
      assert plan.options[:stream] == true

      assert {:ok, processed} =
               Options.process(ProbeProvider, :chat, model, stream: false, stream?: true)

      assert processed[:stream] == true
    end
  end

  describe "provider callbacks see the same options on every route" do
    test "pre_validate_options and translate_options receive the merged flat options",
         %{model: model} do
      put_app_defaults(custom_option: "app", another_option: 1)

      assert {:ok, _processed} =
               Options.process(ProbeProvider, :chat, model,
                 temperature: 0.2,
                 provider_options: [precedence_probe: [custom_option: "ns"]]
               )

      assert [{:chat, pre}] = callback_inputs(callbacks(), :pre_validate_options)

      assert pre[:temperature] == 0.2
      assert pre[:provider_options] == [another_option: 1, custom_option: "ns"]
    end

    test "generation reaches the provider with defaults applied and one warning per pass",
         %{model: model} do
      put_app_defaults([{:custom_option, "app"}, {:precedence_probe, [another_option: 1]}])
      inline = Map.take(model, [:provider, :id])

      {result, log} = generate(inline, max_tokens: 5, temperature: 0.2)

      assert {:error, _reason} = result
      assert_received {:processed, {:ok, processed}}
      assert processed[:provider_options] == [custom_option: "app", another_option: 1]
      assert processed[:telemetry_original_opts][:max_tokens] == 5
      assert warning_count(log) == 2
      assert log =~ @mixed_warning

      all = callbacks()

      [prepare, translate, pre_validate] =
        for name <- [:prepare_request, :translate_options, :pre_validate_options] do
          assert [{:chat, opts}] = callback_inputs(all, name)
          opts
        end

      assert prepare[:max_tokens] == 5
      assert prepare[:provider_options] == [custom_option: "app", another_option: 1]
      assert pre_validate[:provider_options] == [custom_option: "app", another_option: 1]
      assert translate[:custom_option] == "app"
      assert translate[:another_option] == 1
      refute Keyword.has_key?(translate, :provider_options)
    end

    test "a tuple default, a caller value and an application default all reach the provider" do
      put_app_defaults(custom_option: "app")

      tuple = {:precedence_probe, "m", temperature: 0.9, top_p: 0.5}

      {{result, log}, stderr} =
        with_io(:stderr, fn -> generate(tuple, max_tokens: 5, temperature: 0.1) end)

      assert stderr =~ "Using unverified model: precedence_probe:m"
      assert {:error, _reason} = result
      assert warning_count(log) == 0

      assert [{:chat, prepare}] = callback_inputs(callbacks(), :prepare_request)
      assert prepare[:temperature] == 0.1
      assert prepare[:top_p] == 0.5
      assert prepare[:max_tokens] == 5
      assert prepare[:provider_options] == [custom_option: "app"]
    end

    test "custom headers and Req overrides travel untouched to the provider", %{model: model} do
      headers = [{"x-custom", "1"}, {"a-first", "2"}]
      req_http_options = [retry: false, headers: headers, plug: {Req.Test, __MODULE__}]
      inline = Map.take(model, [:provider, :id])

      {result, _log} = generate(inline, max_tokens: 5, req_http_options: req_http_options)

      assert {:error, _reason} = result
      assert [{:chat, prepare}] = callback_inputs(callbacks(), :prepare_request)
      assert prepare[:req_http_options] === req_http_options
      assert_received {:processed, {:ok, processed}}
      assert processed[:req_http_options] === req_http_options
    end
  end

  describe "provider schemas that change during pre-validation" do
    test "the schema is read again after pre_validate_options and before validation" do
      Process.delete(:stateful_schema_ready)
      model = %LLMDB.Model{provider: :precedence_stateful, id: "m"}

      assert {:ok, processed} = Options.process(StatefulSchemaProvider, :chat, model, [])

      assert_received {:translated, translated}
      assert translated[:mode] == "after"
      assert processed[:provider_options] == [mode: "after"]
    end
  end
end

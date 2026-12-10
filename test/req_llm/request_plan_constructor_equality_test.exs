defmodule ReqLLM.RequestPlanConstructorEqualityTest.OldRequestPlan do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Provider.Declarations

  def build(model_input, operation, opts \\ [])

  def build(model_input, operation, opts) when is_list(opts) do
    with :ok <- validate_options(opts),
         :ok <- validate_operation(operation),
         {merged_opts, input_warnings} <-
           ReqLLM.ModelInput.merge_tuple_defaults_with_warnings(model_input, operation, opts),
         {:ok, model} <- resolve_model(model_input),
         {:ok, provider_module} <- ReqLLM.provider(model.provider),
         {:ok, namespaced_opts, namespace_warnings} <-
           ReqLLM.Provider.Options.Namespace.normalize(
             provider_module,
             operation,
             model,
             merged_opts
           ),
         {:ok, flat_opts} <-
           ReqLLM.Provider.Options.normalize_flat_provider_options(
             provider_module,
             namespaced_opts
           ),
         normalized_opts <- normalize_options(flat_opts),
         {:ok, surface, api_module, surface_warnings} <-
           resolve_surface(model, provider_module),
         {:ok, transport, transport_warnings} <-
           resolve_transport(surface, normalized_opts) do
      {:ok,
       %ReqLLM.RequestPlan{
         model: model,
         operation: operation,
         provider: model.provider,
         surface: surface,
         transport: transport,
         options: canonicalize(normalized_opts),
         provider_module: provider_module,
         api_module: api_module,
         warnings: input_warnings ++ namespace_warnings ++ surface_warnings ++ transport_warnings
       }}
    end
  end

  def build(_model_input, _operation, opts) do
    invalid_parameter("options must be a keyword list, got: #{inspect(opts)}")
  end

  defp validate_options(opts) do
    if Keyword.keyword?(opts) do
      :ok
    else
      invalid_parameter("options must be a keyword list, got: #{inspect(opts)}")
    end
  end

  defp validate_operation(operation) when operation in [:chat, :object], do: :ok

  defp validate_operation(operation) do
    invalid_parameter(
      "request planning supports only :chat and :object operations, got: #{inspect(operation)}"
    )
  end

  defp resolve_model(model_input) do
    with {:ok, %LLMDB.Model{} = model} <- ReqLLM.model(model_input) do
      ReqLLM.model(model)
    end
  end

  defp resolve_surface(%LLMDB.Model{provider: provider} = model, provider_module) do
    case Declarations.first_party(provider, :resolved_request_surface, 2) do
      {:ok, ^provider_module} ->
        declared_surface(model, provider_module)

      {:ok, _declaring_module} ->
        invalid_parameter(
          "provider #{inspect(provider)} resolves to unsupported request-plan module #{inspect(provider_module)}"
        )

      :error ->
        invalid_parameter(
          "request planning does not define an execution surface for provider #{inspect(provider)}"
        )
    end
  end

  defp declared_surface(model, provider_module) do
    protocol = wire_protocol(model)

    case provider_module.resolved_request_surface(protocol, model) do
      {:ok, _surface, _api_module, _warnings} = surface -> surface
      :error -> invalid_surface(model, protocol)
    end
  end

  defp invalid_surface(model, protocol) do
    invalid_parameter(
      "wire protocol #{inspect(protocol)} is invalid for provider #{inspect(model.provider)}"
    )
  end

  defp resolve_transport(surface, opts) do
    with {:ok, stream?} <- stream?(opts),
         {:ok, requested, explicit?} <- requested_stream_transport(opts),
         :ok <- validate_transport_surface(surface, stream?, requested) do
      transport = selected_transport(stream?, requested)
      warnings = transport_warnings(stream?, explicit?)
      {:ok, transport, warnings}
    end
  end

  defp stream?(opts) do
    case Keyword.get(opts, :stream, false) do
      value when is_boolean(value) -> {:ok, value}
      value -> invalid_parameter(":stream must be a boolean, got: #{inspect(value)}")
    end
  end

  defp requested_stream_transport(opts) do
    with :ok <- validate_internal_stream_transport(opts) do
      case provider_option(opts, :openai_stream_transport, :none) do
        :none -> {:ok, :http, false}
        value when value in [:sse, "sse"] -> {:ok, :http, true}
        value when value in [:websocket, "websocket"] -> {:ok, :websocket, true}
        value -> invalid_parameter("unsupported OpenAI stream transport: #{inspect(value)}")
      end
    end
  end

  defp validate_internal_stream_transport(opts) do
    case Keyword.fetch(opts, :stream_transport) do
      :error ->
        :ok

      {:ok, value} when value in [:http, :websocket] ->
        :ok

      {:ok, value} ->
        invalid_parameter("unsupported internal stream transport: #{inspect(value)}")
    end
  end

  defp provider_option(opts, key, default) do
    case Keyword.get(opts, :provider_options, []) do
      provider_opts when is_list(provider_opts) -> Keyword.get(provider_opts, key, default)
      provider_opts when is_map(provider_opts) -> Map.get(provider_opts, key, default)
      _provider_opts -> default
    end
  end

  defp validate_transport_surface(:openai_responses, true, :websocket), do: :ok

  defp validate_transport_surface(surface, true, :websocket) do
    invalid_parameter("WebSocket transport is not supported by #{surface_name(surface)}")
  end

  defp validate_transport_surface(_surface, _stream?, _transport), do: :ok

  defp selected_transport(false, _requested), do: :req
  defp selected_transport(true, :http), do: :finch
  defp selected_transport(true, :websocket), do: :websocket

  defp transport_warnings(false, true),
    do: ["Ignored streaming transport selection for a non-streaming request plan"]

  defp transport_warnings(_stream?, _explicit?), do: []

  defp surface_name(:openai_chat_completions), do: "OpenAI Chat Completions"
  defp surface_name(:anthropic_messages), do: "Anthropic Messages"

  defp normalize_options(opts) do
    case Keyword.pop(opts, :stream?) do
      {nil, rest} -> rest
      {value, rest} -> Keyword.put(rest, :stream, value)
    end
  end

  defp canonicalize(value) when is_list(value) do
    if Keyword.keyword?(value) do
      value
      |> Enum.map(fn {key, item} -> {key, canonicalize(item)} end)
      |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
    else
      Enum.map(value, &canonicalize/1)
    end
  end

  defp canonicalize(%_{} = struct), do: struct

  defp canonicalize(value) when is_map(value) do
    Map.new(value, fn {key, item} -> {key, canonicalize(item)} end)
  end

  defp canonicalize(value), do: value

  defp wire_protocol(%LLMDB.Model{extra: extra}) when is_map(extra) do
    wire = Map.get(extra, :wire) || Map.get(extra, "wire")

    case wire do
      wire when is_map(wire) -> Map.get(wire, :protocol) || Map.get(wire, "protocol")
      _wire -> nil
    end
  end

  defp wire_protocol(%LLMDB.Model{}), do: nil

  defp invalid_parameter(message) do
    {:error, Parameter.exception(parameter: message)}
  end
end

defmodule ReqLLM.RequestPlanConstructorEqualityTest do
  @moduledoc """
  Compares `ReqLLM.RequestPlan.build/3`, which now plans through
  `RequestPlan.Input.resolve/4` and `RequestPlan.from_input/4`, with a verbatim
  copy of the old constructor. Each case compares the returned value, with error
  stack traces removed, and the stderr and Logger output of the call.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias ReqLLM.RequestPlan
  alias ReqLLM.RequestPlanConstructorEqualityTest.OldRequestPlan

  defmodule TestRouter do
    @behaviour ReqLLM.Router

    defstruct [:model]

    @impl true
    def resolve(%__MODULE__{model: model}, _request), do: {:ok, model}
  end

  @operations [:chat, :object]

  @common_option_sets [
    [],
    [stream: true],
    [stream: false],
    [stream?: true],
    [operation: :object, stream: true],
    [max_tokens: 64, temperature: 0.2],
    [service_tier: "auto", max_tokens: 32],
    [anthropic_top_k: 5, stream: true],
    [provider_options: [service_tier: "auto"]],
    [provider_options: %{service_tier: "auto"}],
    [api: :responses],
    [api: :chat],
    [provider_options: [api: :responses]],
    [provider_options: [api: :chat]],
    [reasoning_effort: :high],
    [reasoning_effort: :low, stream: true],
    [thinking: %{type: "enabled", budget_tokens: 1024}],
    [reasoning_token_budget: 2048],
    [base_url: "http://localhost:4000/v1"],
    [stream: true, provider_options: [openai_stream_transport: :websocket]],
    [stream: true, provider_options: [openai_stream_transport: "sse"]],
    [provider_options: [openai_stream_transport: :websocket]],
    [stream: true, stream_transport: :websocket],
    [stream: true, stream_transport: :bogus],
    [provider_options: [openai_stream_transport: :carrier_pigeon], stream: true],
    [stream: "yes"],
    [unknown_option_xyz: 1],
    [unknown_option_xyz: 1, on_unsupported: :error],
    [provider_options: [unknown_provider_option_xyz: 1], on_unsupported: :error],
    [provider_options: :not_a_list],
    [provider_options: [], provider_options: []]
  ]

  setup_all do
    %{catalog: LLMDB.models()}
  end

  defp normalize(value) when is_struct(value, LLMDB.Model), do: value

  defp normalize(%{__exception__: true} = error) do
    error
    |> Map.from_struct()
    |> Map.new(fn
      {:stacktrace, _value} -> {:stacktrace, nil}
      {key, item} -> {key, normalize(item)}
    end)
    |> Map.put(:__struct__, error.__struct__)
  end

  defp normalize({:error, error}), do: {:error, normalize(error)}
  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)
  defp normalize(value), do: value

  defp run(builder, cases) do
    {{results, output}, log} =
      with_log(fn ->
        with_io(:stderr, fn ->
          Enum.map(cases, fn {model_input, operation, opts} ->
            call(builder, model_input, operation, opts)
          end)
        end)
      end)

    {results, without_stacktraces(output), log}
  end

  defp without_stacktraces(output) do
    output
    |> String.split("\n")
    |> Enum.reject(&Regex.match?(~r/^  (\(|test\/)/, &1))
    |> Enum.join("\n")
  end

  defp call(builder, model_input, operation, opts) do
    normalize(builder.(model_input, operation, opts))
  rescue
    error -> {:raised, normalize(error)}
  end

  defp compare(cases) do
    {old_results, old_output, old_log} = run(&OldRequestPlan.build/3, cases)
    {new_results, new_output, new_log} = run(&RequestPlan.build/3, cases)

    old_results
    |> Enum.zip(new_results)
    |> Enum.zip(cases)
    |> Enum.each(fn {{old, new}, input} ->
      case new do
        {:ok, %RequestPlan{} = plan} ->
          assert plan.execution == ReqLLM.Provider.Adapter.plan_execution(plan),
                 "plan-time execution differs for #{inspect(input, limit: 8)}"

          assert {:ok, %{plan | execution: nil}} == old,
                 "build/3 differs for #{inspect(input, limit: 8)}"

        other ->
          assert other == old, "build/3 differs for #{inspect(input, limit: 8)}"
      end
    end)

    assert new_output == old_output
    assert new_log == old_log
    length(cases)
  end

  defp model_option_sets(%LLMDB.Model{provider: provider}) do
    foreign = if provider == :openai, do: :anthropic, else: :openai

    @common_option_sets ++
      [
        [provider_options: [{provider, [service_tier: "auto"]}]],
        [provider_options: [{provider, [openai_stream_transport: :websocket]}], stream: true],
        [provider_options: %{provider => %{service_tier: "auto"}}],
        [provider_options: [{foreign, [service_tier: "auto"]}]]
      ]
  end

  defp catalog_cases(model) do
    for operation <- @operations, opts <- model_option_sets(model) do
      {model, operation, opts}
    end
  end

  defp spec_cases(model) do
    spec = LLMDB.Model.spec(model)

    for operation <- @operations, opts <- [[], [stream: true], [service_tier: "auto"]] do
      {spec, operation, opts}
    end
  end

  defp inline_models do
    [
      %{provider: :openai, id: "constructor-equality-chat"},
      %{provider: :openai, id: "gpt-5-constructor-equality"},
      %{provider: :anthropic, id: "claude-constructor-equality"},
      %{provider: :google, id: "gemini-constructor-equality"},
      %{provider: :openai, id: "wire-chat", extra: %{wire: %{protocol: "openai_chat"}}},
      %{
        provider: :openai,
        id: "wire-responses",
        extra: %{"wire" => %{"protocol" => "openai_responses"}}
      },
      %{provider: :openai, id: "wire-invalid", extra: %{wire: %{protocol: "not_a_protocol"}}},
      %{
        provider: :anthropic,
        id: "wire-anthropic",
        extra: %{wire: %{protocol: "anthropic_messages"}}
      },
      %{
        provider: :anthropic,
        id: "wire-anthropic-invalid",
        extra: %{wire: %{protocol: "openai_chat"}}
      }
    ]
  end

  defp edge_inputs do
    inline_structs = Enum.map(inline_models(), &LLMDB.Model.new!/1)
    gpt = ReqLLM.model!(%{provider: :openai, id: "gpt-4o"})

    inline_models() ++
      inline_structs ++
      [
        "openai:does-not-exist-constructor-equality",
        "unknown_provider_xyz:model",
        "not a model spec",
        42,
        nil,
        {:openai, "gpt-4o", []},
        {:openai, "gpt-4o", [temperature: 0.4, stream: true]},
        {:openai, "gpt-4o", [max_tokens: 10, max_tokens: 20, bogus_key: 1]},
        {:openai, "gpt-4o", :not_a_keyword},
        {:anthropic, "claude-sonnet-4-5", [temperature: "hot"]},
        {:openai, id: "gpt-4o"},
        %TestRouter{model: gpt},
        %{gpt | provider: :unknown_provider_xyz}
      ]
  end

  describe "build/3 equals the old constructor" do
    test "for every catalog model, operation, and option set", %{catalog: catalog} do
      count =
        Enum.reduce(catalog, 0, fn model, count ->
          count + compare(catalog_cases(model) ++ spec_cases(model))
        end)

      assert length(catalog) > 1000
      assert count >= length(catalog) * 75
    end

    test "for inline, unknown, tuple, router, and invalid inputs" do
      gpt = ReqLLM.model!(%{provider: :openai, id: "gpt-4o"})

      cases =
        for model_input <- edge_inputs(),
            operation <- @operations ++ [:embedding, :bogus],
            opts <- [[], [stream: true], [stream: true, stream_transport: :websocket]] do
          {model_input, operation, opts}
        end ++
          for(
            opts <- [:not_a_list, "string", [1, 2], [{"string", 1}], %{stream: true}],
            operation <- [:chat, :bogus],
            do: {gpt, operation, opts}
          ) ++
          for(
            model_input <- edge_inputs(),
            opts <- @common_option_sets,
            do: {model_input, :chat, opts}
          )

      count = compare(cases)
      assert count > 1_300
    end

    test "reaches successes, errors, and warnings on both paths", %{catalog: catalog} do
      cases =
        catalog
        |> Enum.filter(&(&1.provider in [:openai, :anthropic]))
        |> Enum.take(60)
        |> Enum.flat_map(&catalog_cases/1)

      {results, _output, _log} = run(&RequestPlan.build/3, cases)

      assert Enum.any?(results, &match?({:ok, %RequestPlan{warnings: [_ | _]}}, &1))
      assert Enum.any?(results, &match?({:ok, %RequestPlan{transport: :websocket}}, &1))
      assert Enum.any?(results, &match?({:ok, %RequestPlan{transport: :finch}}, &1))
      assert Enum.any?(results, &match?({:error, _}, &1))

      {_results, output, _log} =
        run(&RequestPlan.build/3, [
          {"openai:does-not-exist-constructor-equality", :chat, []}
        ])

      assert output != ""
    end
  end
end

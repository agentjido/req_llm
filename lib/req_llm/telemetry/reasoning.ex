defmodule ReqLLM.Telemetry.Reasoning do
  @moduledoc false

  alias ReqLLM.HTTP.Request
  alias ReqLLM.ModelHelpers

  @reasoning_operations [:chat, :object]
  @canonical_reasoning_efforts [:minimal, :low, :medium, :high, :xhigh, :max, :default]
  @anthropic_thinking_on_types ["enabled", "adaptive"]
  @anthropic_thinking_off_types ["disabled", "between_tools"]

  @type body_signal ::
          :openai_reasoning
          | :anthropic_thinking
          | :google_reasoning
          | :alibaba_reasoning
          | :thinking_toggle
          | :zenmux_reasoning

  @doc false
  @spec contract_for(LLMDB.Model.t(), keyword(), any()) :: ReqLLM.Telemetry.reasoning_contract()
  def contract_for(%LLMDB.Model{} = model, opts, request_source) do
    Keyword.get(opts, :telemetry_reasoning_contract) ||
      request_reasoning_contract(request_source, model) ||
      reasoning_contract(model)
  end

  @doc false
  @spec body_contract(term(), [{body_signal(), ReqLLM.Telemetry.reasoning_contract()}]) ::
          ReqLLM.Telemetry.reasoning_contract() | nil
  def body_contract(body, rules) when is_map(body) do
    Enum.find_value(rules, fn {signal, contract} ->
      if body_signal?(signal, body), do: contract
    end)
  end

  def body_contract(_body, _rules), do: nil

  @doc false
  def requested_reasoning(%LLMDB.Model{} = model, operation, opts, contract) do
    supported? = reasoning_supported?(model, operation)

    %{mode: mode, effort: effort, budget_tokens: budget_tokens} =
      normalize_requested_reasoning(contract, opts)

    %{
      supported?: supported?,
      requested?: mode == :enabled,
      effective?: false,
      requested_mode: mode,
      requested_effort: effort,
      requested_budget_tokens: budget_tokens,
      effective_mode: :disabled,
      effective_effort: nil,
      effective_budget_tokens: nil
    }
  end

  @doc false
  def disable_effective_reasoning(requested_reasoning) do
    requested_reasoning
    |> Map.put(:effective?, false)
    |> Map.put(:effective_mode, :disabled)
    |> Map.put(:effective_effort, nil)
    |> Map.put(:effective_budget_tokens, nil)
  end

  @doc false
  @spec start_reasoning(
          LLMDB.Model.t(),
          atom(),
          keyword(),
          ReqLLM.Telemetry.reasoning_contract(),
          map(),
          any()
        ) :: {ReqLLM.Telemetry.reasoning_contract(), map(), map()}
  def start_reasoning(
        %LLMDB.Model{} = model,
        operation,
        opts,
        current_contract,
        current_requested,
        request_source
      ) do
    {reasoning_contract, body_source} = contract_and_body_for(model, opts, request_source)

    requested =
      if reasoning_contract == current_contract and is_map(current_requested) do
        current_requested
      else
        requested_reasoning(model, operation, opts, reasoning_contract)
      end

    effective =
      effective_reasoning_from_source(
        model,
        operation,
        reasoning_contract,
        body_source,
        request_source
      )

    {reasoning_contract, requested, effective}
  end

  @doc false
  def effective_reasoning(model, operation, request_source, contract) do
    effective_reasoning_from_source(model, operation, contract, :unloaded, request_source)
  end

  defp effective_reasoning_from_source(model, operation, contract, body_source, request_source) do
    supported? = reasoning_supported?(model, operation)

    %{mode: mode, effort: effort, budget_tokens: budget_tokens} =
      if contract == :unsupported do
        disabled_reasoning_shape()
      else
        source =
          case body_source do
            {:loaded, body} -> body
            :unloaded -> request_body_source(request_source)
          end

        normalize_effective_reasoning(contract, source)
      end

    %{
      supported?: supported?,
      requested?: false,
      effective?: supported? and mode == :enabled,
      requested_mode: :disabled,
      requested_effort: nil,
      requested_budget_tokens: nil,
      effective_mode: if(supported?, do: mode, else: :disabled),
      effective_effort: effort,
      effective_budget_tokens: budget_tokens
    }
  end

  defp request_body_source(%Request{options: %{json: json}}) when is_map(json), do: json

  defp request_body_source(%Request{body: nil, options: %{json: json}}),
    do: decode_json_body(json)

  defp request_body_source(%Request{body: body}), do: decode_json_body(body)
  defp request_body_source(body), do: decode_json_body(body)

  defp decode_json_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> body
    end
  end

  defp decode_json_body(body) when is_list(body) do
    body
    |> IO.iodata_to_binary()
    |> decode_json_body()
  rescue
    ArgumentError -> body
  end

  defp decode_json_body(body), do: body

  defp normalize_requested_reasoning(contract, opts) do
    case contract do
      :openai_effort ->
        normalize_effort_requested(opts)

      :openai_or_thinking ->
        normalize_openai_or_thinking_requested(opts)

      :anthropic_thinking ->
        normalize_thinking_requested(opts)

      :platform_anthropic ->
        normalize_platform_anthropic_requested(opts)

      :google_budget ->
        normalize_google_requested(opts)

      :alibaba_thinking ->
        normalize_alibaba_requested(opts)

      :thinking_toggle ->
        normalize_thinking_toggle_requested(opts)

      :zenmux_reasoning ->
        normalize_zenmux_requested(opts)

      :unsupported ->
        disabled_reasoning_shape()
    end
  end

  defp normalize_effective_reasoning(contract, body) do
    case contract do
      :openai_effort ->
        normalize_effort_effective(body)

      :openai_or_thinking ->
        normalize_openai_or_thinking_effective(body)

      :anthropic_thinking ->
        normalize_thinking_effective(body)

      :platform_anthropic ->
        normalize_platform_anthropic_effective(body)

      :google_budget ->
        normalize_google_effective(body)

      :alibaba_thinking ->
        normalize_alibaba_effective(body)

      :thinking_toggle ->
        normalize_thinking_toggle_effective(body)

      :zenmux_reasoning ->
        normalize_zenmux_effective(body)

      :unsupported ->
        disabled_reasoning_shape()
    end
  end

  defp normalize_effort_requested(opts) do
    effort =
      normalize_reasoning_effort(
        opts[:reasoning_effort] ||
          fetch_value(opts[:provider_options], :reasoning_effort)
      )

    disable? = effort == :none
    enable? = effort in @canonical_reasoning_efforts

    reasoning_shape(mode_from_signals(enable?, disable?), effort, nil, enable? or disable?)
  end

  defp normalize_openai_or_thinking_requested(opts) do
    shape = normalize_effort_requested(opts)

    if shape.mode == :enabled do
      shape
    else
      merge_reasoning_shapes(shape, normalize_platform_anthropic_requested(opts))
    end
  end

  defp normalize_thinking_requested(opts) do
    thinking =
      opts[:thinking] ||
        fetch_value(opts[:provider_options], :thinking)

    effort =
      normalize_reasoning_effort(
        opts[:reasoning_effort] ||
          fetch_value(opts[:provider_options], :reasoning_effort)
      )

    budget_tokens =
      opts[:reasoning_token_budget] ||
        fetch_value(thinking, :budget_tokens) ||
        fetch_value(opts[:provider_options], :reasoning_token_budget)

    disable? =
      effort == :none or
        fetch_value(thinking, :type) in @anthropic_thinking_off_types or
        budget_tokens == 0

    enable? =
      effort in @canonical_reasoning_efforts or
        fetch_value(thinking, :type) in @anthropic_thinking_on_types or
        enabled_budget?(budget_tokens)

    reasoning_shape(
      mode_from_signals(enable?, disable?),
      effort,
      normalize_budget(budget_tokens),
      enable? or disable?
    )
  end

  defp normalize_platform_anthropic_requested(opts) do
    shape = normalize_thinking_requested(opts)

    if shape.mode == :enabled do
      shape
    else
      additional_thinking =
        fetch_value(opts[:provider_options], :additional_model_request_fields, :thinking)

      budget_tokens = fetch_value(additional_thinking, :budget_tokens)

      disable? =
        fetch_value(additional_thinking, :type) in @anthropic_thinking_off_types or
          budget_tokens == 0

      enable? =
        fetch_value(additional_thinking, :type) in @anthropic_thinking_on_types or
          enabled_budget?(budget_tokens)

      merge_reasoning_shapes(
        shape,
        reasoning_shape(
          mode_from_signals(enable?, disable?),
          nil,
          normalize_budget(budget_tokens),
          enable? or disable?
        )
      )
    end
  end

  defp normalize_google_requested(opts) do
    budget_tokens =
      opts[:google_thinking_budget] ||
        fetch_value(opts[:provider_options], :google_thinking_budget) ||
        fetch_value(opts[:provider_options], :thinking_budget)

    google_thinking_level =
      opts[:google_thinking_level] ||
        fetch_value(opts[:provider_options], :google_thinking_level)

    effort =
      case google_thinking_level do
        nil ->
          normalize_reasoning_effort(
            opts[:reasoning_effort] ||
              fetch_value(opts[:provider_options], :reasoning_effort)
          )

        level ->
          thinking_level_to_effort(level)
      end

    disable? = budget_tokens == 0 or effort == :none
    enable? = enabled_budget?(budget_tokens) or effort in @canonical_reasoning_efforts

    reasoning_shape(
      mode_from_signals(enable?, disable?),
      effort,
      normalize_budget(budget_tokens),
      enable? or disable?
    )
  end

  defp normalize_alibaba_requested(opts) do
    provider_opts = opts[:provider_options] || []
    budget_tokens = first_present(opts, :thinking_budget, provider_opts, :thinking_budget)
    enabled? = first_present(opts, :enable_thinking, provider_opts, :enable_thinking)
    disable? = enabled? == false or budget_tokens == 0
    enable? = enabled? == true or enabled_budget?(budget_tokens)

    reasoning_shape(
      mode_from_signals(enable?, disable?),
      nil,
      normalize_budget(budget_tokens),
      enable? or disable?
    )
  end

  defp normalize_thinking_toggle_requested(opts) do
    thinking =
      opts[:thinking] ||
        fetch_value(opts[:provider_options], :thinking)

    disable? = fetch_value(thinking, :type) == "disabled"
    enable? = fetch_value(thinking, :type) == "enabled"

    reasoning_shape(mode_from_signals(enable?, disable?), nil, nil, enable? or disable?)
  end

  defp normalize_zenmux_requested(opts) do
    provider_opts = opts[:provider_options] || []
    reasoning = opts[:reasoning] || fetch_value(provider_opts, :reasoning)

    effort =
      normalize_reasoning_effort(
        opts[:reasoning_effort] || fetch_value(provider_opts, :reasoning_effort)
      )

    depth_effort =
      normalize_reasoning_effort(fetch_value(reasoning, :depth))

    disable? =
      fetch_value(reasoning, :enable) == false or
        effort == :none

    enable? =
      fetch_value(reasoning, :enable) == true or
        depth_effort in @canonical_reasoning_efforts or
        effort in @canonical_reasoning_efforts

    effective_effort =
      depth_effort ||
        effort

    reasoning_shape(
      mode_from_signals(enable?, disable?),
      effective_effort,
      nil,
      enable? or disable?
    )
  end

  defp normalize_effort_effective(body) when is_map(body) do
    effort =
      normalize_reasoning_effort(
        fetch_value(body, :reasoning, :effort) ||
          fetch_value(body, :reasoning_effort)
      )

    disable? = effort == :none
    enable? = effort in @canonical_reasoning_efforts

    reasoning_shape(mode_from_signals(enable?, disable?), effort, nil, enable? or disable?)
  end

  defp normalize_effort_effective(_body), do: disabled_reasoning_shape()

  defp normalize_openai_or_thinking_effective(body) do
    shape = normalize_effort_effective(body)

    if shape.mode == :enabled do
      shape
    else
      merge_reasoning_shapes(shape, normalize_platform_anthropic_effective(body))
    end
  end

  defp normalize_thinking_effective(body) when is_map(body) do
    thinking = fetch_value(body, :thinking)
    budget_tokens = fetch_value(thinking, :budget_tokens)

    disable? =
      fetch_value(thinking, :type) in @anthropic_thinking_off_types or
        budget_tokens == 0

    enable? =
      fetch_value(thinking, :type) in @anthropic_thinking_on_types or
        enabled_budget?(budget_tokens)

    reasoning_shape(
      mode_from_signals(enable?, disable?),
      adaptive_thinking_effort(thinking, body),
      normalize_budget(budget_tokens),
      enable? or disable?
    )
  end

  defp normalize_thinking_effective(_body), do: disabled_reasoning_shape()

  defp adaptive_thinking_effort(thinking, container) do
    if fetch_value(thinking, :type) == "adaptive" do
      container
      |> fetch_value(:output_config, :effort)
      |> normalize_reasoning_effort()
    end
  end

  defp normalize_platform_anthropic_effective(body) do
    shape = normalize_thinking_effective(body)

    if shape.mode == :enabled do
      shape
    else
      fields =
        fetch_value(body, :additionalModelRequestFields) ||
          fetch_value(body, :additional_model_request_fields)

      thinking = fetch_value(fields, :thinking)
      budget_tokens = fetch_value(thinking, :budget_tokens)

      disable? =
        fetch_value(thinking, :type) in @anthropic_thinking_off_types or
          budget_tokens == 0

      enable? =
        fetch_value(thinking, :type) in @anthropic_thinking_on_types or
          enabled_budget?(budget_tokens)

      merge_reasoning_shapes(
        shape,
        reasoning_shape(
          mode_from_signals(enable?, disable?),
          adaptive_thinking_effort(thinking, fields),
          normalize_budget(budget_tokens),
          enable? or disable?
        )
      )
    end
  end

  defp normalize_google_effective(body) when is_map(body) do
    thinking_level =
      fetch_value(body, :generationConfig, :thinkingConfig, :thinkingLevel) ||
        fetch_value(body, :thinkingConfig, :thinkingLevel)

    budget_tokens =
      fetch_value(body, :generationConfig, :thinkingConfig, :thinkingBudget) ||
        fetch_value(body, :thinkingConfig, :thinkingBudget)

    if thinking_level do
      effort = thinking_level_to_effort(thinking_level)
      reasoning_shape(:enabled, effort, nil, true)
    else
      disable? = budget_tokens == 0
      enable? = enabled_budget?(budget_tokens)

      reasoning_shape(
        mode_from_signals(enable?, disable?),
        nil,
        normalize_budget(budget_tokens),
        enable? or disable?
      )
    end
  end

  defp normalize_google_effective(_body), do: disabled_reasoning_shape()

  defp thinking_level_to_effort("minimal"), do: :minimal
  defp thinking_level_to_effort("low"), do: :low
  defp thinking_level_to_effort("medium"), do: :medium
  defp thinking_level_to_effort("high"), do: :high
  defp thinking_level_to_effort(:minimal), do: :minimal
  defp thinking_level_to_effort(:low), do: :low
  defp thinking_level_to_effort(:medium), do: :medium
  defp thinking_level_to_effort(:high), do: :high
  defp thinking_level_to_effort(_), do: nil

  defp normalize_alibaba_effective(body) when is_map(body) do
    enabled? = fetch_value(body, :enable_thinking)
    budget_tokens = fetch_value(body, :thinking_budget)
    disable? = enabled? == false or budget_tokens == 0
    enable? = enabled? == true or enabled_budget?(budget_tokens)

    reasoning_shape(
      mode_from_signals(enable?, disable?),
      nil,
      normalize_budget(budget_tokens),
      enable? or disable?
    )
  end

  defp normalize_alibaba_effective(_body), do: disabled_reasoning_shape()

  defp normalize_thinking_toggle_effective(body) when is_map(body) do
    thinking = fetch_value(body, :thinking)

    disable? = fetch_value(thinking, :type) == "disabled"
    enable? = fetch_value(thinking, :type) == "enabled"

    reasoning_shape(mode_from_signals(enable?, disable?), nil, nil, enable? or disable?)
  end

  defp normalize_thinking_toggle_effective(_body), do: disabled_reasoning_shape()

  defp normalize_zenmux_effective(body) when is_map(body) do
    reasoning = fetch_value(body, :reasoning)

    direct_effort =
      fetch_value(body, :reasoning_effort)
      |> normalize_reasoning_effort()

    depth_effort =
      fetch_value(reasoning, :depth)
      |> normalize_reasoning_effort()

    disable? =
      fetch_value(reasoning, :enable) == false or
        direct_effort == :none

    enable? =
      fetch_value(reasoning, :enable) == true or
        depth_effort in @canonical_reasoning_efforts or
        direct_effort in @canonical_reasoning_efforts

    reasoning_shape(
      mode_from_signals(enable?, disable?),
      depth_effort || direct_effort,
      nil,
      enable? or disable?
    )
  end

  defp normalize_zenmux_effective(_body), do: disabled_reasoning_shape()

  defp reasoning_shape(mode, effort, budget_tokens, explicit?) do
    %{
      mode: mode,
      effort: effort,
      budget_tokens: budget_tokens,
      explicit?: explicit?
    }
  end

  defp disabled_reasoning_shape do
    %{mode: :disabled, effort: nil, budget_tokens: nil, explicit?: false}
  end

  defp merge_reasoning_shapes(primary, secondary) do
    cond do
      primary.explicit? and primary.mode == :disabled -> primary
      secondary.explicit? and secondary.mode == :disabled -> secondary
      primary.explicit? and primary.mode == :enabled -> primary
      secondary.explicit? and secondary.mode == :enabled -> secondary
      primary.explicit? -> primary
      secondary.explicit? -> secondary
      true -> primary
    end
  end

  defp mode_from_signals(enable?, disable?) do
    cond do
      disable? -> :disabled
      enable? -> :enabled
      true -> :disabled
    end
  end

  defp normalize_reasoning_effort(nil), do: nil
  defp normalize_reasoning_effort(:none), do: :none
  defp normalize_reasoning_effort("none"), do: :none

  defp normalize_reasoning_effort(effort) when effort in @canonical_reasoning_efforts do
    effort
  end

  defp normalize_reasoning_effort(effort) when is_binary(effort) do
    trimmed = String.trim(effort)

    case trimmed do
      "" ->
        nil

      value ->
        try do
          value
          |> String.to_existing_atom()
          |> normalize_reasoning_effort()
        rescue
          ArgumentError -> nil
        end
    end
  end

  defp normalize_reasoning_effort(_effort), do: nil

  defp normalize_budget(budget_tokens) when is_integer(budget_tokens) and budget_tokens > 0,
    do: budget_tokens

  defp normalize_budget(_budget_tokens), do: nil

  defp enabled_budget?(budget) when is_integer(budget), do: budget > 0
  defp enabled_budget?(_budget), do: false

  defp reasoning_supported?(model, operation) do
    operation in @reasoning_operations and ModelHelpers.reasoning_enabled?(model)
  end

  defp contract_and_body_for(%LLMDB.Model{} = model, opts, request_source) do
    case Keyword.get(opts, :telemetry_reasoning_contract) do
      nil ->
        case request_reasoning_contract_and_body(request_source, model) do
          {nil, body_source} -> {reasoning_contract(model), body_source}
          {contract, body_source} -> {contract, body_source}
        end

      contract ->
        {contract, :unloaded}
    end
  end

  defp request_reasoning_contract(request_source, model) do
    {contract, _body_source} = request_reasoning_contract_and_body(request_source, model)
    contract
  end

  defp request_reasoning_contract_and_body(%Request{} = request, model) do
    case formatter_reasoning_contract(Request.get_private(request, :formatter)) do
      nil ->
        provider_request_reasoning_contract(
          model,
          request.options[:model_family] || request.private[:model_family],
          request
        )

      contract ->
        {contract, :unloaded}
    end
  end

  defp request_reasoning_contract_and_body(body, model) when is_map(body) do
    provider_request_reasoning_contract(model, nil, body)
  end

  defp request_reasoning_contract_and_body(_request_source, _model), do: {nil, :unloaded}

  defp formatter_reasoning_contract(formatter)
       when is_atom(formatter) and not is_nil(formatter) do
    if Code.ensure_loaded?(formatter) and
         function_exported?(formatter, :resolved_reasoning_contract, 0) do
      formatter.resolved_reasoning_contract()
    end
  end

  defp formatter_reasoning_contract(_formatter), do: nil

  defp provider_request_reasoning_contract(model, model_family, request_or_body) do
    case declaring_provider(model, :resolved_request_reasoning_contract, 2) do
      {:ok, provider_module} ->
        body = request_body_source(request_or_body)
        {provider_module.resolved_request_reasoning_contract(model_family, body), {:loaded, body}}

      :error ->
        {nil, :unloaded}
    end
  end

  defp reasoning_contract(model) do
    case declaring_provider(model, :resolved_reasoning_contract, 1) do
      {:ok, provider_module} -> provider_module.resolved_reasoning_contract(model)
      :error -> :unsupported
    end
  end

  defp declaring_provider(%LLMDB.Model{provider: provider}, name, arity) when is_atom(provider),
    do: ReqLLM.Provider.Declarations.first_party(provider, name, arity)

  defp declaring_provider(_model, _name, _arity), do: :error

  defp body_signal?(:openai_reasoning, body), do: openai_reasoning_body?(body)
  defp body_signal?(:anthropic_thinking, body), do: anthropic_thinking_body?(body)
  defp body_signal?(:google_reasoning, body), do: google_reasoning_body?(body)
  defp body_signal?(:alibaba_reasoning, body), do: alibaba_reasoning_body?(body)
  defp body_signal?(:thinking_toggle, body), do: thinking_toggle_body?(body)
  defp body_signal?(:zenmux_reasoning, body), do: zenmux_reasoning_body?(body)

  defp openai_reasoning_body?(body) do
    not is_nil(fetch_value(body, :reasoning, :effort)) or
      not is_nil(fetch_value(body, :reasoning_effort))
  end

  defp anthropic_thinking_body?(body) do
    not is_nil(fetch_value(body, :thinking, :type)) or
      not is_nil(fetch_value(body, :thinking, :budget_tokens)) or
      not is_nil(fetch_value(body, :additionalModelRequestFields, :thinking, :type)) or
      not is_nil(fetch_value(body, :additionalModelRequestFields, :thinking, :budget_tokens)) or
      not is_nil(fetch_value(body, :additional_model_request_fields, :thinking, :type)) or
      not is_nil(fetch_value(body, :additional_model_request_fields, :thinking, :budget_tokens))
  end

  defp google_reasoning_body?(body) do
    not is_nil(fetch_value(body, :generationConfig, :thinkingConfig, :thinkingBudget)) or
      not is_nil(fetch_value(body, :thinkingConfig, :thinkingBudget)) or
      not is_nil(fetch_value(body, :generationConfig, :thinkingConfig, :thinkingLevel)) or
      not is_nil(fetch_value(body, :thinkingConfig, :thinkingLevel))
  end

  defp alibaba_reasoning_body?(body) do
    not is_nil(fetch_value(body, :enable_thinking)) or
      not is_nil(fetch_value(body, :thinking_budget))
  end

  defp thinking_toggle_body?(body) do
    not is_nil(fetch_value(body, :thinking, :type))
  end

  defp zenmux_reasoning_body?(body) do
    not is_nil(fetch_value(body, :reasoning, :enable)) or
      not is_nil(fetch_value(body, :reasoning, :depth)) or
      not is_nil(fetch_value(body, :reasoning_effort))
  end

  @doc false
  def hosted_model_family(%LLMDB.Model{} = model) do
    extra_family = hosted_extra_family(model)
    model_id = model.provider_model_id || model.id || ""

    cond do
      extra_family == :claude -> :claude
      extra_family == :gemini -> :gemini
      extra_family == :openai -> :openai
      String.starts_with?(model_id, "claude-") -> :claude
      String.starts_with?(model_id, "anthropic.claude") -> :claude
      String.starts_with?(model_id, "gemini-") -> :gemini
      String.starts_with?(model_id, "o1") -> :openai
      String.starts_with?(model_id, "o3") -> :openai
      String.starts_with?(model_id, "o4") -> :openai
      String.starts_with?(model_id, "gpt-") -> :openai
      String.starts_with?(model_id, "text-embedding") -> :openai
      String.starts_with?(model_id, "deepseek") -> :openai
      String.starts_with?(model_id, "mai-ds") -> :openai
      true -> :unknown
    end
  end

  defp hosted_extra_family(%LLMDB.Model{} = model) do
    extra_family =
      get_in(model, [Access.key(:extra, %{}), :family]) ||
        get_in(model, [Access.key(:extra, %{}), "family"])

    cond do
      is_binary(extra_family) and String.starts_with?(extra_family, "claude") ->
        :claude

      is_binary(extra_family) and String.starts_with?(extra_family, "gemini") ->
        :gemini

      is_binary(extra_family) and
          (String.starts_with?(extra_family, "gpt") or
             String.starts_with?(extra_family, "o1") or
             String.starts_with?(extra_family, "o3") or
             String.starts_with?(extra_family, "o4") or
             String.starts_with?(extra_family, "deepseek") or
             String.starts_with?(extra_family, "mai-ds")) ->
        :openai

      true ->
        :unknown
    end
  end

  defp first_present(primary, primary_key, secondary, secondary_key) do
    cond do
      keyword_has_key?(primary, primary_key) -> Keyword.get(primary, primary_key)
      has_value_key?(secondary, secondary_key) -> fetch_value(secondary, secondary_key)
      true -> nil
    end
  end

  defp keyword_has_key?(data, key) when is_list(data), do: Keyword.has_key?(data, key)
  defp keyword_has_key?(_data, _key), do: false

  defp has_value_key?(data, key) when is_map(data) do
    Map.has_key?(data, key) or Map.has_key?(data, Atom.to_string(key))
  end

  defp has_value_key?(data, key) when is_list(data) do
    Keyword.has_key?(data, key)
  end

  defp has_value_key?(_data, _key), do: false

  @doc false
  def fetch_value(data, key) do
    cond do
      is_map(data) ->
        cond do
          Map.has_key?(data, key) -> Map.get(data, key)
          Map.has_key?(data, Atom.to_string(key)) -> Map.get(data, Atom.to_string(key))
          true -> nil
        end

      Keyword.keyword?(data) ->
        Keyword.get(data, key)

      true ->
        nil
    end
  end

  @doc false
  def fetch_value(data, key1, key2) do
    data
    |> fetch_value(key1)
    |> fetch_value(key2)
  end

  @doc false
  def fetch_value(data, key1, key2, key3) do
    data
    |> fetch_value(key1)
    |> fetch_value(key2)
    |> fetch_value(key3)
  end
end

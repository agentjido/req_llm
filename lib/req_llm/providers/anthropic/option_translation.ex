defmodule ReqLLM.Providers.Anthropic.OptionTranslation do
  @moduledoc false

  import ReqLLM.Providers.Anthropic.Shared, only: [get_option: 2]

  @sampling_parameters [:temperature, :top_p, :top_k, :anthropic_top_k]

  @unsupported_parameters ~w(
    presence_penalty frequency_penalty logprobs top_logprobs response_format
  )a

  # Canonical reasoning effort token budgets for Anthropic models
  # These values are used across all providers hosting Anthropic models
  @reasoning_budget_minimal 512
  @reasoning_budget_low 1_024
  @reasoning_budget_medium 2_048
  @reasoning_budget_high 4_096
  @reasoning_budget_xhigh 8_192

  def translate_options(operation, model, opts) do
    translated_opts =
      opts
      |> translate_stop_parameter()
      |> translate_reasoning_effort(model)
      |> normalize_thinking_for_model(model)
      |> disable_thinking_for_forced_tool_choice(operation)
      |> remove_model_unsupported_parameters(model)
      |> remove_conflicting_sampling_params()
      |> translate_unsupported_parameters()

    warnings =
      thinking_off_warnings(opts, model) ++
        sampling_parameter_warnings(opts, translated_opts, model)

    {translated_opts, warnings}
  end

  def tool_call_id_policy(_operation, _model, _opts) do
    %{
      mode: :sanitize,
      invalid_chars_regex: ~r/[^A-Za-z0-9_-]/,
      enforce_turn_boundary: true
    }
  end

  def map_reasoning_effort_to_budget(effort) do
    case ReqLLM.Provider.Reasoning.normalize_effort(effort) do
      :none -> nil
      :minimal -> @reasoning_budget_minimal
      :low -> @reasoning_budget_low
      :medium -> @reasoning_budget_medium
      :high -> @reasoning_budget_high
      effort when effort in [:xhigh, :max] -> @reasoning_budget_xhigh
      _ -> @reasoning_budget_medium
    end
  end

  defp translate_reasoning_effort(opts, model) do
    {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)
    {reasoning_budget, opts} = Keyword.pop(opts, :reasoning_token_budget)

    case reasoning_effort do
      :none ->
        put_thinking_off(opts, model)

      :minimal ->
        put_reasoning_effort(opts, model, :minimal, reasoning_budget)

      :low ->
        put_reasoning_effort(opts, model, :low, reasoning_budget)

      :medium ->
        put_reasoning_effort(opts, model, :medium, reasoning_budget)

      :high ->
        put_reasoning_effort(opts, model, :high, reasoning_budget)

      :xhigh ->
        put_reasoning_effort(opts, model, :xhigh, reasoning_budget)

      :max ->
        put_reasoning_effort(opts, model, :max, reasoning_budget)

      :default ->
        put_default_reasoning_effort(opts, model)

      nil ->
        opts
    end
  end

  defp put_thinking_off(opts, model) do
    case adaptive_thinking_off_type(model) do
      nil -> opts
      type -> Keyword.put(opts, :thinking, %{type: type})
    end
  end

  defp adaptive_thinking_off_type(model) do
    if ReqLLM.ModelHelpers.adaptive_thinking_required?(model) do
      ReqLLM.ModelHelpers.anthropic_thinking_off_type(model)
    end
  end

  defp thinking_off_warnings(opts, model) do
    explicit_thinking = Keyword.get(opts, :thinking)

    cond do
      not thinking_off_unavailable?(model) ->
        []

      ReqLLM.ModelHelpers.anthropic_thinking_off?(explicit_thinking) ->
        [
          "#{model_name(model)} cannot turn thinking off and does not accept thinking type " <>
            "#{inspect(ReqLLM.MapAccess.get(explicit_thinking, :type))}. " <>
            "Use a lower reasoning_effort, such as :low, to reduce thinking."
        ]

      Keyword.get(opts, :reasoning_effort) == :none ->
        [
          "#{model_name(model)} cannot turn thinking off, so reasoning_effort: :none was not applied " <>
            "and the model thinks at its default effort. " <>
            "Use a lower reasoning_effort, such as :low, to reduce thinking."
        ]

      true ->
        []
    end
  end

  defp thinking_off_unavailable?(model) do
    ReqLLM.ModelHelpers.adaptive_thinking_required?(model) and
      ReqLLM.ModelHelpers.anthropic_thinking_types(model) != [] and
      is_nil(ReqLLM.ModelHelpers.anthropic_thinking_off_type(model))
  end

  defp sampling_parameter_warnings(opts, translated_opts, model) do
    Enum.flat_map(@sampling_parameters, fn key ->
      before = Keyword.get(opts, key)
      after_translation = Keyword.get(translated_opts, key)

      cond do
        is_nil(before) -> []
        is_nil(after_translation) -> [sampling_drop_warning(key, translated_opts, model)]
        after_translation != before -> [sampling_change_warning(key, before, after_translation)]
        true -> []
      end
    end)
  end

  defp sampling_drop_warning(key, translated_opts, model) do
    cond do
      sampling_unsupported?(model) ->
        "#{model_name(model)} does not accept #{inspect(key)}, so it was dropped from the request."

      thinking_on?(Keyword.get(translated_opts, :thinking)) ->
        "#{inspect(key)} is not compatible with extended thinking on #{model_name(model)}, " <>
          "so it was dropped from the request."

      key == :top_p ->
        ":top_p was dropped because :temperature is also set, and #{model_name(model)} " <>
          "accepts only one of them."

      true ->
        "#{inspect(key)} was dropped from the request to #{model_name(model)}."
    end
  end

  defp sampling_change_warning(key, before, after_translation) do
    "#{inspect(key)} was changed from #{inspect(before)} to #{inspect(after_translation)} " <>
      "because extended thinking requires it."
  end

  defp thinking_on?(thinking) when is_map(thinking),
    do: not ReqLLM.ModelHelpers.anthropic_thinking_off?(thinking)

  defp thinking_on?(_thinking), do: false

  defp model_name(%LLMDB.Model{} = model), do: model.provider_model_id || model.id || "This model"
  defp model_name(_model), do: "This model"

  defp put_reasoning_effort(opts, model, effort, reasoning_budget) do
    if ReqLLM.ModelHelpers.adaptive_thinking_required?(model) do
      opts
      |> Keyword.put(:thinking, %{type: "adaptive", display: "summarized"})
      |> put_output_effort(adaptive_effort(effort, model))
      |> remove_adaptive_thinking_sampling_params()
    else
      budget = reasoning_budget || map_reasoning_effort_to_budget(effort)

      opts
      |> Keyword.put(:thinking, %{type: "enabled", budget_tokens: budget})
      |> adjust_max_tokens_for_thinking(budget)
      |> adjust_top_p_for_thinking()
    end
  end

  defp put_default_reasoning_effort(opts, model) do
    if ReqLLM.ModelHelpers.adaptive_thinking_required?(model) do
      opts
      |> Keyword.put(:thinking, %{type: "adaptive", display: "summarized"})
      |> put_output_effort(adaptive_effort(:default, model))
      |> remove_adaptive_thinking_sampling_params()
    else
      opts
      |> Keyword.put(:thinking, %{type: "enabled"})
      |> adjust_top_p_for_thinking()
    end
  end

  defp normalize_thinking_for_model(opts, model) do
    if ReqLLM.ModelHelpers.adaptive_thinking_required?(model) do
      case Keyword.get(opts, :thinking) do
        %{type: "enabled"} = thinking ->
          opts
          |> Keyword.put(:thinking, %{type: "adaptive", display: "summarized"})
          |> put_output_effort(effort_from_thinking(thinking, model))
          |> remove_adaptive_thinking_sampling_params()

        %{"type" => "enabled"} = thinking ->
          opts
          |> Keyword.put(:thinking, %{type: "adaptive", display: "summarized"})
          |> put_output_effort(effort_from_thinking(thinking, model))
          |> remove_adaptive_thinking_sampling_params()

        %{type: "adaptive"} = thinking ->
          opts
          |> Keyword.put(:thinking, put_default_adaptive_thinking_display(thinking))
          |> remove_adaptive_thinking_sampling_params()

        %{"type" => "adaptive"} = thinking ->
          opts
          |> Keyword.put(:thinking, put_default_adaptive_thinking_display(thinking))
          |> remove_adaptive_thinking_sampling_params()

        thinking ->
          normalize_thinking_off(opts, thinking, model)
      end
    else
      opts
    end
  end

  defp normalize_thinking_off(opts, thinking, model) do
    with true <- ReqLLM.ModelHelpers.anthropic_thinking_off?(thinking),
         type when is_binary(type) <- ReqLLM.ModelHelpers.anthropic_thinking_off_type(model) do
      Keyword.put(opts, :thinking, %{type: type})
    else
      _ -> opts
    end
  end

  defp put_default_adaptive_thinking_display(%{display: _} = thinking), do: thinking
  defp put_default_adaptive_thinking_display(%{"display" => _} = thinking), do: thinking

  defp put_default_adaptive_thinking_display(%{"type" => _} = thinking),
    do: Map.put(thinking, "display", "summarized")

  defp put_default_adaptive_thinking_display(thinking),
    do: Map.put(thinking, :display, "summarized")

  defp put_output_effort(opts, effort) do
    Keyword.update(opts, :output_config, %{effort: effort}, fn
      config when is_map(config) -> Map.put(config, :effort, effort)
      config when is_list(config) -> Keyword.put(config, :effort, effort)
      _ -> %{effort: effort}
    end)
  end

  defp effort_from_thinking(thinking, model) do
    thinking
    |> get_option(:budget_tokens)
    |> budget_to_effort(model)
  end

  defp budget_to_effort(nil, model), do: adaptive_effort(:default, model)
  defp budget_to_effort(budget, _model) when budget >= @reasoning_budget_xhigh, do: "max"
  defp budget_to_effort(budget, _model) when budget >= @reasoning_budget_high, do: "high"
  defp budget_to_effort(budget, _model) when budget >= @reasoning_budget_medium, do: "medium"
  defp budget_to_effort(_budget, _model), do: "low"

  defp adaptive_effort(:minimal, _model), do: "low"
  defp adaptive_effort(:low, _model), do: "low"
  defp adaptive_effort(:medium, _model), do: "medium"
  defp adaptive_effort(:high, _model), do: "high"

  defp adaptive_effort(:xhigh, model) do
    cond do
      effort_supported?(model, :xhigh) -> "xhigh"
      effort_supported?(model, :max) -> "max"
      true -> "high"
    end
  end

  defp adaptive_effort(:max, model) do
    cond do
      effort_supported?(model, :max) -> "max"
      effort_supported?(model, :xhigh) -> "xhigh"
      true -> "high"
    end
  end

  defp adaptive_effort(:default, _model), do: "medium"

  defp effort_supported?(%LLMDB.Model{} = model, effort) do
    model_capability(model, [:reasoning, :effort, :values])
    |> normalized_effort_values()
    |> Enum.member?(Atom.to_string(effort)) or
      model_extra(model, [:provider_capabilities, :effort, effort, :supported]) == true or
      model_extra(model, [:capabilities, :effort, effort, :supported]) == true
  end

  defp effort_supported?(_model, _effort), do: false

  defp normalized_effort_values(values) when is_list(values) do
    Enum.map(values, fn
      value when is_atom(value) -> Atom.to_string(value)
      value when is_binary(value) -> value
      _ -> nil
    end)
  end

  defp normalized_effort_values(_values), do: []

  defp remove_model_unsupported_parameters(opts, model) do
    if sampling_unsupported?(model) do
      Keyword.drop(opts, [:temperature, :top_p, :top_k, :anthropic_top_k])
    else
      opts
    end
  end

  defp sampling_unsupported?(model) do
    model_extra(model, [:temperature]) == false or
      ReqLLM.ModelHelpers.adaptive_thinking_required?(model)
  end

  defp model_capability(%LLMDB.Model{capabilities: capabilities}, path),
    do: get_nested(capabilities, path)

  defp model_extra(%LLMDB.Model{extra: extra}, path), do: get_nested(extra, path)
  defp model_extra(_, _path), do: nil

  defp get_nested(value, []), do: value

  defp get_nested(value, [key | rest]) when is_map(value) do
    cond do
      Map.has_key?(value, key) -> get_nested(Map.get(value, key), rest)
      Map.has_key?(value, to_string(key)) -> get_nested(Map.get(value, to_string(key)), rest)
      true -> nil
    end
  end

  defp get_nested(_value, _path), do: nil

  defp adjust_max_tokens_for_thinking(opts, budget_tokens) do
    max_tokens = Keyword.get(opts, :max_tokens)

    cond do
      is_nil(max_tokens) ->
        opts

      max_tokens <= budget_tokens ->
        Keyword.put(opts, :max_tokens, budget_tokens + 201)

      true ->
        opts
    end
  end

  defp disable_thinking_for_forced_tool_choice(opts, operation) do
    thinking = Keyword.get(opts, :thinking)
    tool_choice = Keyword.get(opts, :tool_choice)

    cond do
      is_nil(thinking) ->
        opts

      ReqLLM.ModelHelpers.anthropic_thinking_off?(thinking) ->
        opts

      operation == :object and match?(%{type: "tool"}, tool_choice) ->
        opts
        |> Keyword.delete(:thinking)
        |> Keyword.delete(:output_config)

      match?(%{type: "tool"}, tool_choice) ->
        opts
        |> Keyword.delete(:thinking)
        |> Keyword.delete(:output_config)

      match?(%{type: "any"}, tool_choice) ->
        Keyword.put(opts, :tool_choice, %{type: "auto"})

      true ->
        opts
    end
  end

  defp adjust_top_p_for_thinking(opts) do
    opts
    |> adjust_parameter(:top_p, fn
      nil -> nil
      top_p when top_p < 0.95 -> 0.95
      top_p when top_p > 1.0 -> 1.0
      top_p -> top_p
    end)
    |> Keyword.delete(:temperature)
    |> Keyword.delete(:top_k)
    |> Keyword.delete(:anthropic_top_k)
  end

  defp remove_adaptive_thinking_sampling_params(opts) do
    opts
    |> Keyword.delete(:temperature)
    |> Keyword.delete(:top_p)
    |> Keyword.delete(:top_k)
    |> Keyword.delete(:anthropic_top_k)
  end

  defp adjust_parameter(opts, key, fun) do
    case Keyword.get(opts, key) do
      nil ->
        opts

      value ->
        case fun.(value) do
          nil -> opts
          new_value -> Keyword.put(opts, key, new_value)
        end
    end
  end

  defp remove_conflicting_sampling_params(opts) do
    has_temperature = Keyword.has_key?(opts, :temperature)
    has_top_p = Keyword.has_key?(opts, :top_p)

    if has_temperature and has_top_p do
      Keyword.delete(opts, :top_p)
    else
      opts
    end
  end

  defp translate_stop_parameter(opts) do
    case Keyword.get(opts, :stop) do
      nil ->
        opts

      stop when is_binary(stop) ->
        opts |> Keyword.delete(:stop) |> Keyword.put(:stop_sequences, [stop])

      stop when is_list(stop) ->
        opts |> Keyword.delete(:stop) |> Keyword.put(:stop_sequences, stop)
    end
  end

  defp translate_unsupported_parameters(opts) do
    Enum.reduce(@unsupported_parameters, opts, fn key, acc -> Keyword.delete(acc, key) end)
  end
end

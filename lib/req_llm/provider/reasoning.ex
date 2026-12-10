defmodule ReqLLM.Provider.Reasoning do
  @moduledoc false

  @type advisory :: %{
          required(:kind) => :ignored | :clamped | :unsupported | :lossy,
          required(:option) => atom(),
          required(:message) => String.t()
        }

  @effort_strings %{
    "none" => :none,
    "minimal" => :minimal,
    "low" => :low,
    "medium" => :medium,
    "high" => :high,
    "xhigh" => :xhigh,
    "max" => :max,
    "default" => :default
  }

  @type advisory_rules :: [
          {:budget, {:effort_controls, String.t()} | :thinking_budget}
          | {:effort, :gemini_thinking_level}
        ]

  @google_thinking_levels [:minimal, :low, :medium, :high, :xhigh]

  @spec normalize_options(keyword()) :: keyword()
  def normalize_options(opts) do
    opts
    |> normalize_thinking_flag()
    |> normalize_reasoning_alias()
  end

  @spec normalize_effort_option(keyword()) :: keyword()
  def normalize_effort_option(opts) do
    case Keyword.fetch(opts, :reasoning_effort) do
      {:ok, value} -> Keyword.put(opts, :reasoning_effort, normalize_effort(value))
      :error -> opts
    end
  end

  @spec normalize_effort(term()) :: term()
  def normalize_effort(value) when is_binary(value), do: Map.get(@effort_strings, value, value)
  def normalize_effort(value), do: value

  @spec advisories(module(), LLMDB.Model.t(), keyword(), keyword()) :: [advisory()]
  def advisories(provider_module, model, canonical_opts, translated_opts) do
    rules = advisory_rules(provider_id(provider_module, model))

    [
      ignored_budget_advisory(Keyword.get(rules, :budget), canonical_opts, translated_opts),
      effort_advisory(Keyword.get(rules, :effort), canonical_opts, translated_opts)
    ]
    |> Enum.reject(&is_nil/1)
  end

  @spec messages([advisory()]) :: [String.t()]
  def messages(advisories), do: Enum.map(advisories, & &1.message)

  defp normalize_thinking_flag(opts) do
    case Keyword.pop(opts, :thinking) do
      {nil, rest} -> rest
      {false, rest} -> rest
      {true, rest} -> rest
      {thinking, rest} when is_map(thinking) -> Keyword.put(rest, :thinking, thinking)
    end
  end

  defp normalize_reasoning_alias(opts) do
    case Keyword.pop(opts, :reasoning) do
      {nil, rest} ->
        rest

      {false, rest} ->
        rest

      {true, rest} ->
        Keyword.put_new(rest, :reasoning_effort, :medium)

      {"auto", rest} ->
        rest

      {value, rest} when is_map_key(@effort_strings, value) ->
        Keyword.put_new(rest, :reasoning_effort, Map.fetch!(@effort_strings, value))
    end
  end

  defp provider_id(provider_module, model) do
    if function_exported?(provider_module, :provider_id, 0) do
      provider_module.provider_id()
    else
      model.provider
    end
  end

  defp advisory_rules(provider) do
    case ReqLLM.Provider.Declarations.first_party(
           provider,
           :resolved_reasoning_advisory_rules,
           0
         ) do
      {:ok, provider_module} -> provider_module.resolved_reasoning_advisory_rules()
      :error -> []
    end
  end

  defp ignored_budget_advisory(budget_rule, canonical_opts, translated_opts) do
    case Keyword.fetch(canonical_opts, :reasoning_token_budget) do
      {:ok, budget} ->
        if !budget_consumed?(budget_rule, budget, translated_opts),
          do: ignored_budget(budget_rule)

      :error ->
        nil
    end
  end

  defp ignored_budget({:effort_controls, provider_name}) do
    %{
      kind: :ignored,
      option: :reasoning_token_budget,
      message:
        ":reasoning_token_budget is not supported by #{provider_name} effort controls and was ignored"
    }
  end

  defp ignored_budget(:thinking_budget) do
    %{
      kind: :ignored,
      option: :reasoning_token_budget,
      message:
        ":reasoning_token_budget was ignored because the Anthropic request did not enable budget-based thinking"
    }
  end

  defp budget_consumed?({:effort_controls, _provider_name}, _budget, _translated_opts),
    do: false

  defp budget_consumed?(:thinking_budget, budget, translated_opts) do
    case Keyword.get(translated_opts, :thinking) do
      %{budget_tokens: ^budget} -> true
      %{"budget_tokens" => ^budget} -> true
      _ -> false
    end
  end

  defp budget_consumed?(_budget_rule, _budget, _translated_opts), do: true

  defp effort_advisory(:gemini_thinking_level, canonical_opts, translated_opts) do
    effort = canonical_opts |> Keyword.get(:reasoning_effort) |> normalize_effort()
    level = translated_opts |> Keyword.get(:google_thinking_level) |> normalize_effort()

    case {effort, level} do
      {:none, level} when level in @google_thinking_levels ->
        %{
          kind: :lossy,
          option: :reasoning_effort,
          message:
            ":reasoning_effort :none has no exact Gemini thinking-level mapping and was translated to #{inspect(level)}"
        }

      {effort, level}
      when effort in [:minimal, :low, :medium, :high, :xhigh, :max] and
             level in @google_thinking_levels and effort != level ->
        %{
          kind: :clamped,
          option: :reasoning_effort,
          message:
            ":reasoning_effort #{inspect(effort)} was clamped to Gemini thinking level #{inspect(level)}"
        }

      _ ->
        nil
    end
  end

  defp effort_advisory(_effort_rule, _canonical_opts, _translated_opts), do: nil
end

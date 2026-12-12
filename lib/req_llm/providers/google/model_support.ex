defmodule ReqLLM.Providers.Google.ModelSupport do
  @moduledoc false

  @thinking_level_ranks %{minimal: 0, low: 1, medium: 2, high: 3, xhigh: 4}

  @doc false
  def translate_reasoning_effort_to_budget(effort, _model) do
    case ReqLLM.Provider.Reasoning.normalize_effort(effort) do
      :none -> 0
      :minimal -> 2_048
      :low -> 4_096
      :medium -> 8_192
      :high -> 16_384
      top when top in [:xhigh, :max] -> 32_768
      budget when is_integer(budget) -> budget
      _ -> 8_192
    end
  end

  @doc false
  def translate_reasoning_effort_to_level(effort, model) do
    supported = supported_thinking_levels(model)
    xhigh_target = if(:xhigh in supported, do: :xhigh, else: :high)

    effort
    |> ReqLLM.Provider.Reasoning.normalize_effort()
    |> case do
      :none -> :minimal
      same when same in [:minimal, :low, :medium, :high] -> same
      top when top in [:xhigh, :max] -> xhigh_target
      _ -> :medium
    end
    |> closest_supported_thinking_level(supported)
  end

  defp closest_supported_thinking_level(level, []), do: level

  defp closest_supported_thinking_level(level, supported) do
    requested_rank = Map.fetch!(@thinking_level_ranks, level)

    Enum.min_by(supported, fn choice ->
      rank = Map.fetch!(@thinking_level_ranks, choice)
      {abs(rank - requested_rank), rank}
    end)
  end

  @doc false
  def supported_thinking_levels(%LLMDB.Model{} = model) do
    [
      get_nested(model.capabilities, [:reasoning, :effort, :values]),
      extra_thinking_levels(model.extra),
      known_thinking_levels(model)
    ]
    |> Enum.find_value([], fn levels ->
      case normalize_thinking_levels(levels) do
        [] -> nil
        normalized -> normalized
      end
    end)
  end

  def supported_thinking_levels(_model), do: []

  defp extra_thinking_levels(extra) do
    extra
    |> get_nested([:reasoning_options])
    |> List.wrap()
    |> Enum.find_value([], fn option ->
      case {get_nested(option, [:type]), get_nested(option, [:values])} do
        {type, values} when type in ["effort", :effort] and is_list(values) and values != [] ->
          values

        _ ->
          nil
      end
    end)
  end

  defp normalize_thinking_levels(levels) do
    levels
    |> List.wrap()
    |> Enum.map(&ReqLLM.Provider.Reasoning.normalize_effort/1)
    |> Enum.filter(&Map.has_key?(@thinking_level_ranks, &1))
    |> Enum.uniq()
  end

  @three_levels ~w(gemini-4-carbon gemini-4-argon gemini-3.8-flash gemini-3.7-flash gemini-3.1-pro gemini-2.5-pro)

  defp known_thinking_levels(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id]
    |> Enum.find_value([], &known_thinking_levels/1)
  end

  defp known_thinking_levels(model_id) when is_binary(model_id) do
    model_name = google_model_name(model_id)

    cond do
      model_name_matches?(model_name, "gemini-4-hydrogen") -> [:low, :medium, :high, :xhigh]
      Enum.any?(@three_levels, &model_name_matches?(model_name, &1)) -> [:low, :medium, :high]
      true -> nil
    end
  end

  defp known_thinking_levels(_model_id), do: nil

  defp model_name_matches?(model_name, base_name) do
    model_name == base_name or
      String.starts_with?(model_name, base_name <> "-") or
      String.starts_with?(model_name, base_name <> ":")
  end

  @doc false
  def google_model_name(model_id) do
    model_id
    |> String.split("/")
    |> List.last()
    |> String.replace_prefix("google:", "")
  end

  @doc false
  defdelegate get_nested(value, path), to: ReqLLM.MapAccess

  def supports_xhigh_thinking?(%LLMDB.Model{} = model) do
    case supported_thinking_levels(model) do
      [] -> not known_pre_gemini_4?(model)
      levels -> :xhigh in levels
    end
  end

  def supports_xhigh_thinking?(model_id) when is_binary(model_id) and model_id != "" do
    case known_thinking_levels(model_id) do
      nil -> not known_pre_gemini_4?(model_id)
      levels -> :xhigh in levels
    end
  end

  def supports_xhigh_thinking?(_), do: false

  defp known_pre_gemini_4?(model), do: matches_version?(model, &(&1 < 4))

  @doc false
  def legacy_gemini_version?(model), do: matches_version?(model, &(&1 < 3))

  @doc false
  def gemini_3_family?(model), do: matches_version?(model, &(&1 == 3))

  @doc false
  def gemini_3_or_later?(model), do: matches_version?(model, &(&1 >= 3))

  defp matches_version?(%LLMDB.Model{} = model, predicate) do
    Enum.any?(
      [model.provider_model_id, model.model, model.id, model.family],
      &matches_version?(&1, predicate)
    )
  end

  defp matches_version?(id, predicate) when is_binary(id) do
    case Regex.run(~r/^gemini-(\d+)/, google_model_name(id)) do
      [_, major] -> predicate.(String.to_integer(major))
      _ -> false
    end
  end

  defp matches_version?(_, _), do: false

  @doc false
  def modern_gemini_parameters?(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id]
    |> Enum.any?(&modern_gemini_parameters?/1)
  end

  def modern_gemini_parameters?(id) when is_binary(id) do
    name = google_model_name(id)

    case Regex.run(~r/^gemini-(\d+)(?:\.(\d+))?/, name) do
      [_, major, minor] ->
        String.to_integer(major) > 3 or
          (String.to_integer(major) == 3 and String.to_integer(minor) >= 6) or
          model_name_matches?(name, "gemini-3.5-flash-lite")

      [_, major] ->
        String.to_integer(major) > 3

      _ ->
        false
    end
  end

  def modern_gemini_parameters?(_), do: false

  @doc false
  def imagen_model_id?(id) when is_binary(id), do: String.contains?(id, "imagen")
  def imagen_model_id?(_), do: false
end

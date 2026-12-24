defmodule ReqLLM.Providers.Google.ModelCapabilities do
  @moduledoc false

  @type thinking_level :: :minimal | :low | :medium | :high | :xhigh

  @thinking_level_ranks %{minimal: 0, low: 1, medium: 2, high: 3, xhigh: 4}

  @unnumbered_gemini_models [{"gemini-helium", 4}]

  @spec translate_reasoning_effort_to_budget(term(), term()) :: integer()
  def translate_reasoning_effort_to_budget(effort, _model) do
    case ReqLLM.Provider.Reasoning.normalize_effort(effort) do
      :none -> 0
      :minimal -> 2_048
      :low -> 4_096
      :medium -> 8_192
      :high -> 16_384
      :xhigh -> 32_768
      :max -> 32_768
      budget when is_integer(budget) -> budget
      _ -> 8_192
    end
  end

  @spec translate_reasoning_effort_to_level(term(), term()) :: thinking_level()
  def translate_reasoning_effort_to_level(effort, model) do
    supported = supported_thinking_levels(model)
    xhigh_target = if(:xhigh in supported, do: :xhigh, else: :high)

    effort
    |> ReqLLM.Provider.Reasoning.normalize_effort()
    |> case do
      :none -> :minimal
      :minimal -> :minimal
      :low -> :low
      :medium -> :medium
      :high -> :high
      :xhigh -> xhigh_target
      :max -> xhigh_target
      _ -> :medium
    end
    |> closest_supported_thinking_level(model)
  end

  defp closest_supported_thinking_level(level, model) do
    case supported_thinking_levels(model) do
      [] ->
        level

      supported_levels ->
        requested_rank = Map.fetch!(@thinking_level_ranks, level)

        Enum.min_by(supported_levels, fn supported_level ->
          supported_rank = Map.fetch!(@thinking_level_ranks, supported_level)
          {abs(supported_rank - requested_rank), supported_rank}
        end)
    end
  end

  @spec supported_thinking_levels(term()) :: [thinking_level()]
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

  @spec known_thinking_levels(term()) :: [thinking_level()] | nil
  def known_thinking_levels(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id]
    |> Enum.find_value([], &known_thinking_levels/1)
  end

  def known_thinking_levels(model_id) when is_binary(model_id) do
    model_name = google_model_name(model_id)

    cond do
      model_name_matches?(model_name, "gemini-4-hydrogen") -> [:low, :medium, :high, :xhigh]
      model_name_matches?(model_name, "gemini-helium") -> [:minimal, :low, :medium, :high, :xhigh]
      model_name_matches?(model_name, "gemini-4-carbon") -> [:low, :medium, :high]
      model_name_matches?(model_name, "gemini-4-argon") -> [:low, :medium, :high]
      model_name_matches?(model_name, "gemini-3.8-flash") -> [:low, :medium, :high]
      model_name_matches?(model_name, "gemini-3.7-flash") -> [:low, :medium, :high]
      model_name_matches?(model_name, "gemini-3.1-pro") -> [:low, :medium, :high]
      model_name_matches?(model_name, "gemini-2.5-pro") -> [:low, :medium, :high]
      true -> nil
    end
  end

  def known_thinking_levels(_model_id), do: nil

  defp model_name_matches?(model_name, base_name) do
    model_name == base_name or
      String.starts_with?(model_name, base_name <> "-") or
      String.starts_with?(model_name, base_name <> ":")
  end

  @spec google_model_name(String.t()) :: String.t()
  def google_model_name(model_id) do
    model_id
    |> String.split("/")
    |> List.last()
    |> String.replace_prefix("google:", "")
  end

  @spec get_nested(term(), [atom()]) :: term()
  def get_nested(value, []), do: value

  def get_nested(value, [key | rest]) when is_map(value) do
    cond do
      Map.has_key?(value, key) -> get_nested(Map.get(value, key), rest)
      Map.has_key?(value, to_string(key)) -> get_nested(Map.get(value, to_string(key)), rest)
      true -> nil
    end
  end

  def get_nested(_value, _path), do: nil

  @spec known_pre_gemini_4?(term()) :: boolean()
  def known_pre_gemini_4?(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id, model.family]
    |> Enum.any?(&known_pre_gemini_4?/1)
  end

  def known_pre_gemini_4?(id) when is_binary(id), do: gemini_major_version_below?(id, 4)

  def known_pre_gemini_4?(_), do: false

  @spec legacy_gemini_version?(term()) :: boolean()
  def legacy_gemini_version?(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id, model.family]
    |> Enum.any?(&legacy_gemini_version?/1)
  end

  def legacy_gemini_version?(id) when is_binary(id), do: gemini_major_version_below?(id, 3)

  def legacy_gemini_version?(_), do: false

  @spec gemini_3_family?(term()) :: boolean()
  def gemini_3_family?(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id, model.family]
    |> Enum.any?(&gemini_3_family?/1)
  end

  def gemini_3_family?(id) when is_binary(id), do: gemini_major_version(id) == 3

  def gemini_3_family?(_), do: false

  @spec modern_gemini_parameters?(term()) :: boolean()
  def modern_gemini_parameters?(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id]
    |> Enum.any?(&modern_gemini_parameters?/1)
  end

  def modern_gemini_parameters?(id) when is_binary(id) do
    name = google_model_name(id)

    case Regex.run(~r/^gemini-3\.(\d+)/, name) do
      [_, minor] ->
        String.to_integer(minor) >= 6 or model_name_matches?(name, "gemini-3.5-flash-lite")

      nil ->
        gemini_major_version_at_least?(name, 4)
    end
  end

  def modern_gemini_parameters?(_), do: false

  @spec gemini_3_or_later?(term()) :: boolean()
  def gemini_3_or_later?(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id, model.family]
    |> Enum.any?(&gemini_3_or_later?/1)
  end

  def gemini_3_or_later?(id) when is_binary(id), do: gemini_major_version_at_least?(id, 3)

  def gemini_3_or_later?(_), do: false

  defp gemini_major_version_at_least?(id, major) do
    case gemini_major_version(id) do
      nil -> false
      version -> version >= major
    end
  end

  defp gemini_major_version_below?(id, major) do
    case gemini_major_version(id) do
      nil -> false
      version -> version < major
    end
  end

  defp gemini_major_version(id) do
    name = google_model_name(id)

    case Regex.run(~r/^gemini-(\d+)/, name) do
      [_, major] -> String.to_integer(major)
      nil -> unnumbered_gemini_major_version(name)
    end
  end

  defp unnumbered_gemini_major_version(name) do
    Enum.find_value(@unnumbered_gemini_models, fn {base_name, major} ->
      if model_name_matches?(name, base_name), do: major
    end)
  end
end

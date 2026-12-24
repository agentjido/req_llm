defmodule ReqLLM.Providers.Google.RequestOptions do
  @moduledoc false

  alias ReqLLM.Providers.Google.InteractionsAPI
  alias ReqLLM.Providers.Google.ModelCapabilities

  defp has_grounding?(opts) do
    provider =
      opts
      |> Keyword.get(:provider_options, [])
      |> normalize_provider_opts_to_keyword()

    case Keyword.get(provider, :google_grounding) do
      m when is_map(m) and map_size(m) > 0 -> true
      _ -> false
    end
  end

  defp has_tools?(opts) do
    case Keyword.get(opts, :tools) do
      tools when is_list(tools) and tools != [] -> true
      _ -> false
    end
  end

  @spec resolve_api_version(keyword()) :: String.t() | nil
  def resolve_api_version(opts) when is_list(opts) do
    provider =
      opts
      |> Keyword.get(:provider_options, [])
      |> normalize_provider_opts_to_keyword()

    case Keyword.get(provider, :google_api_version) do
      "v1" -> "v1"
      "v1beta" -> "v1beta"
      _ -> nil
    end
  end

  @spec validate_version_feature_compat(keyword()) :: :ok | {:error, Exception.t()}
  def validate_version_feature_compat(processed_opts) do
    case {resolve_api_version(processed_opts), has_grounding?(processed_opts),
          has_tools?(processed_opts)} do
      {"v1", true, _} ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             ~s/google_grounding requires google_api_version: "v1beta" (or remove the v1 override to use the default)/
         )}

      {"v1", _, true} ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             ~s/function calling (tools) requires google_api_version: "v1beta" (or remove the v1 override to use the default)/
         )}

      _ ->
        :ok
    end
  end

  @spec normalize_url_context(keyword()) :: keyword()
  def normalize_url_context(provider_opts) do
    case Keyword.fetch(provider_opts, :google_url_context) do
      {:ok, value} when is_map(value) and map_size(value) == 0 ->
        Keyword.put(provider_opts, :google_url_context, true)

      _ ->
        provider_opts
    end
  end

  @spec normalize_response_modalities(keyword()) :: keyword()
  def normalize_response_modalities(provider_opts) do
    case Keyword.fetch(provider_opts, :response_modalities) do
      {:ok, modalities} when is_list(modalities) ->
        normalized = Enum.map(modalities, &normalize_response_modality/1)
        Keyword.put(provider_opts, :response_modalities, normalized)

      _ ->
        provider_opts
    end
  end

  defp normalize_response_modality(modality) when is_atom(modality) do
    modality
    |> Atom.to_string()
    |> normalize_response_modality()
  end

  defp normalize_response_modality(modality) when is_binary(modality) do
    modality
    |> String.trim()
    |> String.upcase()
  end

  defp normalize_response_modality(modality), do: modality

  @spec reject_object_tools_before_gemini_3(LLMDB.Model.t(), keyword()) ::
          :ok | {:error, Exception.t()}
  def reject_object_tools_before_gemini_3(%LLMDB.Model{} = model, opts) do
    if has_object_tools?(opts) and
         not InteractionsAPI.explicit_option?(opts, :agent) and
         not ModelCapabilities.gemini_3_or_later?(model) do
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter: pre_gemini_3_object_tools_message(model)
       )}
    else
      :ok
    end
  end

  defp has_object_tools?(opts) do
    explicit_tools? =
      case Keyword.get(opts, :tools) do
        tools when is_list(tools) and tools != [] -> true
        _ -> false
      end

    builtin_tools? =
      InteractionsAPI.interactions_mode?(opts) and
        (has_grounding?(opts) or
           Enum.any?(
             [
               :google_code_execution,
               :google_url_context,
               :google_file_search,
               :google_mcp_servers,
               :google_search_types
             ],
             fn key ->
               val =
                 Keyword.get(opts, key) ||
                   Keyword.get(
                     normalize_provider_opts_to_keyword(Keyword.get(opts, :provider_options, [])),
                     key
                   )

               val not in [nil, false, [], %{}]
             end
           ))

    explicit_tools? or builtin_tools?
  end

  @spec reject_object_tools_if_object(LLMDB.Model.t(), keyword()) :: :ok | {:error, Exception.t()}
  def reject_object_tools_if_object(model, opts) do
    if Keyword.get(opts, :operation) == :object do
      reject_object_tools_before_gemini_3(model, opts)
    else
      :ok
    end
  end

  defp pre_gemini_3_object_tools_message(model) do
    "tools are not supported with :object operation on pre-Gemini-3 models (#{object_tools_model_name(model)})"
  end

  defp object_tools_model_name(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id]
    |> Enum.find_value(fn
      id when is_binary(id) and id != "" -> ModelCapabilities.google_model_name(id)
      _ -> nil
    end)
  end

  @spec validate_gemini_options!(ReqLLM.Provider.operation(), LLMDB.Model.t(), keyword()) ::
          :ok | nil
  def validate_gemini_options!(operation, model, opts) when operation in [:chat, :object] do
    provider_opts =
      opts
      |> Keyword.get(:provider_options, [])
      |> normalize_provider_opts_to_keyword()

    all_opts = Keyword.merge(opts, provider_opts)

    case InteractionsAPI.validate_options(all_opts) do
      {:error, exception} -> raise exception
      :ok -> :ok
    end

    agent = Keyword.get(all_opts, :agent)

    if is_binary(agent) and agent != "" do
      :ok
    else
      validate_model_gemini_options!(model, all_opts)
    end
  end

  def validate_gemini_options!(_operation, _model, _opts), do: :ok

  @spec normalize_provider_opts_to_keyword(term()) :: keyword()
  def normalize_provider_opts_to_keyword(opts) when is_list(opts), do: opts

  def normalize_provider_opts_to_keyword(opts) when is_map(opts) do
    known_keys =
      Map.new(
        ReqLLM.Providers.Google.supported_provider_options() ++
          [:reasoning_effort, :reasoning_token_budget, :temperature, :top_p, :top_k],
        &{Atom.to_string(&1), &1}
      )

    Enum.flat_map(opts, fn
      {k, v} when is_atom(k) ->
        [{k, v}]

      {k, v} when is_binary(k) ->
        case Map.fetch(known_keys, k) do
          {:ok, atom_key} -> [{atom_key, v}]
          :error -> []
        end

      _ ->
        []
    end)
  end

  def normalize_provider_opts_to_keyword(_), do: []

  defp validate_model_gemini_options!(model, all_opts) do
    unsupported =
      if ModelCapabilities.gemini_3_or_later?(model), do: [:google_candidate_count], else: []

    unsupported =
      if ModelCapabilities.modern_gemini_parameters?(model) do
        unsupported ++
          [:temperature, :top_p, :top_k, :reasoning_token_budget, :google_thinking_budget]
      else
        unsupported
      end

    Enum.each(unsupported, fn key ->
      if Keyword.has_key?(all_opts, key) do
        raise ReqLLM.Error.Invalid.Parameter,
          parameter: "#{key} is not supported for this Gemini model"
      end
    end)

    interactions? = InteractionsAPI.interactions_mode?(all_opts)
    supported = ModelCapabilities.supported_thinking_levels(model)

    levels =
      cond do
        supported != [] ->
          supported

        interactions? and ModelCapabilities.legacy_gemini_version?(model) ->
          [:minimal, :low, :medium, :high]

        ModelCapabilities.gemini_3_family?(model) ->
          [:minimal, :low, :medium, :high]

        true ->
          []
      end

    level = Keyword.get(all_opts, :google_thinking_level)

    if level != nil and levels != [] and
         ReqLLM.Provider.Reasoning.normalize_effort(level) not in levels do
      raise ReqLLM.Error.Invalid.Parameter,
        parameter:
          "google_thinking_level #{inspect(level)} is not supported for this Gemini model"
    end
  end

  @spec reject_interactions_for_operation(ReqLLM.Provider.operation(), keyword() | map()) ::
          :ok | {:error, Exception.t()}
  def reject_interactions_for_operation(operation, opts) do
    check_opts =
      if operation == :image and is_list(opts) and not is_boolean(Keyword.get(opts, :background)) do
        Keyword.delete(opts, :background)
      else
        opts
      end

    case InteractionsAPI.resolve_mode(check_opts) do
      {:ok, :interactions} ->
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter:
             "google_api: :interactions and Interactions-only options are only supported for :chat and :object operations"
         )}

      {:ok, :generate_content} ->
        :ok

      {:error, _} = error ->
        error
    end
  end
end

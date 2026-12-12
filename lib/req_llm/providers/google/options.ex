defmodule ReqLLM.Providers.Google.Options do
  @moduledoc false

  import ReqLLM.Providers.Google.ModelSupport,
    only: [
      gemini_3_family?: 1,
      gemini_3_or_later?: 1,
      get_nested: 2,
      google_model_name: 1,
      legacy_gemini_version?: 1,
      modern_gemini_parameters?: 1,
      supported_thinking_levels: 1,
      translate_reasoning_effort_to_budget: 2,
      translate_reasoning_effort_to_level: 2
    ]

  alias ReqLLM.Providers.Google.InteractionsAPI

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

  @doc false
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

  @doc false
  def effective_base_url(processed_opts) do
    base_url = Keyword.get(processed_opts, :base_url)

    if base_url == ReqLLM.Providers.Google.default_base_url() or
         base_url == "https://generativelanguage.googleapis.com" do
      case resolve_api_version(processed_opts) do
        "v1" ->
          "https://generativelanguage.googleapis.com/v1"

        "v1beta" ->
          "https://generativelanguage.googleapis.com/v1beta"

        nil ->
          "https://generativelanguage.googleapis.com/v1beta"
      end
    else
      base_url || "https://generativelanguage.googleapis.com/v1beta"
    end
  end

  @doc false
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

  def validate_no_prefill(model, %ReqLLM.Context{} = context) do
    messages = ReqLLM.Context.to_list(context)

    if prefill_forbidden?(model) do
      last_message =
        Enum.reduce(messages, nil, fn message, last ->
          if message.role != :system and nonempty_gemini_message?(message),
            do: message,
            else: last
        end)

      case last_message do
        %{role: :assistant} ->
          {:error,
           ReqLLM.Error.Invalid.Parameter.exception(
             parameter:
               "This Gemini model does not support contexts ending with a non-empty assistant message (prefill). Append a user message or a tool result before requesting a response."
           )}

        _ ->
          :ok
      end
    else
      :ok
    end
  end

  defp prefill_forbidden?(model) do
    model_id =
      if model.provider == :google_vertex,
        do: model.provider_model_id || model.id,
        else: model.id

    if String.starts_with?(google_model_name(model_id), "gemini-") do
      modern_gemini_parameters?(model_id)
    else
      modern_gemini_parameters?(model.family) or
        modern_gemini_parameters?(get_nested(model.extra, [:family]))
    end
  end

  defp nonempty_gemini_message?(%{role: :tool}), do: true

  defp nonempty_gemini_message?(message) do
    List.wrap(message.tool_calls) != [] or
      Enum.any?(List.wrap(message.reasoning_details), fn
        %ReqLLM.Message.ReasoningDetails{provider: :google, text: text, signature: signature} ->
          text not in [nil, ""] or signature not in [nil, ""]

        _ ->
          false
      end) or Enum.any?(message.content, &nonempty_gemini_part?/1)
  end

  defp nonempty_gemini_part?(%ReqLLM.Message.ContentPart{type: :text, text: text}),
    do: is_binary(text) and String.trim(text) != ""

  defp nonempty_gemini_part?(%ReqLLM.Message.ContentPart{type: type})
       when type in [:image, :image_url, :video_url, :file],
       do: true

  defp nonempty_gemini_part?(_), do: false

  def pre_validate_options(operation, model, opts) do
    validate_gemini_options!(operation, model, opts)
    {raw_provider_opts, rest} = Keyword.pop(opts, :provider_options, [])
    provider_opts = normalize_provider_opts_to_keyword(raw_provider_opts)

    {effort, provider_opts} = Keyword.pop(provider_opts, :reasoning_effort)

    provider_opts =
      provider_opts
      |> normalize_response_modalities()
      |> normalize_url_context()

    use_thinking_level? = gemini_3_or_later?(model) or InteractionsAPI.interactions_mode?(opts)

    has_budget? =
      Keyword.get(rest, :reasoning_token_budget) != nil or
        Keyword.get(rest, :google_thinking_budget) != nil or
        Keyword.get(provider_opts, :google_thinking_budget) != nil or
        Keyword.get(provider_opts, :reasoning_token_budget) != nil

    has_level? =
      Keyword.get(rest, :google_thinking_level) != nil or
        Keyword.get(provider_opts, :google_thinking_level) != nil

    provider_opts =
      case {effort, use_thinking_level?} do
        {nil, _} ->
          provider_opts

        {_effort_value, true} when has_budget? or has_level? ->
          provider_opts

        {effort_value, true} ->
          level = translate_reasoning_effort_to_level(effort_value, model)
          Keyword.put(provider_opts, :google_thinking_level, level)

        {effort_value, false} ->
          budget = translate_reasoning_effort_to_budget(effort_value, model)

          case Keyword.fetch(provider_opts, :google_thinking_budget) do
            {:ok, existing} when is_integer(existing) and existing > 0 ->
              provider_opts

            {:ok, 0} ->
              Keyword.put(provider_opts, :google_thinking_budget, budget)

            :error ->
              Keyword.put(provider_opts, :google_thinking_budget, budget)
          end
      end

    {Keyword.put(rest, :provider_options, provider_opts), []}
  end

  defp normalize_url_context(provider_opts) do
    case Keyword.fetch(provider_opts, :google_url_context) do
      {:ok, value} when is_map(value) and map_size(value) == 0 ->
        Keyword.put(provider_opts, :google_url_context, true)

      _ ->
        provider_opts
    end
  end

  defp normalize_response_modalities(provider_opts) do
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

  def translate_options(:image, _model, opts) do
    opts =
      case {Keyword.get(opts, :aspect_ratio), Keyword.get(opts, :size)} do
        {ratio, _} when is_binary(ratio) and ratio != "" ->
          opts

        {nil, {w, h}} when is_integer(w) and is_integer(h) ->
          Keyword.put(opts, :aspect_ratio, infer_aspect_ratio(w, h))

        {nil, size_str} when is_binary(size_str) ->
          case parse_size(size_str) do
            {:ok, {w, h}} -> Keyword.put(opts, :aspect_ratio, infer_aspect_ratio(w, h))
            :error -> opts
          end

        _ ->
          opts
      end

    ReqLLM.Images.drop_openai_only_options(opts, "Google")
  end

  def translate_options(operation, model, opts) do
    validate_gemini_options!(operation, model, opts)
    {reasoning_budget, opts} = Keyword.pop(opts, :reasoning_token_budget)
    {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)
    use_thinking_level? = gemini_3_or_later?(model) or InteractionsAPI.interactions_mode?(opts)

    opts =
      cond do
        reasoning_budget ->
          Keyword.put(opts, :google_thinking_budget, reasoning_budget)

        reasoning_effort && use_thinking_level? && Keyword.has_key?(opts, :google_thinking_budget) ->
          opts

        reasoning_effort && use_thinking_level? && Keyword.has_key?(opts, :google_thinking_level) ->
          opts

        reasoning_effort && use_thinking_level? ->
          level = translate_reasoning_effort_to_level(reasoning_effort, model)
          Keyword.put(opts, :google_thinking_level, level)

        reasoning_effort ->
          budget = translate_reasoning_effort_to_budget(reasoning_effort, nil)
          Keyword.put(opts, :google_thinking_budget, budget)

        true ->
          opts
      end

    case Keyword.pop(opts, :stream?) do
      {nil, rest} ->
        {rest, []}

      {stream_value, rest} ->
        {Keyword.put(rest, :stream, stream_value), []}
    end
  end

  defp parse_size(size) when is_binary(size) do
    case String.split(size, "x") do
      [w, h] ->
        with {w_i, ""} <- Integer.parse(w),
             {h_i, ""} <- Integer.parse(h),
             true <- w_i > 0 and h_i > 0 do
          {:ok, {w_i, h_i}}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp infer_aspect_ratio(w, h) when is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    gcd = Integer.gcd(w, h)
    "#{div(w, gcd)}:#{div(h, gcd)}"
  end

  @doc false
  def reject_object_tools_before_gemini_3(%LLMDB.Model{} = model, opts) do
    if has_object_tools?(opts) and
         not InteractionsAPI.explicit_option?(opts, :agent) and
         not gemini_3_or_later?(model) do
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

  @doc false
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
      id when is_binary(id) and id != "" -> google_model_name(id)
      _ -> nil
    end)
  end

  @doc false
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

  defp normalize_provider_opts_to_keyword(opts) when is_list(opts), do: opts

  defp normalize_provider_opts_to_keyword(opts) when is_map(opts) do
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

  defp normalize_provider_opts_to_keyword(_), do: []

  defp validate_model_gemini_options!(model, all_opts) do
    unsupported =
      if gemini_3_or_later?(model), do: [:google_candidate_count], else: []

    unsupported =
      if modern_gemini_parameters?(model) do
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
    supported = supported_thinking_levels(model)

    levels =
      cond do
        supported != [] ->
          supported

        interactions? and legacy_gemini_version?(model) ->
          [:minimal, :low, :medium, :high]

        gemini_3_family?(model) ->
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

  def validate_interactions_gemini_options!(operation, model, opts) do
    validate_gemini_options!(operation, model, opts)
  end

  @doc false
  def interactions_request?(%ReqLLM.HTTP.Request{} = req) do
    api_type =
      ReqLLM.HTTP.Request.get_private(req, :google_api_type) || req.options[:google_api_type]

    case api_type do
      :interactions ->
        true

      :generate_content ->
        false

      _ ->
        opts = ReqLLM.HTTP.Request.get_private(req, :options) || Enum.to_list(req.options)
        operation = ReqLLM.HTTP.Request.get_private(req, :operation) || req.options[:operation]

        operation in [:chat, :object, nil] and
          InteractionsAPI.interactions_mode?(opts)
    end
  end

  @doc false
  def use_header_auth?(opts) do
    provider_options = Keyword.get(opts, :provider_options, [])
    Keyword.get(provider_options, :google_auth_header, true)
  end

  @doc false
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

defmodule ReqLLM.ProviderIdentityRemainderEqualityTest.OldModelResolver do
  @moduledoc false

  alias ReqLLM.MapAccess

  @type input ::
          String.t()
          | map()
          | {atom(), String.t(), keyword()}
          | {atom(), keyword()}
          | LLMDB.Model.t()
  @type warning :: String.t()
  @type result :: {:ok, LLMDB.Model.t(), [warning()]} | {:error, term()}
  @type provider_lookup :: (atom() -> {:ok, module()} | {:error, term()})

  @inline_model_example "%{provider: :openai, id: \"gpt-4o\"}"
  @inline_model_fields LLMDB.Model.__struct__(provider: :openai, id: "__inline__")
                       |> Map.from_struct()
                       |> Map.keys()
  @inline_model_field_strings Enum.map(@inline_model_fields, &Atom.to_string/1)
  @google_long_context_threshold 200_000
  @google_tiered_token_pricing %{
    "gemini-2.5-computer-use-preview-10-2025" => %{
      input: {1.25, 2.5},
      output: {10.0, 15.0}
    },
    "gemini-2.5-pro" => %{
      input: {1.25, 2.5},
      output: {10.0, 15.0},
      cache_read: {0.125, 0.25}
    }
  }

  @spec resolve(input(), provider_lookup()) :: result()
  def resolve(%LLMDB.Model{} = model, _provider_lookup) do
    model
    |> Map.from_struct()
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
    |> new_inline_model()
    |> normalize_model_result()
  end

  def resolve(%{} = attrs, _provider_lookup) when not is_struct(attrs) do
    case normalize_inline_model_attrs(attrs) do
      {:ok, normalized_attrs} ->
        normalized_attrs
        |> new_inline_model()
        |> normalize_inline_model_result(normalized_attrs)

      {:error, _} = error ->
        error
    end
  end

  def resolve({provider, model_id, _opts}, provider_lookup)
      when is_atom(provider) and is_binary(model_id) do
    provider
    |> resolve_catalog_model(model_id, provider_lookup)
    |> normalize_model_result()
  end

  def resolve({provider, kw}, provider_lookup) when is_atom(provider) and is_list(kw) do
    case kw[:id] || kw[:model] do
      id when is_binary(id) ->
        provider
        |> resolve_catalog_model(id, provider_lookup)
        |> normalize_model_result()

      _ ->
        {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: :model, value: kw)}
    end
  end

  def resolve(spec, provider_lookup) when is_binary(spec) do
    format = string_model_spec_format(spec, provider_lookup)

    case resolve_request_model(spec, format) do
      {:ok, model} ->
        normalize_model_result({:ok, model})

      {:error, {:not_found, provider, model_id}} ->
        provider
        |> resolve_provider_model_fallback(model_id, {:error, :not_found}, provider_lookup)
        |> normalize_model_result()

      {:error, :unknown_provider} ->
        spec
        |> resolve_string_model_fallback({:error, :unknown_provider}, provider_lookup)
        |> normalize_model_result()

      :use_catalog ->
        resolve_string_model(spec, format, provider_lookup)

      {:error, _reason} = error ->
        error
    end
  end

  def resolve(other, _provider_lookup) do
    {:error,
     ReqLLM.Error.Validation.Error.exception(message: "Invalid model spec: #{inspect(other)}")}
  end

  defp resolve_string_model(spec, format, provider_lookup) do
    case LLMDB.parse(spec, format) do
      {:ok, {provider, model_id}} ->
        {provider, model_id}
        |> resolve_loaded_catalog_model(provider_lookup)
        |> normalize_model_result()

      {:error, _reason} = error ->
        spec
        |> resolve_string_model_fallback(error, provider_lookup)
        |> normalize_model_result()
    end
  end

  defp new_inline_model(attrs) do
    with {:module, model_module} <- Code.ensure_loaded(LLMDB.Model),
         true <- function_exported?(model_module, :new_inline, 1) do
      Function.capture(model_module, :new_inline, 1).(attrs)
    else
      _ ->
        legacy_enrich = Module.concat(LLMDB, "Enrich")
        enriched = Function.capture(legacy_enrich, :enrich_model, 1).(attrs)
        LLMDB.Model.new(enriched)
    end
  end

  defp normalize_model_result({:ok, %LLMDB.Model{} = model}) do
    {:ok, normalize_model_metadata(model), []}
  end

  defp normalize_model_result({:ok, %LLMDB.Model{} = model, warnings}) do
    {:ok, normalize_model_metadata(model), warnings}
  end

  defp normalize_model_result(other), do: other

  defp apply_resolved_route(provider, resolved_id, model) do
    case LLMDB.Spec.strip_prefix(provider, resolved_id) do
      {_base_id, nil} ->
        {:ok, model}

      {_base_id, prefix} ->
        api_id = model.provider_model_id || resolved_id
        {base_api_id, _api_prefix} = LLMDB.Spec.strip_prefix(provider, api_id)
        {:ok, %{model | provider_model_id: prefix <> base_api_id}}
    end
  end

  defp normalize_inline_model_result({:ok, %LLMDB.Model{} = model}, _attrs) do
    {:ok, normalize_model_metadata(model), []}
  end

  defp normalize_inline_model_result({:error, errors}, attrs) when is_list(errors) do
    {:error, invalid_inline_model_error(attrs, errors)}
  end

  defp normalize_model_metadata(%LLMDB.Model{} = model) do
    model
    |> sync_legacy_model_field()
    |> normalize_catalog_extra()
    |> do_normalize_model_metadata()
  end

  defp normalize_catalog_extra(%LLMDB.Model{extra: extra} = model) when is_map(extra) do
    normalized_extra =
      extra
      |> copy_catalog_extra_key("family", :family)
      |> copy_catalog_extra_key("wire", :wire)
      |> normalize_catalog_wire()

    %{model | extra: normalized_extra}
  end

  defp normalize_catalog_extra(%LLMDB.Model{} = model), do: model

  defp copy_catalog_extra_key(extra, string_key, atom_key) do
    case {Map.has_key?(extra, atom_key), Map.fetch(extra, string_key)} do
      {false, {:ok, value}} -> Map.put(extra, atom_key, value)
      _ -> extra
    end
  end

  defp normalize_catalog_wire(%{wire: wire} = extra) when is_map(wire) do
    Map.put(extra, :wire, copy_catalog_extra_key(wire, "protocol", :protocol))
  end

  defp normalize_catalog_wire(extra), do: extra

  defp do_normalize_model_metadata(%LLMDB.Model{provider: :openai} = model) do
    protocol =
      get_in(model, [Access.key(:extra, %{}), :wire, :protocol]) ||
        get_in(model, [Access.key(:extra, %{}), "wire", "protocol"])

    model_id = model.provider_model_id || model.id || model.model

    if is_nil(protocol) and ReqLLM.Providers.OpenAI.AdapterHelpers.responses_model?(model_id) do
      extra = model.extra || %{}

      updated_extra =
        cond do
          Map.has_key?(extra, :wire) ->
            wire = if is_map(extra[:wire]), do: extra[:wire], else: %{}
            Map.put(extra, :wire, Map.put(wire, :protocol, "openai_responses"))

          Map.has_key?(extra, "wire") ->
            wire = if is_map(extra["wire"]), do: extra["wire"], else: %{}
            Map.put(extra, "wire", Map.put(wire, "protocol", "openai_responses"))

          true ->
            Map.put(extra, :wire, %{protocol: "openai_responses"})
        end

      %{model | extra: updated_extra}
    else
      model
    end
  end

  defp do_normalize_model_metadata(%LLMDB.Model{provider: :openai_codex} = model) do
    extra = model.extra || %{}
    updated_extra = put_wire_protocol(extra, "openai_codex_responses")
    %{model | extra: updated_extra}
  end

  defp do_normalize_model_metadata(%LLMDB.Model{provider: :google} = model) do
    normalize_google_pricing(model)
  end

  defp do_normalize_model_metadata(%LLMDB.Model{} = model), do: model

  defp sync_legacy_model_field(%LLMDB.Model{id: id, model: nil} = model) when is_binary(id) do
    %{model | model: id}
  end

  defp sync_legacy_model_field(%LLMDB.Model{} = model), do: model

  defp normalize_google_pricing(%LLMDB.Model{id: model_id} = model) do
    case Map.get(@google_tiered_token_pricing, model_id) do
      nil ->
        model

      tiered_rates ->
        pricing = model.pricing || %{currency: "USD"}
        components = ReqLLM.Pricing.components(model)

        updated_components =
          components
          |> Enum.reject(&google_tiered_component?/1)
          |> Kernel.++(google_tiered_components(tiered_rates))

        updated_cost = normalize_google_cost(model.cost, tiered_rates)

        %{model | pricing: Map.put(pricing, :components, updated_components), cost: updated_cost}
    end
  end

  defp google_tiered_components(tiered_rates) do
    [:input, :output, :cache_read]
    |> Enum.flat_map(fn key ->
      case Map.get(tiered_rates, key) do
        {standard_rate, long_context_rate} ->
          [
            google_tiered_component(
              "#{token_component_id(key)}.standard_context",
              standard_rate,
              %{input_tokens: %{lte: @google_long_context_threshold}}
            ),
            google_tiered_component(
              "#{token_component_id(key)}.long_context",
              long_context_rate,
              %{input_tokens: %{gt: @google_long_context_threshold}}
            )
          ]

        nil ->
          []
      end
    end)
  end

  defp google_tiered_component(id, rate, applies_when) do
    %{
      id: id,
      kind: "token",
      unit: "token",
      per: 1_000_000,
      rate: rate,
      applies_when: applies_when,
      charge_scope: "full_request"
    }
  end

  defp normalize_google_cost(cost, tiered_rates) do
    baseline_cost =
      Map.new(tiered_rates, fn {key, {standard_rate, _}} -> {key, standard_rate} end)

    if is_map(cost), do: Map.merge(cost, baseline_cost), else: baseline_cost
  end

  defp google_tiered_component?(component) do
    case pricing_component_id(component) do
      id when is_binary(id) ->
        Enum.any?([:input, :output, :cache_read], fn key ->
          token_component_match?(id, token_component_id(key))
        end)

      _ ->
        false
    end
  end

  defp pricing_component_id(component) when is_map(component) do
    case MapAccess.get(component, :id) do
      id when is_binary(id) -> id
      id when is_atom(id) -> Atom.to_string(id)
      _ -> nil
    end
  end

  defp token_component_match?(component_id, id) when is_binary(component_id) and is_binary(id) do
    component_id == id or String.starts_with?(component_id, id <> ".")
  end

  defp token_component_match?(_, _), do: false

  defp token_component_id(:input), do: "token.input"
  defp token_component_id(:output), do: "token.output"
  defp token_component_id(:cache_read), do: "token.cache_read"

  defp resolve_catalog_model(provider, model_id, provider_lookup) do
    spec = {provider, model_id}

    case resolve_request_model(spec, []) do
      {:ok, model} ->
        {:ok, model}

      {:error, reason} ->
        resolve_provider_model_fallback(provider, model_id, {:error, reason}, provider_lookup)

      :use_catalog ->
        resolve_loaded_catalog_model(spec, provider_lookup)
    end
  end

  defp resolve_loaded_catalog_model({provider, model_id} = spec, provider_lookup) do
    case LLMDB.Spec.resolve(spec) do
      {:ok, {resolved_provider, resolved_id, %LLMDB.Model{} = model}} ->
        apply_resolved_route(resolved_provider, resolved_id, model)

      {:error, _reason} = error ->
        resolve_provider_model_fallback(provider, model_id, error, provider_lookup)
    end
  end

  defp resolve_request_model(spec, format) do
    with {:module, llmdb} <- Code.ensure_loaded(LLMDB),
         true <- function_exported?(llmdb, :model, 3) do
      Function.capture(llmdb, :model, 2).(spec, Keyword.put(format, :request, true))
    else
      _ -> :use_catalog
    end
  end

  defp string_model_spec_format(spec, provider_lookup) do
    case String.split(spec, "@", parts: 2) do
      [_model_id, provider_name] ->
        case provider_atom_from_string(String.trim(provider_name), provider_lookup) do
          {:ok, _provider} -> [format: :at]
          _ -> []
        end

      _ ->
        []
    end
  end

  defp resolve_string_model_fallback(
         spec,
         {:error, :unknown_provider} = original_error,
         provider_lookup
       ) do
    candidates = [
      String.split(spec, "@", parts: 2),
      Enum.reverse(String.split(spec, ":", parts: 2))
    ]

    Enum.find_value(candidates, original_error, fn
      [model_id, provider_name] ->
        case provider_atom_from_string(String.trim(provider_name), provider_lookup) do
          {:ok, provider} ->
            resolve_catalog_model(provider, String.trim(model_id), provider_lookup)

          _ ->
            nil
        end

      _ ->
        nil
    end)
  end

  defp resolve_string_model_fallback(_spec, original_error, _provider_lookup), do: original_error

  defp resolve_provider_model_fallback(
         :openai_codex,
         model_id,
         _original_error,
         provider_lookup
       ) do
    case LLMDB.model(:openai, model_id) do
      {:ok, %LLMDB.Model{} = model} ->
        provider_model_id = model.provider_model_id || model.id || model.model
        {:ok, %{model | provider: :openai_codex, provider_model_id: provider_model_id}}

      {:error, _reason} ->
        resolve(%{provider: :openai_codex, id: model_id}, provider_lookup)
    end
  end

  defp resolve_provider_model_fallback(
         :github_copilot,
         model_id,
         _original_error,
         provider_lookup
       ) do
    resolve(
      %{
        provider: :github_copilot,
        id: model_id,
        extra: %{wire: %{protocol: "openai_chat"}}
      },
      provider_lookup
    )
  end

  defp resolve_provider_model_fallback(:mistral, model_id, _original_error, provider_lookup) do
    resolve(mistral_inline_model_attrs(model_id), provider_lookup)
  end

  defp resolve_provider_model_fallback(:minimax, model_id, _original_error, provider_lookup) do
    resolve(minimax_inline_model_attrs(model_id), provider_lookup)
  end

  defp resolve_provider_model_fallback(:typesafe, model_id, _original_error, provider_lookup) do
    resolve(
      %{
        provider: :typesafe,
        id: model_id,
        capabilities: %{chat: false, streaming: %{text: false, tool_calls: false}}
      },
      provider_lookup
    )
  end

  defp resolve_provider_model_fallback(provider, model_id, _original_error, provider_lookup) do
    case provider_lookup.(provider) do
      {:ok, _provider_module} ->
        with {:ok, model, warnings} <-
               resolve(%{provider: provider, id: model_id}, provider_lookup) do
          {:ok, model, [unverified_model_warning(provider, model_id) | warnings]}
        end

      {:error, _} ->
        {:error,
         ReqLLM.Error.Invalid.Provider.exception(
           provider: provider,
           message:
             "Provider :#{provider} is not available. Ensure the provider is properly configured or use an inline model spec."
         )}
    end
  end

  defp unverified_model_warning(provider, model_id) do
    """
    Using unverified model: #{provider}:#{model_id}

    This model is not in the LLMDB catalog. While it will work if the provider \
    supports this model ID, some features like pricing, token counting, and \
    capability detection may be unavailable.

    To suppress this warning, use an inline model spec:

        ReqLLM.model(%{provider: :#{provider}, id: "#{model_id}"})

    or, when model ids are dynamic (user- or database-configured), disable it \
    globally:

        config :req_llm, warn_unverified_models: false
    """
  end

  defp provider_atom_from_string(provider_name, provider_lookup) when is_binary(provider_name) do
    provider =
      provider_name
      |> String.replace("-", "_")
      |> String.to_existing_atom()

    case provider_lookup.(provider) do
      {:ok, _module} -> {:ok, provider}
      {:error, _} -> :error
    end
  rescue
    ArgumentError ->
      :error
  end

  defp put_wire_protocol(extra, protocol) do
    cond do
      Map.has_key?(extra, :wire) ->
        wire = if is_map(extra[:wire]), do: extra[:wire], else: %{}
        Map.put(extra, :wire, Map.put(wire, :protocol, protocol))

      Map.has_key?(extra, "wire") ->
        wire = if is_map(extra["wire"]), do: extra["wire"], else: %{}
        Map.put(extra, "wire", Map.put(wire, "protocol", protocol))

      true ->
        Map.put(extra, :wire, %{protocol: protocol})
    end
  end

  defp mistral_inline_model_attrs(model_id) do
    base_attrs = %{
      provider: :mistral,
      id: model_id,
      model: model_id,
      provider_model_id: model_id
    }

    if mistral_embedding_model?(model_id) do
      Map.put(base_attrs, :capabilities, %{embeddings: true})
    else
      Map.merge(base_attrs, %{
        capabilities: %{chat: true, tools: %{enabled: true}},
        extra: %{wire: %{protocol: "openai_chat"}}
      })
    end
  end

  defp mistral_embedding_model?(model_id) when is_binary(model_id) do
    String.contains?(model_id, "embed")
  end

  defp minimax_inline_model_attrs(model_id) do
    %{
      provider: :minimax,
      id: model_id,
      model: model_id,
      provider_model_id: model_id,
      capabilities: %{chat: true, tools: %{enabled: true}},
      limits: %{context: 204_800, output: 2048},
      extra: %{wire: %{protocol: "openai_chat"}}
    }
  end

  defp normalize_inline_model_attrs(attrs) do
    attrs = atomize_inline_model_keys(attrs)
    attrs = sync_inline_model_id_and_model(attrs)
    attrs = disable_typesafe_generation(attrs)

    cond do
      not valid_inline_model_provider?(attrs[:provider]) ->
        {:error,
         invalid_model_spec_error(
           attrs,
           "Inline model specs require :provider to be an atom or provider string. Example: #{@inline_model_example}"
         )}

      not valid_inline_model_identifier?(attrs) ->
        {:error,
         invalid_model_spec_error(
           attrs,
           "Inline model specs require :id or :model. Example: #{@inline_model_example}"
         )}

      true ->
        coerce_inline_model_provider(attrs)
    end
  end

  defp disable_typesafe_generation(%{provider: provider} = attrs)
       when provider in [:typesafe, "typesafe"] do
    capabilities = Map.get(attrs, :capabilities) || %{}
    streaming = Map.get(capabilities, :streaming) || %{}

    capabilities =
      capabilities
      |> Map.put(:chat, false)
      |> Map.put(:streaming, Map.merge(streaming, %{text: false, tool_calls: false}))

    Map.put(attrs, :capabilities, capabilities)
  end

  defp disable_typesafe_generation(attrs), do: attrs

  defp atomize_inline_model_keys(attrs) do
    Enum.reduce(attrs, attrs, fn
      {key, value}, acc when is_binary(key) and key in @inline_model_field_strings ->
        acc
        |> Map.delete(key)
        |> Map.put(String.to_existing_atom(key), value)

      _, acc ->
        acc
    end)
  end

  defp sync_inline_model_id_and_model(attrs) do
    id = Map.get(attrs, :id)
    model = Map.get(attrs, :model)

    cond do
      is_binary(id) and is_nil(model) ->
        Map.put(attrs, :model, id)

      is_binary(model) and is_nil(id) ->
        Map.put(attrs, :id, model)

      true ->
        attrs
    end
  end

  defp valid_inline_model_provider?(provider) do
    (is_atom(provider) and not is_nil(provider)) or is_binary(provider)
  end

  defp valid_inline_model_identifier?(attrs) do
    is_binary(Map.get(attrs, :id)) or is_binary(Map.get(attrs, :model))
  end

  defp coerce_inline_model_provider(%{provider: provider} = attrs) when is_binary(provider) do
    {:ok, Map.put(attrs, :provider, String.to_existing_atom(provider))}
  rescue
    ArgumentError ->
      {:error,
       invalid_model_spec_error(
         attrs,
         "Inline model specs require an existing provider atom or registered provider string. Got: #{inspect(provider)}"
       )}
  end

  defp coerce_inline_model_provider(attrs), do: {:ok, attrs}

  defp invalid_inline_model_error(attrs, errors) do
    message =
      errors
      |> Enum.take(3)
      |> Enum.map_join(", ", &format_inline_model_error/1)

    invalid_model_spec_error(
      attrs,
      "Invalid inline model spec: #{message}. Example: #{@inline_model_example}"
    )
  end

  defp format_inline_model_error(%Zoi.Error{path: path, message: message}) do
    case Enum.map(path, &to_string/1) do
      [] -> message
      path_segments -> "#{Enum.join(path_segments, ".")} #{message}"
    end
  end

  defp format_inline_model_error(other), do: inspect(other)

  defp invalid_model_spec_error(attrs, reason) do
    ReqLLM.Error.validation_error(:invalid_model_spec, reason, model: inspect(attrs))
  end
end

defmodule ReqLLM.ProviderIdentityRemainderEqualityTest.OldModelOperation do
  @moduledoc false

  @operations ~w(text embedding image speech transcription rerank ocr video all)a
  @image_providers ~w(openai google xai minimax azure)a
  @speech_providers ~w(openai elevenlabs stepfun stepfun_ai)a
  @transcription_providers ~w(openai groq elevenlabs openrouter stepfun stepfun_ai)a
  @rerank_providers ~w(cohere)a
  @video_providers ~w(minimax)a
  @operation_map for operation <- @operations,
                     into: %{},
                     do: {Atom.to_string(operation), operation}

  @execution_descriptors [
    %{
      operation: :chat,
      model_operation: :text,
      option_schema: {ReqLLM.Generation, :schema},
      evidence_category: "core",
      runtime_actions: [:prepare_execute, :stream],
      result_owner: ReqLLM.Generation,
      result_policy: :response,
      stream_result_policy: :stream_response
    },
    %{
      operation: :object,
      model_operation: :text,
      option_schema: {ReqLLM.Generation, :schema},
      evidence_category: "core",
      runtime_actions: [:prepare_execute, :prepare_stream],
      result_owner: ReqLLM.Generation,
      result_policy: :object_response,
      stream_result_policy: :object_stream_response
    },
    %{
      operation: :embedding,
      model_operation: :embedding,
      option_schema: {ReqLLM.Embedding, :schema},
      evidence_category: "embedding",
      runtime_actions: [:prepare_execute],
      result_owner: ReqLLM.Embedding,
      result_policy: :embedding_vectors,
      stream_result_policy: nil
    },
    %{
      operation: :image,
      model_operation: :image,
      option_schema: {ReqLLM.Images, :schema},
      evidence_category: "image",
      runtime_actions: [:execute, :stream],
      result_owner: ReqLLM.Images,
      result_policy: :image_response,
      stream_result_policy: :stream_response
    },
    %{
      operation: :speech,
      model_operation: :speech,
      option_schema: {ReqLLM.Speech, :schema},
      evidence_category: "speech",
      runtime_actions: [:prepare_execute],
      result_owner: ReqLLM.Speech,
      result_policy: :speech_result,
      stream_result_policy: nil
    },
    %{
      operation: :transcription,
      model_operation: :transcription,
      option_schema: {ReqLLM.Transcription, :schema},
      evidence_category: "transcription",
      runtime_actions: [:prepare_execute],
      result_owner: ReqLLM.Transcription,
      result_policy: :transcription_result,
      stream_result_policy: nil
    },
    %{
      operation: :rerank,
      model_operation: :rerank,
      option_schema: {ReqLLM.Rerank, :schema},
      evidence_category: "rerank",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Rerank,
      result_policy: :rerank_response,
      stream_result_policy: nil
    },
    %{
      operation: :ocr,
      model_operation: :ocr,
      option_schema: {ReqLLM.OCR, :schema},
      evidence_category: "ocr",
      runtime_actions: [:execute],
      result_owner: ReqLLM.OCR,
      result_policy: :ocr_result,
      stream_result_policy: nil
    },
    %{
      operation: :video,
      model_operation: :video,
      option_schema: {ReqLLM.Video, :schema},
      evidence_category: "video",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Video,
      result_policy: :video_task,
      stream_result_policy: nil
    },
    %{
      operation: :video_query,
      model_operation: :video,
      option_schema: {ReqLLM.Video, :schema},
      evidence_category: "video",
      runtime_actions: [:execute, :poll],
      result_owner: ReqLLM.Video,
      result_policy: :video_task,
      stream_result_policy: nil
    },
    %{
      operation: :video_upload,
      model_operation: :video,
      option_schema: {ReqLLM.Video, :schema},
      evidence_category: "video",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Video,
      result_policy: :video_file,
      stream_result_policy: nil
    },
    %{
      operation: :video_retrieve,
      model_operation: :video,
      option_schema: {ReqLLM.Video, :schema},
      evidence_category: "video",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Video,
      result_policy: :video_content,
      stream_result_policy: nil
    },
    %{
      operation: :compact,
      model_operation: :text,
      option_schema: {ReqLLM.Compaction, :schema},
      evidence_category: "core",
      runtime_actions: [:execute],
      result_owner: ReqLLM.Compaction,
      result_policy: :compaction_response,
      stream_result_policy: nil
    },
    %{
      operation: :evaluate,
      model_operation: nil,
      option_schema: {ReqLLM.Evaluation, :schema},
      evidence_category: nil,
      runtime_actions: [:prepare_execute],
      result_owner: ReqLLM.Evaluation,
      result_policy: :evaluation_result,
      stream_result_policy: nil
    }
  ]
  @execution_operations Enum.map(@execution_descriptors, & &1.operation)
  @descriptor_map Map.new(@execution_descriptors, &{&1.operation, &1})

  @type runtime_action :: :execute | :prepare_execute | :stream | :prepare_stream | :poll

  @type descriptor :: %{
          operation: atom(),
          model_operation: atom() | nil,
          option_schema: {module(), atom()},
          evidence_category: String.t() | nil,
          runtime_actions: [runtime_action()],
          result_owner: module(),
          result_policy: atom(),
          stream_result_policy: atom() | nil
        }

  @doc false
  @spec execution_operations() :: [atom()]
  def execution_operations, do: @execution_operations

  @doc false
  @spec descriptors() :: [descriptor()]
  def descriptors, do: @execution_descriptors

  @doc false
  @spec descriptor(atom()) :: {:ok, descriptor()} | :error
  def descriptor(operation), do: Map.fetch(@descriptor_map, operation)

  @doc false
  @spec descriptor!(atom()) :: descriptor()
  def descriptor!(operation) when is_map_key(@descriptor_map, operation),
    do: Map.fetch!(@descriptor_map, operation)

  @doc false
  @spec option_schema(atom()) :: term()
  def option_schema(operation) do
    {module, function} = descriptor!(operation).option_schema
    apply(module, function, [])
  end

  @doc false
  @spec evidence_category(atom()) :: String.t() | nil
  def evidence_category(operation), do: descriptor!(operation).evidence_category

  @doc false
  @spec runtime_actions(atom()) :: [runtime_action()]
  def runtime_actions(operation), do: descriptor!(operation).runtime_actions

  @doc false
  @spec result_policy(atom()) :: {module(), atom()}
  def result_policy(operation) do
    descriptor = descriptor!(operation)
    {descriptor.result_owner, descriptor.result_policy}
  end

  @doc false
  @spec stream_result_policy(atom()) :: {module(), atom()} | nil
  def stream_result_policy(operation) do
    case descriptor!(operation) do
      %{stream_result_policy: nil} -> nil
      descriptor -> {descriptor.result_owner, descriptor.stream_result_policy}
    end
  end

  @spec operations() :: [atom()]
  def operations, do: @operations

  @spec known?(atom()) :: boolean()
  def known?(operation), do: operation in @operations

  @spec names() :: [String.t()]
  def names, do: Map.keys(@operation_map) |> Enum.sort()

  @spec normalize(atom() | String.t() | nil) :: atom()
  def normalize(nil), do: :text
  def normalize(operation) when operation in @operations, do: operation
  def normalize(operation) when is_atom(operation), do: :unknown

  def normalize(operation) when is_binary(operation) do
    Map.get(@operation_map, String.downcase(String.trim(operation)), :unknown)
  end

  @spec supported?(LLMDB.Model.t() | map(), atom()) :: boolean()
  def supported?(_model, :all), do: true
  def supported?(model, :embedding), do: embedding?(model)
  def supported?(model, :image), do: image?(model)
  def supported?(model, :speech), do: speech?(model)
  def supported?(model, :transcription), do: transcription?(model)
  def supported?(model, :rerank), do: rerank?(model)
  def supported?(model, :ocr), do: ocr?(model)
  def supported?(model, :video), do: video?(model)
  def supported?(model, :text), do: text?(model)
  def supported?(_model, _operation), do: false

  @spec category(atom()) :: String.t()
  def category(:embedding), do: "embedding"
  def category(:image), do: "image"
  def category(:speech), do: "speech"
  def category(:transcription), do: "transcription"
  def category(:rerank), do: "rerank"
  def category(:ocr), do: "ocr"
  def category(:video), do: "video"
  def category(_operation), do: "core"

  @spec config_key(atom()) :: atom()
  def config_key(:all), do: :sample_text_models
  def config_key(operation), do: :"sample_#{operation}_models"

  @spec type(LLMDB.Model.t() | map()) :: String.t()
  def type(model) do
    cond do
      embedding?(model) -> "embedding"
      image_model?(model) -> "image"
      speech_model?(model) -> "speech"
      transcription_model?(model) -> "transcription"
      rerank_model?(model) -> "rerank"
      ocr_model?(model) -> "ocr"
      video_model?(model) -> "video"
      true -> "text"
    end
  end

  defp text?(model) do
    chat_enabled?(model) and
      not embedding?(model) and
      not image_model?(model) and
      not speech_model?(model) and
      not transcription_model?(model) and
      not rerank_model?(model) and
      not ocr_model?(model) and
      not video_model?(model)
  end

  defp chat_enabled?(model) do
    case capability(model, [:chat]) do
      false -> false
      _ -> modality?(model, :output, :text) or not image?(model)
    end
  end

  defp embedding?(model) do
    capability_present?(model, [:embeddings]) or
      field(model, :type) == "embedding" or
      modality?(model, :output, :embedding)
  end

  defp image?(model) do
    provider?(model, @image_providers) and image_model?(model)
  end

  defp speech?(model) do
    provider?(model, @speech_providers) and speech_model?(model) and
      stepfun_operation?(model, :speech)
  end

  defp transcription?(model) do
    provider?(model, @transcription_providers) and transcription_model?(model) and
      stepfun_operation?(model, :transcription)
  end

  defp stepfun_operation?(model, operation) do
    if provider?(model, [:stepfun, :stepfun_ai]) do
      id = field(model, :provider_model_id) || field(model, :id)

      case operation do
        :speech -> id in ~w(stepaudio-3-tts stepaudio-2.5-tts)
        :transcription -> id in ~w(stepaudio-3-asr-max stepaudio-2.5-asr)
      end
    else
      true
    end
  end

  defp rerank?(model) do
    provider?(model, @rerank_providers) and rerank_model?(model)
  end

  defp ocr?(model) do
    field(model, :provider) == :google_vertex and ocr_model?(model)
  end

  defp video?(model) do
    provider?(model, @video_providers) and video_model?(model)
  end

  defp image_model?(model) do
    capability_truthy?(model, [:images]) or
      id_contains?(model, ["image", "imagen", "dall-e"]) or
      (modality?(model, :output, :image) and not modality?(model, :output, :text))
  end

  defp speech_model?(model) do
    (modality?(model, :input, :text) and modality?(model, :output, :audio) and
       not modality?(model, :output, :text)) or
      id_contains?(model, ["tts", "eleven", "orpheus"])
  end

  defp transcription_model?(model) do
    (modality?(model, :input, :audio) and modality?(model, :output, :text) and
       not modality?(model, :input, :text)) or
      id_contains?(model, ["whisper", "scribe", "asr", "transcribe"])
  end

  defp rerank_model?(model) do
    capability_truthy?(model, [:rerank]) or id_contains?(model, ["rerank"])
  end

  defp ocr_model?(model) do
    capability_truthy?(model, [:ocr]) or
      field(model, :family) == "mistral-ocr" or
      id_contains?(model, ["ocr"])
  end

  defp video_model?(model) do
    capability_truthy?(model, [:video]) or
      id_contains?(model, ["hailuo", "h3", "video"]) or
      (modality?(model, :output, :video) and not modality?(model, :output, :text))
  end

  defp capability_present?(model, path) do
    case capability(model, path) do
      nil -> false
      false -> false
      %{enabled: false} -> false
      %{"enabled" => false} -> false
      _ -> true
    end
  end

  defp capability_truthy?(model, path) do
    case capability(model, path) do
      true -> true
      %{enabled: true} -> true
      %{"enabled" => true} -> true
      _ -> false
    end
  end

  defp capability(model, path) do
    model
    |> field(:capabilities)
    |> get_path(path)
  end

  defp modality?(model, direction, modality) do
    model
    |> field(:modalities)
    |> map_value(direction)
    |> List.wrap()
    |> Enum.any?(&(to_string(&1) == to_string(modality)))
  end

  defp id_contains?(model, needles) do
    id =
      (field(model, :provider_model_id) || field(model, :id) || "")
      |> to_string()
      |> String.downcase()

    Enum.any?(needles, &String.contains?(id, &1))
  end

  defp provider?(model, providers) do
    provider = field(model, :provider)
    provider in providers or to_string(provider) in Enum.map(providers, &Atom.to_string/1)
  end

  defp get_path(nil, _path), do: nil

  defp get_path(value, []) do
    value
  end

  defp get_path(value, [key | rest]) do
    value
    |> map_value(key)
    |> get_path(rest)
  end

  defp field(%LLMDB.Model{} = model, key), do: Map.get(model, key)
  defp field(%{} = model, key), do: map_value(model, key)
  defp field(_model, _key), do: nil

  defp map_value(%{} = map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, to_string(key))
    end
  end

  defp map_value(_value, _key), do: nil
end

defmodule ReqLLM.ProviderIdentityRemainderEqualityTest.OldAvailability do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [present_env: 1]

  @query_opts [:scope, :prefer, :require, :forbid]

  @azure_api_key_env_vars [
    "AZURE_API_KEY",
    "AZURE_OPENAI_API_KEY",
    "AZURE_ANTHROPIC_API_KEY",
    "AZURE_DEEPSEEK_API_KEY",
    "AZURE_MAI_API_KEY"
  ]

  @azure_base_url_env_vars [
    "AZURE_BASE_URL",
    "AZURE_OPENAI_BASE_URL",
    "AZURE_ANTHROPIC_BASE_URL",
    "AZURE_DEEPSEEK_BASE_URL",
    "AZURE_MAI_BASE_URL"
  ]

  @spec available_models(keyword()) :: [String.t()]
  def available_models(opts \\ []) do
    configured_providers = configured_providers(opts) |> MapSet.new()

    opts
    |> Keyword.take(@query_opts)
    |> LLMDB.Query.candidates()
    |> Enum.filter(fn {provider, _model_id} -> MapSet.member?(configured_providers, provider) end)
    |> Enum.map(&LLMDB.format/1)
  end

  defp configured_providers(opts) do
    opts
    |> providers_to_check()
    |> Enum.filter(&configured_provider?(&1, opts))
  end

  defp providers_to_check(opts) do
    case Keyword.get(opts, :scope, :all) do
      :all -> ReqLLM.Providers.list()
      provider when is_atom(provider) -> [provider]
      _ -> []
    end
  end

  defp configured_provider?(:amazon_bedrock, opts), do: amazon_bedrock_configured?(opts)
  defp configured_provider?(:azure, opts), do: azure_configured?(opts)
  defp configured_provider?(:google_vertex, opts), do: google_vertex_configured?(opts)
  defp configured_provider?(provider, opts), do: auth_resolvable?(provider, opts)

  defp auth_resolvable?(provider, opts) do
    provider
    |> put_default_auth_mode(opts)
    |> then(&match?({:ok, _credential}, ReqLLM.Auth.resolve(provider, &1)))
  end

  defp put_default_auth_mode(provider, opts) do
    with {:ok, provider_module} <- ReqLLM.provider(provider),
         true <- function_exported?(provider_module, :provider_schema, 0),
         schema when is_list(schema) <- provider_module.provider_schema().schema,
         auth_mode_schema when is_list(auth_mode_schema) <- Keyword.get(schema, :auth_mode),
         auth_mode when not is_nil(auth_mode) <- Keyword.get(auth_mode_schema, :default),
         false <- provider_option_present?(opts, :auth_mode) do
      put_provider_option(opts, :auth_mode, auth_mode)
    else
      _ -> opts
    end
  end

  defp amazon_bedrock_configured?(opts) do
    api_key =
      option_value(opts, :api_key) ||
        System.get_env("AWS_BEARER_TOKEN_BEDROCK")

    access_key_id =
      option_value(opts, :access_key_id) ||
        System.get_env("AWS_ACCESS_KEY_ID")

    secret_access_key =
      option_value(opts, :secret_access_key) ||
        System.get_env("AWS_SECRET_ACCESS_KEY")

    present?(api_key) or (present?(access_key_id) and present?(secret_access_key))
  end

  defp azure_configured?(opts) do
    api_key =
      option_value(opts, :api_key) ||
        Application.get_env(:req_llm, :azure_api_key) ||
        first_present_env(@azure_api_key_env_vars)

    base_url =
      option_value(opts, :base_url) ||
        Application.get_env(:req_llm, :azure, []) |> Keyword.get(:base_url) ||
        first_present_env(@azure_base_url_env_vars)

    present?(api_key) and present?(base_url)
  end

  defp google_vertex_configured?(opts) do
    config = Application.get_env(:req_llm, :google_vertex, [])

    service_account_json =
      option_value(opts, :service_account_json) ||
        config_value(config, :service_account_json)

    access_token = option_value(opts, :access_token) || config_value(config, :access_token)

    project_id =
      option_value(opts, :project_id) ||
        config_value(config, :project_id) ||
        System.get_env("GOOGLE_CLOUD_PROJECT")

    present?(project_id) and
      (present?(service_account_json) or present?(access_token) or google_adc_available?())
  end

  defp first_present_env(vars) do
    Enum.find_value(vars, &present_env/1)
  end

  defp option_value(opts, key) do
    Keyword.get(opts, key) || provider_option_value(opts, key)
  end

  defp config_value(config, key) when is_list(config), do: Keyword.get(config, key)

  defp config_value(config, key) when is_map(config) do
    Map.get(config, key) || Map.get(config, Atom.to_string(key))
  end

  defp config_value(_config, _key), do: nil

  defp provider_option_value(opts, key) do
    case Keyword.get(opts, :provider_options, []) do
      provider_opts when is_list(provider_opts) ->
        Keyword.get(provider_opts, key)

      provider_opts when is_map(provider_opts) ->
        Map.get(provider_opts, key) || Map.get(provider_opts, Atom.to_string(key))

      _ ->
        nil
    end
  end

  defp provider_option_present?(opts, key) do
    case Keyword.get(opts, :provider_options, []) do
      provider_opts when is_list(provider_opts) ->
        Keyword.has_key?(provider_opts, key)

      provider_opts when is_map(provider_opts) ->
        Map.has_key?(provider_opts, key) || Map.has_key?(provider_opts, Atom.to_string(key))

      _ ->
        false
    end
  end

  defp put_provider_option(opts, key, value) do
    provider_opts =
      case Keyword.get(opts, :provider_options, []) do
        existing when is_list(existing) -> Keyword.put_new(existing, key, value)
        existing when is_map(existing) -> Map.put_new(existing, key, value)
        _ -> [{key, value}]
      end

    Keyword.put(opts, :provider_options, provider_opts)
  end

  defp present?(value) when is_binary(value), do: value != ""
  defp present?(value), do: not is_nil(value)

  defp google_adc_available? do
    # Local ADC credentials, or env hints that a GCP metadata server is
    # reachable. Plain GCE VMs and GKE pods set none of these env vars, so
    # this under-reports availability there even though the metadata-server
    # fallback in Auth would succeed at request time — we accept that rather
    # than probing the metadata server over the network here.
    ReqLLM.Providers.GoogleVertex.Auth.adc_credentials_present?() or
      present_env("GCE_METADATA_HOST") != nil or
      present_env("K_SERVICE") != nil or
      present_env("GAE_ENV") != nil
  end
end

defmodule ReqLLM.ProviderIdentityRemainderEqualityTest.OldDoctor do
  @moduledoc """
  Read-only installation and runtime diagnostics for ReqLLM.

  `run/1` never performs provider requests. By default it also never starts applications
  or changes runtime configuration. Callers may explicitly opt into normal ReqLLM startup
  with `start_application?: true`, which is useful for short-lived command processes. Its
  result is JSON-serializable and contains no credential values, request payloads, or
  provider response data.

  The result uses schema version `1` and has three top-level fields:

    * `"schema_version"` - the integer result schema version
    * `"status"` - `"ok"`, `"warning"`, or `"error"`
    * `"checks"` - ordered diagnostic checks with stable common fields

  Warning-only results are successful. An error result should produce a non-zero exit
  status when used from a command-line tool.
  """

  @schema_version 1
  @status_order %{"ok" => 0, "warning" => 1, "error" => 2}
  @operations [:chat, :object]
  @version_apps [:req_llm, :llm_db, :req, :finch]
  @azure_api_key_env_vars [
    "AZURE_API_KEY",
    "AZURE_OPENAI_API_KEY",
    "AZURE_ANTHROPIC_API_KEY",
    "AZURE_DEEPSEEK_API_KEY",
    "AZURE_MAI_API_KEY"
  ]
  @azure_base_url_env_vars [
    "AZURE_BASE_URL",
    "AZURE_OPENAI_BASE_URL",
    "AZURE_ANTHROPIC_BASE_URL",
    "AZURE_DEEPSEEK_BASE_URL",
    "AZURE_MAI_BASE_URL"
  ]
  @oauth_default_files ["oauth.json", "auth.json"]
  @credential_free_providers [:lmstudio, :ollama]
  @credential_free_provider_names Enum.map(@credential_free_providers, &Atom.to_string/1)

  @type status :: String.t()
  @type check :: %{
          required(String.t()) => String.t() | map() | nil
        }
  @type result :: %{
          required(String.t()) => pos_integer() | status() | [check()]
        }

  @doc """
  Runs safe ReqLLM diagnostics.

  ## Options

    * `:model` - optional model input to resolve and inspect
    * `:provider` - optional provider atom or provider-name string to require
    * `:operation` - `:chat` or `:object`; defaults to `:chat` when a model is supplied
    * `:start_application?` - explicitly allow ReqLLM startup; defaults to `false`

  When ReqLLM is not already running, the default returns warnings for runtime-only
  checks instead of starting applications or changing runtime configuration.
  """
  @spec run(keyword()) :: result()
  def run(opts \\ [])

  def run(opts) when is_list(opts) do
    case validate_options(opts) do
      :ok ->
        run_checks(opts)

      {:error, message} ->
        result([check("input", "configuration", "error", message, input_remediation())])
    end
  end

  def run(_opts) do
    result([
      check(
        "input",
        "configuration",
        "error",
        "Doctor options must be a keyword list.",
        input_remediation()
      )
    ])
  end

  @doc """
  Returns `0` for ok and warning results and `1` for error results.
  """
  @spec exit_status(result()) :: 0 | 1
  def exit_status(%{"status" => "error"}), do: 1
  def exit_status(_result), do: 0

  @doc false
  @spec format_human(result()) :: String.t()
  def format_human(%{"status" => status, "checks" => checks}) do
    lines =
      Enum.map(checks, fn check ->
        line =
          "#{status_icon(check["status"])} #{check["id"]}: #{check["message"]}"

        case check["remediation"] do
          nil -> line
          remediation -> line <> "\n  Remedy: " <> remediation
        end
      end)

    counts = Enum.frequencies_by(checks, & &1["status"])

    summary =
      "#{Map.get(counts, "error", 0)} errors, #{Map.get(counts, "warning", 0)} warnings"

    Enum.join(["ReqLLM doctor: #{String.upcase(status)}" | lines] ++ [summary], "\n")
  end

  defp run_checks(opts) do
    {application_check, application_state} = application_check(opts)
    {model_check, model} = model_check(opts, application_state)
    {provider_check, provider} = provider_check(opts, model, application_state)

    checks =
      [versions_check(), application_check] ++
        optional_check(model_check) ++
        [provider_check] ++
        credential_checks(provider, application_state) ++
        surface_checks(model, opts, application_state) ++
        [finch_configuration_check(), finch_runtime_check(application_state)]

    result(checks)
  end

  defp validate_options(opts) do
    allowed = [:model, :provider, :operation, :start_application?]

    if Keyword.keyword?(opts) do
      unknown = Keyword.keys(opts) -- allowed
      operation = Keyword.get(opts, :operation, :chat)

      cond do
        unknown != [] ->
          {:error, "Unknown doctor options were provided."}

        operation not in @operations ->
          {:error, "Operation must be :chat or :object."}

        not is_boolean(Keyword.get(opts, :start_application?, false)) ->
          {:error, ":start_application? must be a boolean."}

        Keyword.has_key?(opts, :operation) and not Keyword.has_key?(opts, :model) ->
          {:error, "Operation inspection requires a model."}

        true ->
          :ok
      end
    else
      {:error, "Doctor options must be a keyword list."}
    end
  end

  defp versions_check do
    versions =
      Map.new(@version_apps, fn app ->
        {Atom.to_string(app), application_version(app)}
      end)
      |> Map.merge(%{
        "elixir" => System.version(),
        "otp" => System.otp_release()
      })

    check(
      "runtime.versions",
      "runtime",
      "ok",
      "Runtime and dependency versions are available.",
      nil,
      versions
    )
  end

  defp application_check(opts) do
    cond do
      application_running?() ->
        {application_running_check(), :running}

      Keyword.get(opts, :start_application?, false) ->
        start_application_check()

      true ->
        {check(
           "runtime.application",
           "runtime",
           "warning",
           "ReqLLM is not running; runtime-only checks were not performed.",
           "Start :req_llm or pass start_application?: true to explicitly allow startup."
         ), :not_running}
    end
  end

  defp start_application_check do
    case safe_start_application() do
      {:ok, _applications} ->
        {application_running_check(), :running}

      {:error, _reason} ->
        {check(
           "runtime.application",
           "runtime",
           "error",
           "ReqLLM could not start.",
           "Review application configuration and startup logs, then rerun mix req_llm.doctor."
         ), :startup_error}
    end
  end

  defp application_running_check do
    check(
      "runtime.application",
      "runtime",
      "ok",
      "ReqLLM and its supervision tree are running."
    )
  end

  defp application_running? do
    Enum.any?(Application.started_applications(), fn {app, _description, _version} ->
      app == :req_llm
    end)
  end

  defp safe_start_application do
    Application.ensure_all_started(:req_llm)
  rescue
    _error -> {:error, :startup_exception}
  catch
    _kind, _reason -> {:error, :startup_failure}
  end

  defp model_check(opts, :running) do
    case Keyword.fetch(opts, :model) do
      :error ->
        {nil, nil}

      {:ok, model_input} ->
        case ReqLLM.model(model_input) do
          {:ok, %LLMDB.Model{} = model} ->
            {check(
               "model.resolution",
               "model",
               "ok",
               "Model resolved to #{model.provider}:#{model.id}.",
               nil,
               %{"id" => model.id, "provider" => Atom.to_string(model.provider)}
             ), model}

          {:error, _reason} ->
            {check(
               "model.resolution",
               "model",
               "error",
               "The requested model could not be resolved.",
               "Use a catalog provider:model value or a complete inline model specification."
             ), nil}
        end
    end
  end

  defp model_check(opts, _application_state) do
    if Keyword.has_key?(opts, :model) do
      {check(
         "model.resolution",
         "model",
         "warning",
         "Model resolution was not inspected because ReqLLM is not running.",
         "Start :req_llm or explicitly allow diagnostic startup."
       ), nil}
    else
      {nil, nil}
    end
  end

  defp provider_check(_opts, _model, :not_running) do
    {check(
       "providers.registry",
       "provider",
       "warning",
       "Provider registration was not inspected because ReqLLM is not running.",
       "Start :req_llm or explicitly allow diagnostic startup."
     ), nil}
  end

  defp provider_check(_opts, _model, :startup_error) do
    {check(
       "providers.registry",
       "provider",
       "error",
       "Provider registration could not be inspected because ReqLLM failed to start.",
       "Resolve the application startup error first."
     ), nil}
  end

  defp provider_check(opts, model, :running) do
    providers = ReqLLM.Providers.list()
    requested = requested_provider(opts, model, providers)

    cond do
      match?({:error, _name}, requested) ->
        {check(
           "providers.registry",
           "provider",
           "error",
           "The requested provider is not registered.",
           "Choose one of the registered providers reported by mix req_llm.doctor."
         ), nil}

      match?({:mismatch, _, _}, requested) ->
        {check(
           "providers.registry",
           "provider",
           "error",
           "The requested provider does not match the resolved model provider.",
           "Remove --provider or select the provider named by the model specification."
         ), nil}

      providers == [] ->
        {check(
           "providers.registry",
           "provider",
           "error",
           "No provider implementations are registered.",
           "Restart ReqLLM and verify custom provider registration configuration."
         ), nil}

      true ->
        provider = requested_provider_value(requested)

        details = %{
          "count" => length(providers),
          "providers" => Enum.map(providers, &Atom.to_string/1),
          "selected" => optional_atom_string(provider)
        }

        message =
          if provider do
            "Provider #{provider} is registered."
          else
            "#{length(providers)} provider implementations are registered."
          end

        {check("providers.registry", "provider", "ok", message, nil, details), provider}
    end
  end

  defp requested_provider(opts, model, providers) do
    option_provider = provider_option(Keyword.get(opts, :provider), providers)
    model_provider = if model, do: model.provider

    case {option_provider, model_provider} do
      {{:error, name}, _model_provider} -> {:error, name}
      {{:ok, provider}, nil} -> {:ok, provider}
      {{:ok, provider}, provider} -> {:ok, provider}
      {{:ok, provider}, model_provider} -> {:mismatch, provider, model_provider}
      {nil, nil} -> nil
      {nil, model_provider} -> {:ok, model_provider}
    end
  end

  defp provider_option(nil, _providers), do: nil

  defp provider_option(provider, providers) when is_atom(provider),
    do: provider_match(provider, providers)

  defp provider_option(provider, providers) when is_binary(provider) do
    case Enum.find(providers, &(Atom.to_string(&1) == provider)) do
      nil -> {:error, provider}
      matched -> {:ok, matched}
    end
  end

  defp provider_option(_provider, _providers), do: {:error, :invalid}

  defp provider_match(provider, providers) do
    if provider in providers, do: {:ok, provider}, else: {:error, provider}
  end

  defp requested_provider_value({:ok, provider}), do: provider
  defp requested_provider_value(_requested), do: nil

  defp credential_checks(_provider, application_state) when application_state != :running, do: []

  defp credential_checks(nil, :running) do
    configured = configured_credential_providers()

    if configured == [] do
      [
        check(
          "credentials.configuration",
          "credentials",
          "warning",
          "No optional provider credentials were detected; credential-free providers may still be usable.",
          "Configure a provider credential when you are ready to make provider requests.",
          %{
            "configured_providers" => [],
            "credential_free_providers" => @credential_free_provider_names
          }
        )
      ]
    else
      [
        check(
          "credentials.configuration",
          "credentials",
          "ok",
          "Configuration is present for #{length(configured)} providers.",
          nil,
          %{"configured_providers" => Enum.map(configured, &Atom.to_string/1)}
        )
      ]
    end
  end

  defp credential_checks(provider, :running) do
    case credential_requirement(provider) do
      :none ->
        [
          check(
            "credentials.selected_provider",
            "credentials",
            "ok",
            "Provider #{provider} does not require credentials.",
            nil,
            %{"provider" => Atom.to_string(provider), "required" => false}
          )
        ]

      :unknown ->
        [
          check(
            "credentials.selected_provider",
            "credentials",
            "warning",
            "Provider #{provider} does not declare a credential source ReqLLM can inspect.",
            "Verify the custom provider's credential configuration before making a request.",
            %{"provider" => Atom.to_string(provider), "required" => nil}
          )
        ]

      :required ->
        required_credential_check(provider)
    end
  end

  defp required_credential_check(provider) do
    if configured_provider?(provider) do
      [
        check(
          "credentials.selected_provider",
          "credentials",
          "ok",
          "Credential configuration for provider #{provider} is present.",
          nil,
          %{"provider" => Atom.to_string(provider), "required" => true}
        )
      ]
    else
      [
        check(
          "credentials.selected_provider",
          "credentials",
          "error",
          "Required configuration for provider #{provider} was not detected.",
          credential_remediation(provider),
          %{"provider" => Atom.to_string(provider), "required" => true}
        )
      ]
    end
  end

  defp configured_credential_providers do
    ReqLLM.Providers.list()
    |> Enum.reject(&(&1 in @credential_free_providers))
    |> Enum.filter(&configured_provider?/1)
  end

  defp configured_provider?(:amazon_bedrock) do
    present?(System.get_env("AWS_BEARER_TOKEN_BEDROCK")) or
      (present?(System.get_env("AWS_ACCESS_KEY_ID")) and
         present?(System.get_env("AWS_SECRET_ACCESS_KEY")))
  end

  defp configured_provider?(:azure) do
    azure_config = Application.get_env(:req_llm, :azure, [])

    key_present? =
      present?(Application.get_env(:req_llm, :azure_api_key)) or
        any_env_present?(@azure_api_key_env_vars)

    base_url_present? =
      present?(config_value(azure_config, :base_url)) or
        any_env_present?(@azure_base_url_env_vars)

    key_present? and base_url_present?
  end

  defp configured_provider?(:github_copilot) do
    present?(Application.get_env(:req_llm, :github_copilot_api_key)) or
      any_env_present?(["COPILOT_GITHUB_TOKEN", "GH_TOKEN", "GITHUB_TOKEN"])
  end

  defp configured_provider?(:google_vertex) do
    config = Application.get_env(:req_llm, :google_vertex, [])

    project_present? =
      present?(config_value(config, :project_id)) or
        present?(System.get_env("GOOGLE_CLOUD_PROJECT"))

    credential_present? =
      present?(config_value(config, :service_account_json)) or
        present?(config_value(config, :access_token)) or
        ReqLLM.Providers.GoogleVertex.Auth.adc_credentials_present?()

    project_present? and credential_present?
  end

  defp configured_provider?(:ollama), do: true

  defp configured_provider?(:openai_codex), do: oauth_credential_present?(:openai_codex)

  defp configured_provider?(provider) do
    api_key_present?(provider) or
      (default_oauth_mode?(provider) and oauth_credential_present?(provider))
  rescue
    _error -> false
  end

  defp api_key_present?(provider) do
    env_var = ReqLLM.Keys.env_var_name(provider)
    config_key = ReqLLM.Keys.config_key(provider)

    present?(System.get_env(env_var)) or present?(Application.get_env(:req_llm, config_key))
  end

  defp oauth_credential_present?(provider) do
    if oauth_supported?(provider) do
      with path when is_binary(path) <- oauth_file_path(),
           {:ok, body} <- File.read(path),
           {:ok, payload} when is_map(payload) <- Jason.decode(body) do
        oauth_provider_keys(provider)
        |> Enum.any?(fn key -> credential_record_present?(Map.get(payload, key)) end)
      else
        _missing_or_invalid -> false
      end
    else
      false
    end
  end

  defp oauth_supported?(provider) do
    case ReqLLM.provider(provider) do
      {:ok, module} ->
        function_exported?(module, :oauth_provider_id, 0) or auth_mode_declared?(module)

      {:error, _reason} ->
        false
    end
  end

  defp auth_mode_declared?(module) do
    function_exported?(module, :provider_schema, 0) and
      Keyword.has_key?(module.provider_schema().schema, :auth_mode)
  rescue
    _error -> false
  end

  defp default_oauth_mode?(provider) do
    with {:ok, module} <- ReqLLM.provider(provider),
         true <- function_exported?(module, :provider_schema, 0),
         schema when is_list(schema) <- module.provider_schema().schema,
         auth_mode when is_list(auth_mode) <- Keyword.get(schema, :auth_mode) do
      Keyword.get(auth_mode, :default) == :oauth
    else
      _not_default_oauth -> false
    end
  rescue
    _error -> false
  end

  defp oauth_provider_keys(provider) do
    {:ok, module} = ReqLLM.provider(provider)

    [
      if(function_exported?(module, :oauth_provider_id, 0), do: module.oauth_provider_id()),
      Atom.to_string(provider)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp credential_record_present?(credentials) when is_map(credentials) do
    ["access", "access_token", "refresh", "refresh_token"]
    |> Enum.any?(fn key -> present?(Map.get(credentials, key)) end)
  end

  defp credential_record_present?(_credentials), do: false

  defp oauth_file_path do
    configured =
      [
        Application.get_env(:req_llm, :oauth_file),
        Application.get_env(:req_llm, :auth_file),
        System.get_env("REQ_LLM_OAUTH_FILE"),
        System.get_env("REQ_LLM_AUTH_FILE")
      ]
      |> Enum.find(&present?/1)

    if configured do
      Path.expand(configured)
    else
      Enum.find_value(@oauth_default_files, fn path ->
        expanded = Path.expand(path)
        if File.exists?(expanded), do: expanded
      end)
    end
  end

  defp credential_requirement(provider) when provider in @credential_free_providers, do: :none
  defp credential_requirement(:openai_codex), do: :required

  defp credential_requirement(provider) do
    case ReqLLM.provider(provider) do
      {:ok, module} ->
        if function_exported?(module, :default_env_key, 0) or oauth_supported?(provider),
          do: :required,
          else: :unknown

      {:error, _reason} ->
        :unknown
    end
  end

  defp credential_remediation(:openai_codex) do
    "Configure an openai-codex entry in oauth.json, auth.json, or REQ_LLM_OAUTH_FILE."
  end

  defp credential_remediation(provider) do
    env_var = ReqLLM.Keys.env_var_name(provider)
    config_key = ReqLLM.Keys.config_key(provider)

    "Configure #{env_var} or config :req_llm, :#{config_key}; provider-specific auth may require additional settings."
  end

  defp any_env_present?(names), do: Enum.any?(names, &present?(System.get_env(&1)))

  defp config_value(config, key) when is_list(config), do: Keyword.get(config, key)

  defp config_value(config, key) when is_map(config) do
    Map.get(config, key) || Map.get(config, Atom.to_string(key))
  end

  defp config_value(_config, _key), do: nil

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value) when is_map(value), do: map_size(value) > 0
  defp present?(_value), do: false

  defp surface_checks(nil, _opts, _application_state), do: []
  defp surface_checks(_model, _opts, application_state) when application_state != :running, do: []

  defp surface_checks(%LLMDB.Model{provider: provider} = model, opts, :running)
       when provider in [:openai, :anthropic] do
    operation = Keyword.get(opts, :operation, :chat)

    case ReqLLM.plan(model, operation) do
      {:ok, plan} ->
        [
          check(
            "model.surface",
            "model",
            "ok",
            "The selected #{operation} surface is available.",
            nil,
            %{
              "operation" => Atom.to_string(operation),
              "surface" => Atom.to_string(plan.surface),
              "transport" => Atom.to_string(plan.transport)
            }
          )
        ]

      {:error, _reason} ->
        [
          check(
            "model.surface",
            "model",
            "error",
            "The selected #{operation} surface is unavailable for this model.",
            "Inspect ReqLLM.plan/3 with this model and operation for a sanitized route diagnosis."
          )
        ]
    end
  end

  defp surface_checks(%LLMDB.Model{provider: provider}, opts, :running) do
    operation = Keyword.get(opts, :operation, :chat)

    case ReqLLM.provider(provider) do
      {:ok, module} ->
        [
          check(
            "model.surface",
            "model",
            "ok",
            "The registered provider owns the selected #{operation} operation.",
            nil,
            %{
              "operation" => Atom.to_string(operation),
              "surface" => "provider_default",
              "provider" => Atom.to_string(provider),
              "implementation" => inspect(module)
            }
          )
        ]

      {:error, _reason} ->
        []
    end
  end

  defp finch_configuration_check do
    case safe_finch_config() do
      {:ok, config} ->
        case validate_finch_config(config) do
          :ok ->
            check(
              "finch.configuration",
              "finch",
              "ok",
              "Finch pool configuration is valid.",
              nil,
              safe_finch_details(config)
            )

          {:error, message} ->
            check(
              "finch.configuration",
              "finch",
              "error",
              message,
              "Use positive pool size/count values and only :http1 and :http2 protocols."
            )
        end

      {:error, _reason} ->
        check(
          "finch.configuration",
          "finch",
          "error",
          "Finch pool configuration could not be loaded.",
          "Review config :req_llm Finch and stream pool settings."
        )
    end
  end

  defp safe_finch_config do
    {:ok, ReqLLM.Application.get_finch_config()}
  rescue
    _error -> {:error, :invalid_config}
  end

  defp validate_finch_config(config) when is_list(config) do
    with true <- Keyword.keyword?(config),
         name when is_atom(name) <- Keyword.get(config, :name),
         pools when is_map(pools) <- Keyword.get(config, :pools),
         true <- map_size(pools) > 0,
         true <- Enum.all?(pools, fn {_name, pool} -> valid_pool_config?(pool) end) do
      :ok
    else
      _invalid -> {:error, "Finch pool configuration is invalid."}
    end
  end

  defp valid_pool_config?(pool) when is_list(pool) do
    protocols = Keyword.get(pool, :protocols, [:http1])
    size = Keyword.get(pool, :size, 50)
    count = Keyword.get(pool, :count, 1)

    Keyword.keyword?(pool) and is_list(protocols) and protocols != [] and
      Enum.all?(protocols, &(&1 in [:http1, :http2])) and
      is_integer(size) and size > 0 and is_integer(count) and count > 0
  end

  defp valid_pool_config?(_pool), do: false

  defp safe_finch_details(config) do
    pools = Keyword.fetch!(config, :pools)

    %{
      "name" => safe_finch_name(Keyword.fetch!(config, :name)),
      "pools" =>
        pools
        |> Enum.map(fn {name, pool} ->
          %{
            "name" => safe_pool_name(name),
            "protocols" => Enum.map(Keyword.get(pool, :protocols, [:http1]), &Atom.to_string/1),
            "size" => Keyword.get(pool, :size, 50),
            "count" => Keyword.get(pool, :count, 1)
          }
        end)
        |> Enum.sort_by(& &1["name"])
    }
  end

  defp safe_finch_name(name) when is_atom(name), do: Atom.to_string(name)
  defp safe_finch_name(_name), do: "custom"

  defp safe_pool_name(:default), do: "default"
  defp safe_pool_name(name) when is_atom(name), do: Atom.to_string(name)
  defp safe_pool_name(_name), do: "configured_origin"

  defp finch_runtime_check(:not_running) do
    check(
      "finch.runtime",
      "finch",
      "warning",
      "Finch runtime availability was not inspected because ReqLLM is not running.",
      "Start :req_llm or explicitly allow diagnostic startup."
    )
  end

  defp finch_runtime_check(:startup_error) do
    check(
      "finch.runtime",
      "finch",
      "error",
      "Finch runtime availability could not be inspected because ReqLLM failed to start.",
      "Resolve the application startup error first."
    )
  end

  defp finch_runtime_check(:running) do
    name = ReqLLM.Application.finch_name()

    case GenServer.whereis(name) do
      pid when is_pid(pid) ->
        check(
          "finch.runtime",
          "finch",
          "ok",
          "The configured Finch process is reachable locally.",
          nil,
          %{"name" => safe_finch_name(name), "network_probe" => false}
        )

      nil ->
        check(
          "finch.runtime",
          "finch",
          "error",
          "The configured Finch process is not running.",
          "Ensure ReqLLM owns or starts the configured Finch name."
        )
    end
  rescue
    _error ->
      check(
        "finch.runtime",
        "finch",
        "error",
        "The configured Finch process name is invalid.",
        "Configure Finch with a valid registered process name."
      )
  end

  defp result(checks) do
    status =
      checks
      |> Enum.map(& &1["status"])
      |> Enum.max_by(&Map.fetch!(@status_order, &1), fn -> "ok" end)

    %{
      "schema_version" => @schema_version,
      "status" => status,
      "checks" => checks
    }
  end

  defp check(id, layer, status, message, remediation \\ nil, details \\ %{}) do
    %{
      "id" => id,
      "layer" => layer,
      "status" => status,
      "message" => message,
      "remediation" => remediation,
      "details" => details
    }
  end

  defp application_version(app) do
    case Application.spec(app, :vsn) do
      nil -> "unavailable"
      version -> to_string(version)
    end
  end

  defp optional_check(nil), do: []
  defp optional_check(check), do: [check]

  defp optional_atom_string(nil), do: nil
  defp optional_atom_string(value), do: Atom.to_string(value)

  defp status_icon("ok"), do: "OK"
  defp status_icon("warning"), do: "WARN"
  defp status_icon("error"), do: "ERROR"

  defp input_remediation do
    "Use :model, :provider, :operation, and :start_application? options supported by ReqLLM.Doctor.run/1."
  end
end

defmodule ReqLLM.ProviderIdentityRemainderEqualityTest.OldRequestPlan do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter

  def openai_surface(%LLMDB.Model{provider: :openai} = model) do
    resolve_openai_surface(model)
  end

  def openai_surface(%LLMDB.Model{provider: provider}) do
    invalid_parameter("OpenAI surface resolution does not support provider #{inspect(provider)}")
  end

  def resolve_operation_surface(model, operation, provider_module)
      when operation in [:chat, :object] and
             provider_module in [ReqLLM.Providers.OpenAI, ReqLLM.Providers.Anthropic] do
    resolve_surface(model, provider_module)
  end

  def resolve_operation_surface(_model, _operation, provider_module),
    do: {:ok, :provider, provider_module, []}

  defp resolve_surface(%LLMDB.Model{provider: :openai} = model, provider_module) do
    if provider_module == ReqLLM.Providers.OpenAI do
      openai_surface(model)
    else
      invalid_parameter(
        "provider :openai resolves to unsupported request-plan module #{inspect(provider_module)}"
      )
    end
  end

  defp resolve_surface(%LLMDB.Model{provider: :anthropic} = model, provider_module) do
    if provider_module == ReqLLM.Providers.Anthropic do
      case wire_protocol(model) do
        nil ->
          {:ok, :anthropic_messages, ReqLLM.Providers.Anthropic, []}

        "anthropic_messages" ->
          {:ok, :anthropic_messages, ReqLLM.Providers.Anthropic, []}

        protocol ->
          invalid_surface(model, protocol)
      end
    else
      invalid_parameter(
        "provider :anthropic resolves to unsupported request-plan module #{inspect(provider_module)}"
      )
    end
  end

  defp resolve_surface(%LLMDB.Model{provider: provider}, _provider_module) do
    invalid_parameter(
      "request planning does not define an execution surface for provider #{inspect(provider)}"
    )
  end

  defp resolve_openai_surface(model) do
    case wire_protocol(model) do
      "openai_responses" ->
        {:ok, :openai_responses, ReqLLM.Providers.OpenAI.ResponsesAPI, []}

      "openai_chat" ->
        {:ok, :openai_chat_completions, ReqLLM.Providers.OpenAI.ChatAPI, []}

      nil ->
        infer_openai_surface(model)

      protocol ->
        invalid_surface(model, protocol)
    end
  end

  defp infer_openai_surface(model) do
    model_id = model.provider_model_id || model.id

    if ReqLLM.Providers.OpenAI.AdapterHelpers.responses_model?(model_id) do
      {:ok, :openai_responses, ReqLLM.Providers.OpenAI.ResponsesAPI,
       ["Inferred OpenAI Responses because model wire metadata is absent"]}
    else
      {:ok, :openai_chat_completions, ReqLLM.Providers.OpenAI.ChatAPI,
       ["Defaulted to OpenAI Chat Completions because model wire metadata is absent"]}
    end
  end

  defp invalid_surface(model, protocol) do
    invalid_parameter(
      "wire protocol #{inspect(protocol)} is invalid for provider #{inspect(model.provider)}"
    )
  end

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

defmodule ReqLLM.ProviderIdentityRemainderEqualityTest.OldVideo do
  @moduledoc false

  def upload_references?(model) do
    ReqLLM.Providers.Minimax.video_api_mod(model) == ReqLLM.Providers.Minimax.VideoAPI
  end
end

defmodule ReqLLM.ProviderIdentityRemainderEqualityTest.NewVideo do
  @moduledoc false

  alias ReqLLM.Provider.Declarations

  def upload_references?(model) do
    case Declarations.first_party(model.provider, :resolved_video_upload_references?, 1) do
      {:ok, provider_module} -> provider_module.resolved_video_upload_references?(model)
      :error -> false
    end
  end
end

defmodule ReqLLM.ProviderIdentityRemainderEqualityTest do
  @moduledoc """
  Proves that the shared modules that branched on a provider atom or module
  give the same answers after the first-party provider modules state those
  facts in internal `resolved_*` declarations.

  Each `Old*` module above is a verbatim copy of the code as it was before the
  move: `OldModelResolver`, `OldModelOperation`, `OldAvailability`, and
  `OldDoctor` copy the whole module, `OldRequestPlan` copies the surface
  functions, and `OldVideo` copies the upload-reference expression. Each group
  compares the old code with the new public entry point for every catalog
  model or every registered provider id, an unknown provider id, a third-party
  provider module, and a custom module registered under a first-party id.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.Provider.Declarations

  alias ReqLLM.ProviderIdentityRemainderEqualityTest.{
    NewVideo,
    OldAvailability,
    OldDoctor,
    OldModelOperation,
    OldModelResolver,
    OldRequestPlan,
    OldVideo
  }

  @third_party_id :provider_identity_remainder_third_party
  @unknown_id :provider_identity_remainder_unknown

  defmodule ThirdPartyProvider do
    use ReqLLM.Provider,
      id: :provider_identity_remainder_third_party,
      default_base_url: "https://third-party.provider-identity-remainder.example/v1"
  end

  defmodule OverridingProvider do
    use ReqLLM.Provider,
      id: :openai,
      default_base_url: "https://overriding.provider-identity-remainder.example/v1"
  end

  @system_env_keys [
    "AWS_BEARER_TOKEN_BEDROCK",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AZURE_API_KEY",
    "AZURE_OPENAI_API_KEY",
    "AZURE_ANTHROPIC_API_KEY",
    "AZURE_DEEPSEEK_API_KEY",
    "AZURE_MAI_API_KEY",
    "AZURE_BASE_URL",
    "AZURE_OPENAI_BASE_URL",
    "AZURE_ANTHROPIC_BASE_URL",
    "AZURE_DEEPSEEK_BASE_URL",
    "AZURE_MAI_BASE_URL",
    "GOOGLE_CLOUD_PROJECT",
    "COPILOT_GITHUB_TOKEN",
    "GH_TOKEN",
    "GITHUB_TOKEN"
  ]

  @app_env_keys [:azure_api_key, :azure, :google_vertex, :github_copilot_api_key]

  setup_all do
    catalog = LLMDB.models()
    normalized = for model <- catalog, {:ok, model} <- [ReqLLM.model(model)], do: model
    %{catalog: catalog, models: normalized ++ inline_models()}
  end

  setup do
    saved_registry = :persistent_term.get(:req_llm_providers)
    saved_system = Map.new(@system_env_keys, &{&1, System.get_env(&1)})
    saved_app = Map.new(@app_env_keys, &{&1, Application.fetch_env(:req_llm, &1)})

    on_exit(fn ->
      :persistent_term.put(:req_llm_providers, saved_registry)
      restore_env(saved_system, saved_app)
    end)

    :ok
  end

  describe "catalog coverage" do
    test "covers the catalog and every declaring provider", %{models: models} do
      providers = models |> Enum.map(& &1.provider) |> Enum.uniq()

      assert length(models) > 1_000
      assert length(providers) > 20

      for provider <-
            [:openai, :anthropic, :google, :openai_codex, :mistral, :minimax, :typesafe] ++
              [:stepfun, :stepfun_ai, :google_vertex, @third_party_id, @unknown_id] do
        assert provider in providers
      end
    end
  end

  describe "request plan surfaces" do
    test "openai_surface/1 equals the old provider branch", %{models: models} do
      mismatches =
        for model <- models,
            clean(ReqLLM.RequestPlan.openai_surface(model)) !=
              clean(OldRequestPlan.openai_surface(model)),
            do: {model.provider, model.id}

      assert mismatches == []
    end

    test "the planned surface equals the old provider and module branches", %{models: models} do
      comparisons =
        for model <- models,
            provider_module <- surface_modules(model),
            operation <- [:chat, :object, :embedding] do
          {model, provider_module, operation, new_surface(model, operation, provider_module),
           clean(OldRequestPlan.resolve_operation_surface(model, operation, provider_module))}
        end

      mismatches =
        for {model, provider_module, operation, new, old} <- comparisons,
            new != old,
            do: {model.provider, model.id, provider_module, operation, new, old}

      assert mismatches == []

      reached =
        comparisons
        |> Enum.map(fn {_model, _module, _operation, new, _old} -> elem(new, 0) end)
        |> Enum.frequencies()

      assert reached[:ok] > 1_000
      assert reached[:error] > 100
    end

    test "a custom module registered under a first-party id keeps the old answer" do
      assert {:ok, :openai} = ReqLLM.Providers.register(OverridingProvider)
      model = LLMDB.Model.new!(%{provider: :openai, id: "gpt-5"})

      for provider_module <- [OverridingProvider, ReqLLM.Providers.OpenAI] do
        assert new_surface(model, :chat, provider_module) ==
                 clean(OldRequestPlan.resolve_operation_surface(model, :chat, provider_module))
      end

      assert {:ok, :provider, OverridingProvider, []} =
               new_surface(model, :chat, OverridingProvider)
    end
  end

  describe "model resolution" do
    test "resolving every catalog model equals the old metadata normalization",
         %{catalog: catalog} do
      lookup = &ReqLLM.provider/1

      mismatches =
        for model <- catalog,
            input <- [model, LLMDB.Model.spec(model)],
            {new, old} <- [
              {clean(safe(fn -> ReqLLM.ModelResolver.resolve(input, lookup) end)),
               clean(safe(fn -> OldModelResolver.resolve(input, lookup) end))}
            ],
            new != old,
            do: {model.provider, model.id, input}

      assert mismatches == []
    end

    test "uncataloged and inline models equal the old provider fallbacks" do
      lookups = [&ReqLLM.provider/1, &third_party_lookup/1]

      mismatches =
        for input <- resolver_inputs(),
            lookup <- lookups,
            {new, old} <- [
              {clean(safe(fn -> ReqLLM.ModelResolver.resolve(input, lookup) end)),
               clean(safe(fn -> OldModelResolver.resolve(input, lookup) end))}
            ],
            new != old,
            do: {input, new, old}

      assert mismatches == []
    end

    test "the old provider branches are reached" do
      lookup = &ReqLLM.provider/1

      for {input, check} <- [
            {{:openai_codex, "gpt-4o", []}, &match?({:ok, %{provider: :openai_codex}, []}, &1)},
            {{:mistral, "mistral-embed-remainder", []},
             &match?({:ok, %{capabilities: %{embeddings: true}}, []}, &1)},
            {{:minimax, "MiniMax-remainder", []},
             &match?({:ok, %{limits: %{context: 204_800}}, []}, &1)},
            {%{provider: "typesafe", id: "remainder"},
             &match?({:ok, %{capabilities: %{chat: false}}, []}, &1)},
            {{:openai, "gpt-5-remainder", []}, &(wire(&1) == "openai_responses")},
            {{:openai_codex, "codex-remainder", []}, &(wire(&1) == "openai_codex_responses")}
          ] do
        assert check.(ReqLLM.ModelResolver.resolve(input, lookup)), inspect(input)
      end

      {:ok, model, []} =
        ReqLLM.ModelResolver.resolve(%{provider: :google, id: "gemini-2.5-pro"}, lookup)

      assert Enum.any?(model.pricing.components, &(&1[:id] == "token.input.long_context"))
    end
  end

  describe "model operations" do
    test "supported?/2 and type/1 equal the old provider lists", %{models: models} do
      inputs = models ++ operation_maps()

      mismatches =
        for model <- inputs,
            operation <- ReqLLM.ModelOperation.operations() ++ [:unknown],
            {new, old} <- [
              {safe(fn -> ReqLLM.ModelOperation.supported?(model, operation) end),
               safe(fn -> OldModelOperation.supported?(model, operation) end)}
            ],
            new != old,
            do: {model, operation, new, old}

      assert mismatches == []

      type_mismatches =
        for model <- inputs,
            ReqLLM.ModelOperation.type(model) != OldModelOperation.type(model),
            do: model

      assert type_mismatches == []

      reached =
        for model <- inputs,
            operation <- [:image, :speech, :transcription, :rerank, :ocr, :video],
            ReqLLM.ModelOperation.supported?(model, operation),
            uniq: true,
            do: operation

      assert Enum.sort(reached) ==
               Enum.sort([:image, :speech, :transcription, :rerank, :ocr, :video])
    end
  end

  describe "video upload references" do
    test "equal the old expression for every model the video path accepts", %{models: models} do
      accepted =
        for model <- models,
            match?({:ok, _}, safe(fn -> ReqLLM.Video.validate_model(model) end)),
            do: model

      assert accepted != []
      assert Enum.all?(accepted, &(&1.provider == :minimax))

      mismatches =
        for model <- accepted,
            NewVideo.upload_references?(model) != OldVideo.upload_references?(model),
            do: model.id

      assert mismatches == []

      assert Enum.uniq(Enum.map(accepted, &NewVideo.upload_references?/1)) |> Enum.sort() ==
               [false, true]
    end
  end

  describe "availability" do
    test "available_models/1 equals the old provider branches" do
      scopes = ReqLLM.Providers.list() ++ [@unknown_id, :all]

      mismatches =
        for scenario <- env_scenarios(),
            opts <- availability_opts(),
            scope <- scopes,
            mismatch <- [compare_availability(scenario, Keyword.put(opts, :scope, scope))],
            mismatch != nil,
            do: mismatch

      assert mismatches == []
    end
  end

  describe "doctor" do
    test "run/1 equals the old provider branches" do
      inputs =
        [[]] ++
          Enum.map(ReqLLM.Providers.list() ++ [@unknown_id], &[provider: &1]) ++
          Enum.map(
            [
              "openai:gpt-4o",
              "openai:gpt-5",
              "anthropic:claude-sonnet-4-5",
              "google:gemini-2.5-pro",
              "openai_codex:gpt-5"
            ],
            &[model: &1]
          )

      mismatches =
        for scenario <- env_scenarios(),
            opts <- inputs,
            mismatch <- [compare_doctor(scenario, opts)],
            mismatch != nil,
            do: mismatch

      assert mismatches == []
    end

    test "a custom module registered under a first-party id keeps the old answer" do
      assert {:ok, :openai} = ReqLLM.Providers.register(OverridingProvider)
      assert {:ok, @third_party_id} = ReqLLM.Providers.register(ThirdPartyProvider)

      for opts <- [
            [model: "openai:gpt-4o"],
            [provider: :openai],
            [provider: @third_party_id],
            []
          ] do
        assert ReqLLM.Doctor.run(opts) == OldDoctor.run(opts)
      end

      assert ReqLLM.Availability.available_models(scope: @third_party_id) ==
               OldAvailability.available_models(scope: @third_party_id)
    end
  end

  describe "declarations" do
    @declarations %{
      {:resolved_openai_surface?, 0} => [:openai],
      {:resolved_request_surface, 2} => [:anthropic, :openai],
      {:resolved_model_normalization, 1} => [:google, :openai, :openai_codex],
      {:resolved_uncataloged_model, 1} => [
        :github_copilot,
        :minimax,
        :mistral,
        :openai_codex,
        :typesafe
      ],
      {:resolved_generation_disabled?, 0} => [:typesafe],
      {:resolved_model_operations, 0} => [
        :azure,
        :cohere,
        :elevenlabs,
        :google,
        :groq,
        :minimax,
        :openai,
        :openrouter,
        :stepfun,
        :stepfun_ai,
        :xai
      ],
      {:resolved_operation_model_ids, 1} => [:stepfun, :stepfun_ai],
      {:resolved_video_upload_references?, 1} => [:minimax],
      {:resolved_availability_requirement, 1} => [:amazon_bedrock, :azure, :google_vertex],
      {:resolved_doctor_requirement, 0} => [
        :amazon_bedrock,
        :azure,
        :github_copilot,
        :google_vertex,
        :ollama,
        :openai_codex
      ],
      {:resolved_credential_requirement, 0} => [:lmstudio, :ollama, :openai_codex],
      {:resolved_credential_remediation, 0} => [:openai_codex]
    }

    test "exactly the first-party modules with a non-default answer declare each fact" do
      {:ok, modules} = :application.get_key(:req_llm, :modules)

      for {{name, arity}, providers} <- @declarations do
        declaring =
          for module <- modules,
              Code.ensure_loaded?(module),
              function_exported?(module, name, arity),
              do: module.provider_id()

        assert Enum.sort(declaring) == providers
        assert Enum.sort(Declarations.first_party_ids(name, arity)) == providers

        for provider <- providers do
          assert {:ok, module} = Declarations.first_party(provider, name, arity)
          assert {:ok, ^module} = ReqLLM.provider(provider)
          assert {:ok, ^module} = Declarations.first_party_named(to_string(provider), name, arity)
          assert Declarations.first_party_module?(module, name, arity)
        end
      end
    end

    test "a third-party provider module gains no declaration" do
      exported = ThirdPartyProvider.__info__(:functions)

      assert Enum.filter(exported, fn {name, _arity} ->
               String.starts_with?(Atom.to_string(name), "resolved_")
             end) == []

      for {{name, arity}, _providers} <- @declarations do
        assert Declarations.first_party(@third_party_id, name, arity) == :error
        assert Declarations.first_party_named(to_string(@third_party_id), name, arity) == :error
        refute Declarations.first_party_module?(ThirdPartyProvider, name, arity)
      end
    end
  end

  defp new_surface(model, operation, provider_module) do
    input = %ReqLLM.RequestPlan.Input{
      operation: operation,
      model: model,
      input: nil,
      options: []
    }

    case ReqLLM.RequestPlan.from_input(input, provider_module, :req, operation_policy: false) do
      {:ok, plan} -> {:ok, plan.surface, plan.api_module, plan.warnings}
      {:error, _reason} = error -> clean(error)
    end
  end

  defp surface_modules(model) do
    registered =
      case ReqLLM.provider(model.provider) do
        {:ok, module} -> [module]
        {:error, _reason} -> []
      end

    Enum.uniq(
      registered ++
        [
          ReqLLM.Providers.OpenAI,
          ReqLLM.Providers.Anthropic,
          ReqLLM.Providers.Google,
          OverridingProvider,
          ThirdPartyProvider
        ]
    )
  end

  defp inline_models do
    for provider <-
          [:openai, :anthropic, :google, :openai_codex, :mistral, :minimax, :typesafe] ++
            [:stepfun, :stepfun_ai, :google_vertex, @third_party_id, @unknown_id],
        id <- ["gpt-5", "gpt-4o", "claude-sonnet-4", "MiniMax-H3", "MiniMax-Hailuo-2.3"],
        extra <- [
          nil,
          %{wire: %{protocol: "openai_responses"}},
          %{wire: %{protocol: "openai_chat"}},
          %{"wire" => %{"protocol" => "anthropic_messages"}},
          %{wire: %{protocol: "google_gemini"}},
          %{wire: "not a map"}
        ] do
      LLMDB.Model.new!(%{provider: provider, id: id, extra: extra})
    end
  end

  defp resolver_inputs do
    providers = ReqLLM.Providers.list() ++ [@third_party_id, @unknown_id]

    ids = [
      "remainder-uncataloged",
      "mistral-embed-remainder",
      "gpt-4o",
      "gpt-5-remainder",
      "gemini-2.5-pro",
      "MiniMax-M2"
    ]

    tuples = for provider <- providers, id <- ids, do: {provider, id, []}

    keywords =
      for provider <- [:openai_codex, :mistral, :typesafe], do: {provider, id: "kw-model"}

    strings = for provider <- providers, id <- ids, do: "#{provider}:#{id}"
    at_strings = for provider <- [:openai_codex, :minimax], do: "remainder@#{provider}"

    inline =
      for provider <-
            providers ++ ["typesafe", "openai", "TypeSafe", "missing_provider_string", nil, 5],
          attrs <- [
            %{id: "inline-remainder"},
            %{"id" => "inline-remainder", "capabilities" => %{streaming: %{reasoning: true}}},
            %{model: "gpt-5", extra: %{"wire" => %{"other" => true}}},
            %{id: "gemini-2.5-pro"}
          ],
          do: Map.put(attrs, :provider, provider)

    tuples ++ keywords ++ strings ++ at_strings ++ inline ++ [%{provider: :typesafe}, 42]
  end

  defp operation_maps do
    providers = ReqLLM.Providers.list() ++ [@third_party_id, @unknown_id]

    names =
      Enum.flat_map(providers, &[&1, Atom.to_string(&1)]) ++
        [~c"openai", ~c"stepfun", nil, "", "OpenAI"]

    for provider <- names,
        id <- [
          "stepaudio-3-tts",
          "stepaudio-2.5-asr",
          "stepaudio-9-tts",
          "whisper-1",
          "gpt-image-1",
          "rerank-v3.5",
          "mistral-ocr-2505",
          "MiniMax-H3",
          "eleven_v3"
        ],
        key <- [:id, "provider_model_id"] do
      %{"provider" => provider, key => id}
    end
  end

  defp third_party_lookup(@third_party_id), do: {:ok, ThirdPartyProvider}
  defp third_party_lookup(provider), do: ReqLLM.provider(provider)

  defp wire({:ok, model, _warnings}), do: get_in(model.extra, [:wire, :protocol])
  defp wire(_result), do: nil

  defp env_scenarios do
    [
      {%{}, []},
      {%{"AWS_BEARER_TOKEN_BEDROCK" => "token"}, []},
      {%{"AWS_ACCESS_KEY_ID" => "id", "AWS_SECRET_ACCESS_KEY" => "secret"}, []},
      {%{"AWS_ACCESS_KEY_ID" => "id"}, []},
      {%{"AZURE_OPENAI_API_KEY" => "key", "AZURE_MAI_BASE_URL" => "https://azure.example"}, []},
      {%{"AZURE_API_KEY" => "", "AZURE_BASE_URL" => "  "}, []},
      {%{}, [azure_api_key: "key", azure: [base_url: "https://azure.example"]]},
      {%{"AZURE_API_KEY" => "key"}, [azure: %{"base_url" => "https://azure.example"}]},
      {%{"GOOGLE_CLOUD_PROJECT" => "project"}, [google_vertex: [access_token: "token"]]},
      {%{}, [google_vertex: %{"project_id" => "project", "service_account_json" => "{}"}]},
      {%{"GOOGLE_CLOUD_PROJECT" => "project"}, []},
      {%{"GH_TOKEN" => "  "}, [github_copilot_api_key: %{}]},
      {%{"GITHUB_TOKEN" => "token"}, []}
    ]
  end

  defp availability_opts do
    [
      [],
      [api_key: "key"],
      [provider_options: [base_url: "https://azure.example", api_key: "key"]],
      [provider_options: %{"project_id" => "project", "access_token" => "token"}],
      [access_key_id: "id", secret_access_key: "secret"],
      [service_account_json: "{}", project_id: ""]
    ]
  end

  defp compare_availability(scenario, opts) do
    apply_scenario(scenario)
    new = safe(fn -> ReqLLM.Availability.available_models(opts) end)
    old = safe(fn -> OldAvailability.available_models(opts) end)
    if new != old, do: {scenario, opts, new, old}
  end

  defp compare_doctor(scenario, opts) do
    apply_scenario(scenario)
    new = safe(fn -> ReqLLM.Doctor.run(opts) end)
    old = safe(fn -> OldDoctor.run(opts) end)
    if new != old, do: {scenario, opts, new, old}
  end

  defp apply_scenario({system_env, app_env}) do
    Enum.each(@system_env_keys, &System.delete_env/1)
    Enum.each(@app_env_keys, &Application.delete_env(:req_llm, &1))
    Enum.each(system_env, fn {key, value} -> System.put_env(key, value) end)
    Enum.each(app_env, fn {key, value} -> Application.put_env(:req_llm, key, value) end)
  end

  defp restore_env(saved_system, saved_app) do
    Enum.each(saved_system, fn
      {key, nil} -> System.delete_env(key)
      {key, value} -> System.put_env(key, value)
    end)

    Enum.each(saved_app, fn
      {key, {:ok, value}} -> Application.put_env(:req_llm, key, value)
      {key, :error} -> Application.delete_env(:req_llm, key)
    end)
  end

  defp safe(fun) do
    fun.()
  rescue
    error -> {:raised, error.__struct__, Exception.message(error)}
  end

  defp clean(%{__exception__: true} = error) do
    {error.__struct__, Exception.message(error),
     error |> Map.from_struct() |> Map.drop([:stacktrace])}
  end

  defp clean(value) when is_tuple(value) do
    value |> Tuple.to_list() |> Enum.map(&clean/1) |> List.to_tuple()
  end

  defp clean(value) when is_list(value), do: Enum.map(value, &clean/1)
  defp clean(value), do: value
end

defmodule ReqLLM.Provider.Options.Namespace do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Error.Validation.Error
  alias ReqLLM.Provider.Options.Defaults

  @type warning :: String.t()
  @type resolution :: {module(), atom(), atom(), String.t(), term(), list()}

  def bind(source, provider, operation, opts) do
    key = resolution(provider, operation, source.model, opts)
    %{source | resolved_provider_options: key, options: opts}
  end

  def resolved?(%{resolved_provider_options: key}, provider, operation, model, opts)
      when not is_nil(key),
      do: key === resolution(provider, operation, model, opts)

  def resolved?(_, _, _, _, _), do: false

  defp resolution(provider, operation, model, opts) do
    {provider, operation, model.provider, model.id, model.extra,
     Keyword.get_values(opts, :provider_options)}
  end

  @spec normalize(module(), atom(), LLMDB.Model.t(), keyword()) ::
          {:ok, keyword(), [warning()]} | {:error, Exception.t()}
  def normalize(provider_mod, operation, model, opts),
    do: normalize(provider_mod, operation, model, opts, :preserve)

  def normalize(provider_mod, operation, %LLMDB.Model{} = model, opts, format)
      when is_atom(provider_mod) and is_atom(operation) and is_list(opts) do
    with :ok <- validate_keyword_options(opts),
         layers = if(format != :explicit, do: Defaults.layers(model)),
         scope = scope(provider_mod, operation, model.provider, opts, layers),
         {:ok, explicit, warnings} <- normalize_layer(scope, opts),
         {:ok, merged, more} <- Defaults.merge(layers, scope, explicit),
         {:ok, normalized} <- flat_options(scope, merged, format) do
      {:ok, normalized, warnings ++ more}
    end
  end

  def normalize(_, _, _, _, _), do: invalid_parameter("options must be a keyword list")

  @doc false
  def normalize_explicit(provider_mod, operation, model, opts),
    do: normalize(provider_mod, operation, model, opts, :explicit)

  def scope(provider_mod, operation, provider, opts, layers) do
    if not is_nil(layers) or Keyword.has_key?(opts, :provider_options) do
      %{
        provider: provider,
        schema: provider_schema_keys(provider_mod),
        canonical: canonical_option_keys(operation),
        providers: known_provider_ids(provider)
      }
    end
  end

  @spec normalize!(module(), atom(), LLMDB.Model.t(), keyword()) :: {keyword(), [warning()]}
  def normalize!(provider_mod, operation, %LLMDB.Model{} = model, opts) do
    case normalize(provider_mod, operation, model, opts) do
      {:ok, normalized, warnings} -> {normalized, warnings}
      {:error, error} -> raise error
    end
  end

  def normalize_layer(scope, opts) do
    case Keyword.get_values(opts, :provider_options) do
      [] -> {:ok, opts, []}
      [values] -> normalize_provider_options(scope, opts, values)
      _ -> invalid_parameter("request options contain provider_options more than once")
    end
  end

  defp normalize_provider_options(scope, opts, values) do
    with {:ok, entries} <- container_entries(values),
         {:ok, flat, namespaces} <- classify_entries(entries, scope),
         {:ok, namespace} <- one_namespace(namespaces, scope.provider),
         {:ok, normalized, warnings} <- normalize_selected_namespace(namespace, flat, scope, opts) do
      apply_warning_policy(normalized, warnings, opts)
    else
      :legacy -> {:ok, opts, []}
      {:error, _} = error -> error
    end
  end

  defp container_entries(options) when is_map(options), do: {:ok, Map.to_list(options)}

  defp container_entries(options) when is_list(options) do
    if Keyword.keyword?(options), do: {:ok, options}, else: :legacy
  end

  defp container_entries(_options), do: :legacy

  defp classify_entries(entries, scope) do
    entries
    |> Enum.reduce_while({[], []}, fn {key, value} = entry, {flat, namespaces} ->
      case Map.get(scope.providers, key) do
        provider when is_nil(provider) or is_map_key(scope.schema, key) ->
          {:cont, {[entry | flat], namespaces}}

        provider when provider == scope.provider ->
          {:cont, {flat, [value | namespaces]}}

        foreign ->
          {:halt, foreign_namespace(foreign, scope.provider)}
      end
    end)
    |> case do
      {:error, _} = error -> error
      {flat, namespaces} -> {:ok, Enum.reverse(flat), namespaces}
    end
  end

  defp one_namespace([], _provider), do: {:ok, nil}
  defp one_namespace([value], _selected_provider), do: {:ok, value}

  defp one_namespace(_namespaces, provider) do
    invalid_parameter(
      "provider_options contains the #{inspect(provider)} namespace more than once"
    )
  end

  defp normalize_selected_namespace(nil, _, _, opts), do: {:ok, opts, []}

  defp normalize_selected_namespace(namespace, flat, scope, opts) do
    provider = scope.provider

    with {:ok, entries} <- namespace_entries(namespace, provider),
         {:ok, selected} <- normalize_option_entries(entries, scope),
         {:ok, flat} <- normalize_option_entries(flat, scope),
         :ok <- reject_duplicate_keys(selected, provider),
         :ok <- reject_duplicate_keys(flat, provider) do
      collisions = colliding_keys(flat, selected)
      combined = Keyword.merge(flat, selected)
      canonical = colliding_keys(combined, opts) |> Enum.filter(&(&1 in scope.canonical))

      warnings =
        mixed_shape_warnings(provider, flat, collisions) ++
          canonical_collision_warnings(provider, canonical)

      {:ok, Keyword.put(opts, :provider_options, Keyword.drop(combined, canonical)), warnings}
    end
  end

  defp namespace_entries(namespace, provider) do
    case container_entries(namespace) do
      :legacy -> invalid_namespace_structure(provider)
      entries -> entries
    end
  end

  defp normalize_option_entries(entries, scope) do
    entries
    |> Enum.reduce_while([], fn {key, value}, normalized ->
      case normalize_option_key(key, scope) do
        {:ok, normalized_key} -> {:cont, [{normalized_key, value} | normalized]}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:error, error} -> {:error, error}
      normalized -> {:ok, Enum.reverse(normalized)}
    end
  end

  defp normalize_option_key(key, %{schema: schema}) when is_map_key(schema, key),
    do: Map.fetch(schema, key)

  defp normalize_option_key(key, %{schema: schema}) when is_atom(key) and map_size(schema) == 0,
    do: {:ok, key}

  defp normalize_option_key(key, scope) do
    case Enum.find(scope.canonical, &(&1 == key or Atom.to_string(&1) == key)) do
      nil -> unknown_provider_option(key, scope.provider)
      canonical -> canonical_option_error(canonical)
    end
  end

  defp flat_options(scope, opts, :keyword), do: normalize_flat(scope, opts)
  defp flat_options(_, opts, _), do: {:ok, opts}

  def normalize_flat(source, opts) do
    case Keyword.get(opts, :provider_options) do
      values when is_map(values) ->
        schema = if is_atom(source), do: provider_schema_keys(source), else: source.schema
        entries = Enum.map(values, fn {key, value} -> {flat_key!(key, schema), value} end)

        if length(entries) == MapSet.size(MapSet.new(Keyword.keys(entries))) do
          {:ok, Keyword.put(opts, :provider_options, entries)}
        else
          invalid_parameter("provider_options map contains duplicate atom/string option names")
        end

      _ ->
        {:ok, opts}
    end
  rescue
    error -> {:error, error}
  end

  defp flat_key!(key, schema) when is_map_key(schema, key), do: Map.fetch!(schema, key)
  defp flat_key!(key, _) when is_atom(key), do: key

  defp flat_key!(key, _) when is_binary(key),
    do: raise(Parameter.exception(parameter: "unknown string provider option name"))

  defp flat_key!(_, _),
    do:
      raise(
        Parameter.exception(parameter: "invalid provider option key; expected an atom or string")
      )

  defp canonical_option_error(key) do
    invalid_parameter(
      "provider option #{inspect(key)} is canonical; pass it as a top-level request option"
    )
  end

  defp unknown_provider_option(_key, provider) do
    invalid_parameter("unknown provider option in the #{inspect(provider)} namespace")
  end

  defp reject_duplicate_keys(entries, provider) do
    duplicates =
      entries
      |> Keyword.keys()
      |> Enum.frequencies()
      |> Enum.flat_map(fn {key, count} -> if count > 1, do: [key], else: [] end)
      |> Enum.sort()

    if duplicates == [] do
      :ok
    else
      invalid_parameter(
        "provider_options contains duplicate #{inspect(provider)} keys: #{format_keys(duplicates)}"
      )
    end
  end

  defp colliding_keys(left, right) do
    left |> Keyword.keys() |> Enum.filter(&Keyword.has_key?(right, &1)) |> Enum.sort()
  end

  defp mixed_shape_warnings(_provider, [], _collisions), do: []

  defp mixed_shape_warnings(provider, _flat, []) do
    [
      "Mixed legacy flat provider_options with the #{inspect(provider)} namespace; both forms were merged. " <>
        "Prefer provider_options: [#{provider}: [...]] without flat provider keys."
    ]
  end

  defp mixed_shape_warnings(provider, _flat, collisions) do
    [
      "Mixed legacy flat provider_options with the #{inspect(provider)} namespace; namespaced values took precedence for #{format_keys(collisions)}. " <>
        "Prefer provider_options: [#{provider}: [...]] without flat provider keys."
    ]
  end

  defp canonical_collision_warnings(_provider, []), do: []

  defp canonical_collision_warnings(provider, collisions) do
    [
      "Ignored namespaced #{inspect(provider)} values for #{format_keys(collisions)} because explicit top-level canonical options take precedence."
    ]
  end

  defp apply_warning_policy(normalized, [], _opts), do: {:ok, normalized, []}

  defp apply_warning_policy(normalized, warnings, opts) do
    case Keyword.get(opts, :on_unsupported, :warn) do
      :error ->
        {:error,
         Error.exception(
           tag: :unsupported_options,
           reason: Enum.join(warnings, "; "),
           context: []
         )}

      :ignore ->
        {:ok, normalized, []}

      _policy ->
        {:ok, normalized, warnings}
    end
  end

  defp canonical_option_keys(:embedding), do: schema_keys(ReqLLM.Embedding.schema())
  defp canonical_option_keys(:image), do: schema_keys(ReqLLM.Images.schema())
  defp canonical_option_keys(:transcription), do: schema_keys(ReqLLM.Transcription.schema())
  defp canonical_option_keys(:speech), do: schema_keys(ReqLLM.Speech.schema())
  defp canonical_option_keys(:rerank), do: schema_keys(ReqLLM.Rerank.schema())
  defp canonical_option_keys(:ocr), do: schema_keys(ReqLLM.OCR.schema())

  defp canonical_option_keys(_operation),
    do: schema_keys(ReqLLM.Provider.Options.generation_schema())

  defp schema_keys(%NimbleOptions{schema: schema}),
    do: schema |> Keyword.keys() |> Enum.reject(&(&1 == :provider_options))

  defp provider_schema_keys(provider_mod) do
    if function_exported?(provider_mod, :provider_schema, 0) do
      provider_mod.provider_schema().schema |> Keyword.keys() |> key_index()
    else
      %{}
    end
  end

  defp known_provider_ids(provider), do: key_index([provider | ReqLLM.Providers.list()])

  defp key_index(keys) do
    Enum.reduce(keys, %{}, fn key, index ->
      index |> Map.put(key, key) |> Map.put(Atom.to_string(key), key)
    end)
  end

  defp foreign_namespace(foreign_provider, selected_provider) do
    invalid_parameter(
      "provider_options namespace #{inspect(foreign_provider)} does not match selected provider #{inspect(selected_provider)}; use the #{inspect(selected_provider)} namespace"
    )
  end

  defp invalid_namespace_structure(provider) do
    invalid_parameter(
      "provider_options namespace #{inspect(provider)} must contain a keyword list or map"
    )
  end

  defp validate_keyword_options(opts) do
    if Keyword.keyword?(opts), do: :ok, else: invalid_parameter("options must be a keyword list")
  end

  defp format_keys(keys), do: Enum.map_join(keys, ", ", &inspect/1)

  defp invalid_parameter(message), do: {:error, Parameter.exception(parameter: message)}
end

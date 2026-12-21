defmodule ReqLLM.Provider.Options.Precedence do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Provider.Options.Namespace

  @type warnings :: [String.t()]

  @doc """
  Merges caller values over defaults.

  Every default-versus-caller rule uses this one function: tuple model defaults,
  application and model provider option defaults, and `Options.merge_with_defaults/2`.
  Keys from `overrides` replace the same keys in `defaults`. The remaining defaults
  come first in their own order, followed by `overrides` in theirs.
  """
  @spec merge(keyword(), keyword()) :: keyword()
  def merge(defaults, overrides), do: Keyword.merge(defaults, overrides)

  @doc """
  Rewrites the `:stream?` alias to `:stream`.

  A non-nil `:stream?` replaces any explicit `:stream` and moves to the end.
  """
  @spec stream_alias(keyword()) :: keyword()
  def stream_alias(opts) do
    case Keyword.pop(opts, :stream?) do
      {nil, rest} -> rest
      {value, rest} -> Keyword.put(rest, :stream, value)
    end
  end

  @doc """
  Returns the option names of a provider's `provider_schema/0`.

  Providers without a schema return `[]`.
  """
  @spec schema_keys(module()) :: [atom()]
  def schema_keys(provider_mod) do
    if function_exported?(provider_mod, :provider_schema, 0) do
      provider_mod.provider_schema().schema |> Keyword.keys()
    else
      []
    end
  end

  @doc """
  Resolves request options into the canonical shape every later stage reads.

  Applies, in order: namespaced provider options, application and model defaults,
  flat provider option names, and the `:stream?` alias. Returns the options and the
  warnings the namespace and default layers produced. This function does not log,
  so each caller decides whether the warnings are logged, enforced or reported.
  """
  @spec resolve(module(), atom(), LLMDB.Model.t(), keyword()) ::
          {:ok, keyword(), warnings()} | {:error, Exception.t()}
  def resolve(provider_mod, operation, model, opts) do
    with {:ok, namespaced, warnings} <-
           Namespace.normalize(provider_mod, operation, model, opts),
         {:ok, flat} <- normalize_flat(provider_mod, namespaced) do
      {:ok, stream_alias(flat), warnings}
    end
  end

  @doc """
  Same as `resolve/4` but raises the error.
  """
  @spec resolve!(module(), atom(), LLMDB.Model.t(), keyword()) :: {keyword(), warnings()}
  def resolve!(provider_mod, operation, model, opts) do
    {namespaced, warnings} = Namespace.normalize!(provider_mod, operation, model, opts)
    {stream_alias(normalize_flat!(provider_mod, namespaced)), warnings}
  end

  @doc """
  Turns a map-shaped `:provider_options` container into an atom-keyed keyword list.

  Keyword containers and options without `:provider_options` pass through. Pass
  `schema_keys` when the caller already read them to avoid reading them again.
  """
  @spec normalize_flat(module(), keyword(), [atom()] | nil) ::
          {:ok, keyword()} | {:error, Exception.t()}
  def normalize_flat(provider_mod, opts, schema_keys \\ nil) do
    {:ok, normalize_flat!(provider_mod, opts, schema_keys)}
  rescue
    error -> {:error, error}
  end

  defp normalize_flat!(provider_mod, opts, schema_keys \\ nil) do
    case Keyword.fetch(opts, :provider_options) do
      {:ok, provider_options} when is_map(provider_options) ->
        normalized = normalize_option_map!(provider_mod, provider_options, schema_keys)
        Keyword.put(opts, :provider_options, normalized)

      _other ->
        opts
    end
  end

  defp normalize_option_map!(provider_mod, provider_options, schema_keys) do
    schema_names =
      (schema_keys || schema_keys(provider_mod))
      |> Map.new(&{Atom.to_string(&1), &1})

    provider_options
    |> Enum.map(fn
      {key, value} when is_atom(key) ->
        {key, value}

      {key, value} when is_binary(key) ->
        case Map.fetch(schema_names, key) do
          {:ok, normalized_key} ->
            {normalized_key, value}

          :error ->
            raise Parameter.exception(parameter: "unknown string provider option name")
        end

      {_key, _value} ->
        raise Parameter.exception(
                parameter: "invalid provider option key; expected an atom or string"
              )
    end)
    |> reject_normalized_map_collisions!()
  end

  defp reject_normalized_map_collisions!(provider_options) do
    keys = Keyword.keys(provider_options)

    if length(keys) == MapSet.size(MapSet.new(keys)) do
      provider_options
    else
      raise Parameter.exception(
              parameter: "provider_options map contains duplicate atom/string option names"
            )
    end
  end
end

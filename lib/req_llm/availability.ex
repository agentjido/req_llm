defmodule ReqLLM.Availability do
  @moduledoc false

  alias ReqLLM.Provider.Declarations

  @query_opts [:scope, :prefer, :require, :forbid]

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

  defp configured_provider?(provider, opts) do
    case Declarations.first_party(provider, :resolved_availability_requirement, 1) do
      {:ok, provider_module} ->
        provider_module.resolved_availability_requirement(&option_value(opts, &1))
        |> requirement_met?()

      :error ->
        auth_resolvable?(provider, opts)
    end
  end

  defp requirement_met?({:all, requirements}), do: Enum.all?(requirements, &requirement_met?/1)
  defp requirement_met?({:any, requirements}), do: Enum.any?(requirements, &requirement_met?/1)
  defp requirement_met?({:value, value}), do: present?(value)
  defp requirement_met?({:check, check}), do: check.()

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

  defp option_value(opts, key) do
    Keyword.get(opts, key) || provider_option_value(opts, key)
  end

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
end

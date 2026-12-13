defmodule ReqLLM.Provider.Options.Defaults do
  @moduledoc false

  alias ReqLLM.Provider.Options.Namespace

  @spec merge(module(), atom(), LLMDB.Model.t(), keyword()) ::
          {:ok, keyword(), [String.t()]} | {:error, Exception.t()}
  def merge(provider_mod, operation, model, opts) do
    layers = layers(model)
    merge(layers, Namespace.scope(provider_mod, operation, model.provider, opts, layers), opts)
  end

  def layers(model) do
    config = Application.get_env(:req_llm, model.provider, [])

    case {value(config), value(model.extra)} do
      {nil, nil} -> nil
      layers -> layers
    end
  end

  def merge(nil, _scope, opts), do: {:ok, opts, []}

  def merge({app, model}, scope, opts) do
    with {:ok, app, app_warnings} <- normalize_layer(app, scope, opts),
         {:ok, model, model_warnings} <- normalize_layer(model, scope, opts),
         {:ok, explicit} <- Namespace.normalize_flat(scope, opts),
         {:ok, values} <- provider_values(explicit) do
      defaults = Keyword.merge(app, model) |> Keyword.drop(Keyword.keys(explicit))
      merged = Keyword.put(explicit, :provider_options, Keyword.merge(defaults, values))
      {:ok, merged, app_warnings ++ model_warnings}
    end
  end

  defp normalize_layer(nil, _, _), do: {:ok, [], []}

  defp normalize_layer(layer, scope, opts) do
    with {:ok, normalized, warnings} <-
           Namespace.normalize_layer(scope, Keyword.put(opts, :provider_options, layer)),
         {:ok, normalized} <- Namespace.normalize_flat(scope, normalized),
         {:ok, values} <- provider_values(normalized) do
      {:ok, values, warnings}
    end
  end

  defp provider_values(opts) do
    values = Keyword.get(opts, :provider_options, [])

    if is_list(values) and Keyword.keyword?(values) do
      {:ok, values}
    else
      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter: "provider options and defaults must be keyword lists or maps"
       )}
    end
  end

  defp value(config) when is_list(config), do: Keyword.get(config, :provider_options)
  defp value(%{provider_options: values}), do: values
  defp value(%{"provider_options" => values}), do: values
  defp value(_), do: nil
end

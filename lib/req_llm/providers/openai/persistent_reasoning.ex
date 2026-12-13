defmodule ReqLLM.Providers.OpenAI.PersistentReasoning do
  @moduledoc false

  alias ReqLLM.Provider.Utils
  alias ReqLLM.Providers.OpenAI.{AdapterHelpers, Astra}

  @persistent %{"deadline" => "24h"}
  @clock %{"type" => "clock"}
  @reasoning %{"experimental" => %{"persistent" => @persistent}}
  @mapping %{"reasoning" => @reasoning, "tools" => [@clock]}

  def validate!(model, effort) do
    unless supported?(model) do
      Astra.invalid!(
        "persistent_reasoning requires an OpenAI Responses model with persistent mode support"
      )
    end

    if effort not in [nil, :default, "default"] do
      Astra.invalid!("persistent_reasoning cannot be combined with reasoning_effort")
    end
  end

  defp supported?(model) do
    extra = Map.get(model, :extra) || %{}
    experimental = Utils.stringify_keys_deep(extra[:experimental] || extra["experimental"])

    case experimental do
      %{"modes" => %{"persistent" => mode}} -> supported_mode?(mode)
      _ -> AdapterHelpers.gpt63_astra_model?(Map.get(model, :provider_model_id) || model.id)
    end
  end

  defp supported_mode?(%{
         "supported" => true,
         "apis" => apis,
         "provider" => %{"body" => @mapping}
       })
       when is_list(apis), do: "responses" in apis

  defp supported_mode?(_), do: false

  def put_mode(body, true) do
    reasoning = Map.merge(Map.delete(body["reasoning"] || %{}, "effort"), @reasoning)
    tools = Enum.reject(body["tools"] || [], &(&1["type"] == "clock"))

    body
    |> Map.put("reasoning", reasoning)
    |> Map.put("tools", tools ++ [@clock])
  end

  def put_mode(body, _disabled), do: body

  def validate_native!(
        %{"reasoning" => %{"experimental" => %{"persistent" => config}}} = body,
        model
      ) do
    validate!(model, body["reasoning"]["effort"])

    unless config == @persistent and Enum.any?(body["tools"] || [], &(&1["type"] == "clock")) do
      Astra.invalid!("Persistent reasoning requires a 24h deadline and the hosted clock tool")
    end

    if Map.has_key?(body, "truncation") do
      Astra.invalid!("Persistent reasoning does not support truncation")
    end
  end

  def validate_native!(_body, _model), do: :ok
end

defmodule ReqLLM.Step.Usage do
  @moduledoc """
  Centralized Req step that extracts token usage from provider responses,
  normalizes usage values across providers, computes costs, and emits telemetry.

  This step:
  * Extracts token usage numbers from provider responses
  * Normalizes usage data across different provider formats
  * Calculates costs using ReqLLM.Model cost metadata
  * Stores usage data in `response.private[:req_llm][:usage]`
  * Emits telemetry events for monitoring

  ## Usage

      request
      |> ReqLLM.Step.Usage.attach(model)

  ## Telemetry Events

  Emits `[:req_llm, :token_usage]` events with:
  * Measurements: `%{tokens: %{input: 123, output: 456, reasoning: 64}, cost: 0.0123}`
  * Metadata: `%{model: %LLMDB.Model{}}`
  """

  alias ReqLLM.Usage.Pipeline

  @doc """
  Attaches the Usage step to a Req request.

  ## Parameters

  - `req` - The Req.Request struct
  - `model` - Optional ReqLLM.Model struct for cost calculation
  - `opts` - Optional placement settings. `:before` inserts the step before a
    named response step and appends it when that name is absent.

  ## Examples

      request
      |> ReqLLM.Step.Usage.attach(model)

      request
      |> ReqLLM.Step.Usage.attach(model, before: :llm_telemetry_stop)

  """
  @spec attach(Req.Request.t(), LLMDB.Model.t() | nil, keyword()) :: Req.Request.t()
  def attach(%Req.Request{} = req, model \\ nil, opts \\ []) do
    req
    |> attach_response_step(Keyword.get(opts, :before))
    |> then(fn r ->
      if model, do: Req.Request.put_private(r, :req_llm_model, model), else: r
    end)
  end

  defp attach_response_step(req, nil) do
    Req.Request.append_response_steps(req, llm_usage: &__MODULE__.handle/1)
  end

  defp attach_response_step(req, before) when is_atom(before) do
    {leading, trailing} =
      Enum.split_while(req.response_steps, fn {name, _step} -> name != before end)

    %{req | response_steps: leading ++ [llm_usage: &__MODULE__.handle/1] ++ trailing}
  end

  @doc false
  @spec handle({Req.Request.t(), Req.Response.t()}) :: {Req.Request.t(), Req.Response.t()}
  def handle({req, resp}) do
    with {:ok, model} <- fetch_model(req),
         {:ok, usage} <- Pipeline.extract(resp.body, model, req.options[:operation]),
         {:ok, cost_breakdown} <-
           Pipeline.cost(usage, model, pricing_context(req, resp.body, model)) do
      meta = usage |> Pipeline.price(cost_breakdown) |> Pipeline.buffered_measurements(usage)

      ReqLLM.Telemetry.emit_token_usage(
        model,
        meta,
        request_id: req.private[:req_llm_request_id],
        operation: req.options[:operation] || :chat,
        mode: :sync,
        provider: model.provider,
        transport: :req
      )

      req_llm_data = Map.get(resp.private, :req_llm, %{})

      updated_req_llm_data =
        case cost_breakdown do
          %{cost: %{} = cost} -> Map.merge(req_llm_data, %{usage: meta, cost: cost})
          _ -> req_llm_data |> Map.put(:usage, meta) |> Map.delete(:cost)
        end

      updated_resp =
        case resp.body do
          %ReqLLM.Response{usage: response_usage} when is_map(response_usage) ->
            augmented_usage =
              Pipeline.buffered_response_usage(response_usage, usage, cost_breakdown)

            %{resp | body: %{resp.body | usage: augmented_usage}}

          _ ->
            resp
        end

      updated_resp = %{
        updated_resp
        | private: Map.put(updated_resp.private, :req_llm, updated_req_llm_data)
      }

      {req, updated_resp}
    else
      _ -> {req, drop_cost(resp)}
    end
  end

  defp drop_cost(%Req.Response{private: %{req_llm: %{cost: _} = data}} = resp),
    do: %{resp | private: Map.put(resp.private, :req_llm, Map.delete(data, :cost))}

  defp drop_cost(resp), do: resp

  defp pricing_context(req, body, model) do
    Pipeline.pricing_context(
      model,
      {:buffered, body},
      req.private[:req_llm_pricing_context],
      fn -> {req.url, req.body || req.options[:json]} end
    )
  end

  @spec fetch_model(Req.Request.t()) :: {:ok, LLMDB.Model.t()} | :error
  defp fetch_model(%Req.Request{private: private, options: options}) do
    case private[:req_llm_model] || options[:model] do
      %LLMDB.Model{} = model -> {:ok, model}
      _ -> :error
    end
  end
end

defmodule ReqLLM.Usage.Pipeline do
  @moduledoc false

  # One usage and cost path for buffered and streamed results.
  #
  # `ReqLLM.Step.Usage` reads a buffered response and writes the result back.
  # `ReqLLM.StreamServer` collects usage reports as chunks arrive and decides
  # when to price. Both call these pure functions for every step they share:
  # normalization, the merge of usage reports, the pricing context, the cost
  # breakdown, and pricing.
  #
  # A step that gives a different value on each path keeps one clause for each
  # source, `:buffered` or `:stream`. Each such difference is public behavior.

  alias ReqLLM.Provider.Declarations
  alias ReqLLM.Usage.Cost

  @type source :: :buffered | :stream
  @type pricing_source :: {:buffered, term()} | {:stream, term()}

  @telemetry_cost_keys [:input_cost, :output_cost, :reasoning_cost, :total_cost]

  @doc """
  Normalizes one raw usage report into the canonical usage map.
  """
  @spec normalize(term()) :: map()
  def normalize(raw_usage), do: ReqLLM.Usage.normalize(raw_usage)

  @doc """
  Merges a normalized usage report into the usage collected so far.
  """
  @spec merge(map(), map()) :: map()
  def merge(existing, normalized), do: ReqLLM.Usage.merge(existing, normalized)

  @doc """
  Reads and normalizes the usage of a buffered response body.

  The provider's `extract_usage/2` comes first. The body shape is the
  fallback. Rerank and embedding usage reports output as reported.
  """
  @spec extract(term(), LLMDB.Model.t(), atom() | nil) :: {:ok, map()} | :error
  def extract(body, %LLMDB.Model{} = model, operation) do
    case extract_usage(body, provider_module(model), model) do
      {:ok, usage} -> {:ok, complete_operation_usage(usage, operation)}
      :error -> :error
    end
  end

  @doc """
  Resolves the pricing context for a model.

  A first-party provider that declares `resolved_pricing_context/4` resolves
  the context from the request URL, the returned pricing facts, the caller's
  context, and the request body. `request` returns `{url, request_body}` and
  runs only for such a provider. Other providers use the caller's context.

  The returned pricing facts come from a different place on each path:

    * `{:buffered, body}` - the provider's `resolved_pricing_metadata/1` of
      the response body.
    * `{:stream, provider_meta}` - the collected stream provider metadata, as
      is.
  """
  @spec pricing_context(map(), pricing_source(), term(), (-> {term(), term()})) :: term()
  def pricing_context(model, source, base_context, request) do
    case Declarations.first_party(model.provider, :resolved_pricing_context, 4) do
      {:ok, provider_module} ->
        {url, request_body} = request.()

        provider_module.resolved_pricing_context(
          url,
          pricing_metadata(provider_module, source),
          base_context,
          request_body
        )

      :error ->
        base_context
    end
  end

  @doc """
  Computes the cost breakdown of a normalized usage map.
  """
  @spec cost(map(), LLMDB.Model.t(), term()) :: {:ok, map() | nil}
  def cost(usage, %LLMDB.Model{} = model, pricing_context),
    do: Cost.breakdown(usage, model, pricing_context)

  @doc """
  Puts a cost breakdown on a usage map. A `nil` breakdown marks the pricing
  unknown. A provider-reported charge replaces the catalog total.
  """
  @spec price(map(), map() | nil) :: map()
  def price(usage, cost_breakdown), do: Cost.merge(usage, cost_breakdown)

  @doc """
  Computes the cost breakdown of a usage map and puts it on the map.
  """
  @spec price(term(), term(), term()) :: term()
  def price(usage, %LLMDB.Model{} = model, pricing_context) when is_map(usage) do
    {:ok, cost_breakdown} = cost(usage, model, pricing_context)
    price(usage, cost_breakdown)
  end

  def price(usage, model, pricing_context),
    do: Cost.apply(usage, model, pricing_context: pricing_context)

  @doc """
  The buffered usage value for response metadata and the token usage event:
  the cost keys, the normalized token map under `:tokens`, `:cost`, and
  `:pricing`.
  """
  @spec buffered_measurements(map(), map()) :: map()
  def buffered_measurements(priced_usage, tokens) do
    priced_usage
    |> Map.take(@telemetry_cost_keys)
    |> Map.put(:tokens, tokens)
    |> Map.put(:cost, Map.get(priced_usage, :total_cost))
    |> Map.put(:pricing, priced_usage.pricing)
  end

  @doc """
  Completes the usage map a buffered response builder produced with the
  normalized usage and its cost breakdown.
  """
  @spec buffered_response_usage(map(), map(), map() | nil) :: map()
  def buffered_response_usage(response_usage, usage, cost_breakdown) do
    response_usage
    |> Map.put_new(:input_tokens, usage.input)
    |> Map.put_new(:output_tokens, usage.output)
    |> maybe_put_total_tokens(usage.total_tokens)
    |> Map.put(:reasoning_tokens, usage.reasoning)
    |> Map.put(:tool_use_input_tokens, usage.tool_use_input_tokens)
    |> Map.put(:cached_tokens, usage[:cached_input] || 0)
    |> Map.put(:cache_creation_tokens, usage[:cache_creation] || 0)
    |> Map.put(:tool_usage, usage.tool_usage)
    |> Map.put(:image_usage, usage.image_usage)
    |> Map.merge(Map.take(usage, [:provider_cost]))
    |> price(cost_breakdown)
  end

  defp pricing_metadata(provider_module, {:buffered, body}),
    do: provider_module.resolved_pricing_metadata(body)

  defp pricing_metadata(_provider_module, {:stream, provider_meta}), do: provider_meta

  defp complete_operation_usage(%{usage_reported: reported} = usage, operation)
       when operation in [:rerank, :embedding] do
    %{usage | usage_reported: Map.put(reported, :output, true)}
  end

  defp complete_operation_usage(usage, _operation), do: usage

  defp provider_module(%LLMDB.Model{provider: provider_id}) do
    case ReqLLM.provider(provider_id) do
      {:ok, module} -> module
      _ -> nil
    end
  end

  defp extract_usage(body, nil, _model), do: fallback_extract_usage(body)

  defp extract_usage(body, module, model),
    do: provider_extract_usage(body, module, model) || fallback_extract_usage(body)

  defp provider_extract_usage(body, module, model) when is_atom(module) do
    if function_exported?(module, :extract_usage, 2) do
      case module.extract_usage(body, model) do
        {:ok, usage} -> {:ok, normalize(usage)}
        _ -> nil
      end
    end
  end

  defp fallback_extract_usage(%{"usage" => usage}) when is_map(usage),
    do: {:ok, normalize(usage)}

  defp fallback_extract_usage(%{"prompt_tokens" => input, "completion_tokens" => output}),
    do: {:ok, normalize(%{input: input, output: output})}

  defp fallback_extract_usage(%{"input_tokens" => input, "output_tokens" => output}),
    do: {:ok, normalize(%{input: input, output: output})}

  defp fallback_extract_usage(%ReqLLM.Response{usage: usage}) when is_map(usage),
    do: {:ok, normalize(usage)}

  defp fallback_extract_usage(_body), do: :error

  defp maybe_put_total_tokens(map, total) when is_number(total),
    do: Map.put_new(map, :total_tokens, total)

  defp maybe_put_total_tokens(map, _total), do: map
end

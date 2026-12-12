defmodule ReqLLM.Providers.Superlinked do
  @moduledoc """
  Superlinked Inference Engine provider.

  Chat, streaming, tools, and dense embeddings use the OpenAI-compatible SIE
  endpoints. Reranking uses the native SIE score endpoint and returns ReqLLM's
  canonical rerank response.

  The hosted service uses `https://api.superlinked.com/v1` and bearer
  authentication from `SIE_API_KEY`. Pass `:base_url` for SIE Local or SIE
  Cluster.

  SIE can return `503 PROVISIONING` with `Retry-After` during a cold start.
  ReqLLM applies its bounded retry policy. Increase `:max_retries`,
  `:receive_timeout`, and `:total_timeout` when a deployment can take longer to
  become ready.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  use ReqLLM.Provider,
    id: :superlinked,
    default_base_url: "https://api.superlinked.com/v1",
    default_env_key: "SIE_API_KEY"

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.Defaults.RequestPreparation

  @provider_schema []

  @impl ReqLLM.Provider
  def prepare_request(:rerank, model_spec, %{query: _, documents: _} = input, opts) do
    RequestPreparation.prepare_rerank_request(__MODULE__, model_spec, input, opts, fn model,
                                                                                      processed ->
      model_id = model.provider_model_id || model.id
      path = "/score/#{URI.encode(model_id, &URI.char_unreserved?/1)}"
      body = build_body(:rerank, model, input, processed)
      {path, ReqLLM.Schema.apply_property_ordering(body)}
    end)
  end

  def prepare_request(operation, model_spec, input, opts) do
    Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  @impl ReqLLM.Provider
  def build_body(:rerank, _model, %{query: query, documents: documents}, _opts) do
    %{
      query: %{id: "query", text: query},
      items:
        documents
        |> Enum.with_index(fn document, index ->
          %{id: Integer.to_string(index), text: document}
        end)
    }
  end

  def build_body(:rerank, model, _input, opts) do
    build_body(:rerank, model, %{query: opts[:query], documents: opts[:documents] || []}, opts)
  end

  def build_body(operation, model, input, opts) do
    Defaults.default_build_body(operation, model, input, opts)
  end

  @impl ReqLLM.Provider
  def decode_response(%Request{} = request, %HTTPResponse{} = response) do
    operation =
      Request.get_private(request, :operation) || Request.get_option(request, :operation)

    case {operation, response.status} do
      {:rerank, status} when status in 200..299 ->
        {:ok, response.body |> ensure_parsed_body() |> normalize_score_response()}

      {_operation, status} when status not in 200..299 ->
        {:error,
         ReqLLM.Error.API.Request.exception(
           reason: "Superlinked API error",
           status: status,
           response_body: ensure_parsed_body(response.body),
           headers: response.headers
         )}

      {_operation, _status} ->
        Defaults.default_decode_response(request, response)
    end
  end

  @impl ReqLLM.Provider
  def translate_options(:rerank, _model, opts) do
    case Keyword.pop(opts, :max_tokens_per_doc) do
      {nil, translated} ->
        {translated, []}

      {_value, translated} ->
        {translated,
         ["Superlinked SIE does not accept :max_tokens_per_doc on its native score route"]}
    end
  end

  def translate_options(operation, model, opts) do
    Defaults.default_translate_options(operation, model, opts)
  end

  defp normalize_score_response(%{"scores" => scores} = body) when is_list(scores) do
    results =
      Enum.map(scores, fn
        %{"item_id" => item_id, "score" => score} when is_binary(item_id) ->
          case Integer.parse(item_id) do
            {index, ""} -> %{"index" => index, "relevance_score" => score}
            _invalid -> %{}
          end

        _invalid ->
          %{}
      end)

    %{
      "id" => body["query_id"],
      "model" => body["model"],
      "results" => results,
      "usage" => body["usage"]
    }
  end

  defp normalize_score_response(body), do: body
end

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
  alias ReqLLM.Provider.HTTPRequest
  alias ReqLLM.Provider.Options

  @provider_schema []

  @impl ReqLLM.Provider
  def prepare_request(
        :rerank,
        model_spec,
        %{query: query, documents: documents} = input,
        opts
      ) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- HTTPRequest.validate_provider(__MODULE__, model),
         opts_with_input =
           opts
           |> Keyword.put(:query, query)
           |> Keyword.put(:documents, documents)
           |> Keyword.put(:operation, :rerank),
         {:ok, processed_opts} <- Options.process(__MODULE__, :rerank, model, opts_with_input) do
      provider_model_id = model.provider_model_id || model.id
      api_key = ReqLLM.Keys.get!(model, processed_opts)
      body = build_body(:rerank, model, input, processed_opts)
      ordered_body = ReqLLM.Schema.apply_property_ordering(body)

      headers = [
        {"content-type", "application/json"},
        {"authorization", "Bearer " <> api_key}
      ]

      private =
        HTTPRequest.base_private(__MODULE__, model, :rerank, processed_opts, %{
          query: query,
          documents: documents
        })

      {:ok,
       HTTPRequest.build(
         method: :post,
         base_url: Keyword.get(processed_opts, :base_url, default_base_url()),
         url: "/score/#{URI.encode(provider_model_id, &URI.char_unreserved?/1)}",
         headers: headers,
         opts: processed_opts,
         default_timeout: 30_000,
         request_options: %{json: ordered_body},
         private: private
       )}
    end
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
        |> Enum.with_index()
        |> Enum.map(fn {document, index} ->
          %{id: Integer.to_string(index), text: document}
        end)
    }
  end

  def build_body(:rerank, _model, _input, opts) do
    %{
      query: %{id: "query", text: opts[:query]},
      items:
        (opts[:documents] || [])
        |> Enum.with_index()
        |> Enum.map(fn {document, index} ->
          %{id: Integer.to_string(index), text: document}
        end)
    }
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

defmodule ReqLLM.Providers.Cohere do
  @moduledoc """
  Cohere provider implementation for reranking operations.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.Defaults.RequestPreparation

  use ReqLLM.Provider,
    id: :cohere,
    default_base_url: "https://api.cohere.com",
    default_env_key: "COHERE_API_KEY"

  @provider_schema [
    priority: [
      type: :non_neg_integer,
      doc:
        "Controls request priority. Lower numbers are handled sooner when the service is " <>
          "under load."
    ]
  ]

  @impl ReqLLM.Provider
  def prepare_request(:rerank, model_spec, %{query: _, documents: _} = input, opts) do
    RequestPreparation.prepare_rerank_request(__MODULE__, model_spec, input, opts, fn model,
                                                                                      processed ->
      path = Keyword.get(processed, :rerank_path, "/v2/rerank")
      {path, build_body(:rerank, model, input, processed)}
    end)
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    RequestPreparation.unsupported_operation(__MODULE__, operation, [
      :rerank
    ])
  end

  @impl ReqLLM.Provider
  def build_body(operation, model, input, opts) do
    ReqLLM.Providers.CohereRerank.build_body(operation, model, input, opts)
  end

  @impl ReqLLM.Provider
  def decode_response(%Request{} = _req, %HTTPResponse{status: status} = resp)
      when status in 200..299 do
    {:ok, ensure_parsed_body(resp.body)}
  end

  def decode_response(%Request{} = _req, %HTTPResponse{status: status} = resp) do
    {:error,
     ReqLLM.HTTPErrorMapping.api_response(
       "Cohere API error",
       status,
       ensure_parsed_body(resp.body),
       headers: HTTPResponse.take_headers(resp, ["retry-after"])
     )}
  end

  @impl ReqLLM.Provider
  def extract_usage(body, _model), do: ReqLLM.Providers.CohereRerank.extract_usage(body)

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.RequestPlan.wire_protocol()
  def resolved_wire_protocol(_model, :rerank, _opts), do: :cohere_rerank
  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_rerank_model?(String.t()) :: boolean()
  def resolved_rerank_model?(model_id), do: String.contains?(model_id, "rerank")

  @doc false
  @spec resolved_model_operations() :: [atom()]
  def resolved_model_operations, do: [:rerank]
end

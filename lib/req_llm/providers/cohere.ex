defmodule ReqLLM.Providers.Cohere do
  @moduledoc """
  Cohere provider implementation for reranking operations.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.HTTPRequest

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
  def prepare_request(:rerank, model_spec, %{query: query, documents: documents} = input, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- HTTPRequest.validate_provider(__MODULE__, model),
         opts_with_input =
           opts
           |> Keyword.put(:query, query)
           |> Keyword.put(:documents, documents)
           |> Keyword.put(:operation, :rerank),
         {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(__MODULE__, :rerank, model, opts_with_input) do
      api_key = ReqLLM.Keys.get!(model, processed_opts)
      body = build_body(:rerank, model, input, processed_opts)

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
         url: Keyword.get(processed_opts, :rerank_path, "/v2/rerank"),
         headers: headers,
         opts: processed_opts,
         default_timeout: 30_000,
         request_options: %{json: body},
         private: private
       )}
    end
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    {:error,
     Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(__MODULE__)}. " <>
           "Supported operations: [:rerank]"
     )}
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
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(_model, :rerank, _opts), do: :cohere_rerank
  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_rerank_model?(String.t()) :: boolean()
  def resolved_rerank_model?(model_id), do: String.contains?(model_id, "rerank")

  @doc false
  @spec resolved_model_operations() :: [atom()]
  def resolved_model_operations, do: [:rerank]
end

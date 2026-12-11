defmodule ReqLLM.Providers.TypeSafe do
  @moduledoc """
  TypeSafe evaluation provider for Jev and later System One models.

  TypeSafe does not support chat, text generation, or arbitrary JSON schemas.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Evaluation.Codec
  alias ReqLLM.Evaluation.Execution
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.HTTPRequest
  alias ReqLLM.Provider.Options

  use ReqLLM.Provider,
    id: :typesafe,
    default_base_url: "https://api.typesafe.ai",
    default_env_key: "TYPESAFE_API_KEY"

  @impl ReqLLM.Provider
  def evaluation_protocols, do: ["typesafe_systemone"]

  @impl ReqLLM.Provider
  def prepare_request(
        :evaluate,
        model_spec,
        %{state: state, questions: questions} = input,
        opts
      ) do
    with {:ok, opts} <- normalize_http_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, endpoint} <- Execution.endpoint(model, default_base_url(), opts),
         {:ok, api_key, _source} <- ReqLLM.Keys.get(model, opts) do
      timeout = Keyword.get(opts, :receive_timeout, 30_000)
      body = build_body(:evaluate, model, input, opts)

      headers = [
        {"content-type", "application/json"},
        {"authorization", "Bearer " <> api_key}
      ]

      private =
        HTTPRequest.base_private(__MODULE__, model, :evaluate, opts, %{
          state: state,
          questions: questions,
          llm_canonical_json: body
        })

      {:ok,
       HTTPRequest.build(
         method: :post,
         url: Execution.url(endpoint.base_url, endpoint.path),
         headers: headers,
         opts: opts,
         default_timeout: timeout,
         default_pool_timeout: true,
         default_options: %{redirect: false},
         request_options: %{json: body},
         private: private
       )}
    else
      {:error, message} when is_binary(message) ->
        {:error, Parameter.exception(parameter: message)}

      {:error, _reason} = error ->
        error
    end
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    {:error,
     Parameter.exception(
       parameter: "operation #{inspect(operation)} is not supported by TypeSafe; use evaluate/4"
     )}
  end

  @impl ReqLLM.Provider
  def build_body(
        :evaluate,
        %LLMDB.Model{} = model,
        %{state: state, questions: questions},
        _opts
      ) do
    %{
      model: evaluation_model_id(model),
      state: state,
      questions: Codec.normalize_questions(questions)
    }
  end

  def build_body(:evaluate, %LLMDB.Model{} = model, _input, opts) do
    %{
      model: evaluation_model_id(model),
      state: opts[:state],
      questions: Codec.normalize_questions(opts[:questions])
    }
  end

  @impl ReqLLM.Provider
  def decode_response(%Request{}, %HTTPResponse{status: status} = response)
      when status in 200..299 do
    body = ensure_parsed_body(response.body)

    case Codec.decode_response(body, :typesafe) do
      {:ok, result} ->
        {:ok, result}

      _other ->
        {:error,
         ReqLLM.HTTPErrorMapping.api_response(
           "Invalid TypeSafe evaluation response",
           status,
           body
         )}
    end
  end

  def decode_response(%Request{}, %HTTPResponse{status: status} = response) do
    {:error,
     ReqLLM.HTTPErrorMapping.api_response(
       "TypeSafe evaluation failed",
       status,
       ensure_parsed_body(response.body)
     )}
  end

  @impl ReqLLM.Provider
  def extract_usage(%{"usage" => usage}, _model) when is_map(usage), do: {:ok, usage}
  def extract_usage(_body, _model), do: {:error, :no_usage_found}

  defp normalize_http_options(opts) do
    {:ok, Options.normalize_http_options!(opts)}
  rescue
    error in Parameter -> {:error, error}
  end

  defp evaluation_model_id(%LLMDB.Model{execution: %{evaluate: evaluate}} = model)
       when is_map(evaluate) do
    evaluate[:provider_model_id] || model.provider_model_id || model.id
  end

  defp evaluation_model_id(%LLMDB.Model{} = model) do
    model.provider_model_id || model.id
  end

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_uncataloged_model(String.t()) :: {:inline, map()}
  def resolved_uncataloged_model(model_id) do
    {:inline,
     %{
       provider: :typesafe,
       id: model_id,
       capabilities: %{chat: false, streaming: %{text: false, tool_calls: false}}
     }}
  end

  @doc false
  @spec resolved_generation_disabled?() :: true
  def resolved_generation_disabled?, do: true
end

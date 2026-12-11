defmodule ReqLLM.Providers.CatalogGateway do
  @moduledoc """
  Runs shared wire protocols for providers with LLMDB execution metadata.

  Registered provider modules take priority. This adapter only uses explicit
  model execution data and provider bearer authentication metadata. It supports
  OpenAI Chat Completions, OpenAI-compatible transcription, Cohere-compatible
  reranking, and decision evaluation.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.Defaults.RequestPreparation
  alias ReqLLM.Provider.HTTPRequest
  alias ReqLLM.Provider.Options
  alias ReqLLM.Provider.StructuredOutput
  alias ReqLLM.ProviderDispatch
  alias ReqLLM.Transcription.OpenAICompatible

  use ReqLLM.Provider, id: :catalog_gateway, default_base_url: ""

  @impl ReqLLM.Provider
  def prepare_request(:chat, model_spec, input, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         {:ok, contract} <- contract(model, :chat, opts),
         {:ok, api_key} <- credential(model.provider, contract.auth, opts) do
      prepare_chat_request(model, contract, api_key, :chat, input, opts)
    end
  end

  def prepare_request(:object, model_spec, input, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         {:ok, contract} <- contract(model, :object, opts),
         {:ok, api_key} <- credential(model.provider, contract.auth, opts) do
      opts_with_tool =
        StructuredOutput.inject_tool(opts, model,
          tool_choice: :for_model,
          provider_module: __MODULE__
        )

      prepare_chat_request(model, contract, api_key, :object, input, opts_with_tool)
    end
  end

  def prepare_request(:rerank, model_spec, %{query: query, documents: documents} = input, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         {:ok, contract} <- contract(model, :rerank, opts),
         {:ok, api_key} <- credential(model.provider, contract.auth, opts),
         wire_model = %{model | provider_model_id: contract.provider_model_id},
         opts_with_input =
           opts
           |> Keyword.put(:query, query)
           |> Keyword.put(:documents, documents)
           |> Keyword.put(:operation, :rerank),
         {:ok, processed_opts} <-
           Options.process(__MODULE__, :rerank, wire_model, opts_with_input) do
      processed_opts =
        processed_opts
        |> Keyword.put(:base_url, contract.base_url)
        |> Keyword.put(:rerank_path, contract.path)

      body = build_body(:rerank, wire_model, input, processed_opts)

      headers = [
        {"content-type", "application/json"},
        {"authorization", "Bearer " <> api_key}
      ]

      private =
        HTTPRequest.base_private(__MODULE__, wire_model, :rerank, processed_opts, %{
          query: query,
          documents: documents
        })

      {:ok,
       HTTPRequest.build(
         method: :post,
         base_url: contract.base_url,
         url: contract.path,
         headers: headers,
         opts: processed_opts,
         default_timeout: 30_000,
         request_options: %{json: body},
         private: private
       )}
    end
  end

  def prepare_request(:evaluate, model_spec, input, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         {:ok, contract} <- contract(model, :evaluate, opts),
         {:ok, api_key} <- credential(model.provider, contract.auth, opts) do
      ReqLLM.Evaluation.Protocol.prepare_request(model, input, opts, contract, api_key)
    end
  end

  def prepare_request(:transcription, model_spec, audio_data, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         {:ok, contract} <- contract(model, :transcription, opts),
         {:ok, api_key} <- credential(model.provider, contract.auth, opts) do
      headers = [{"authorization", "Bearer " <> api_key}]

      {:ok,
       OpenAICompatible.build_request(__MODULE__, model, audio_data, opts, contract, headers)}
    end
  end

  def prepare_request(operation, model, _input, _opts) do
    ProviderDispatch.unsupported(
      model,
      operation,
      "only chat, object, rerank, transcription, and evaluate operations are supported"
    )
  end

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(_model, operation, _opts) when operation in [:chat, :object],
    do: :openai_chat

  def resolved_wire_protocol(_model, :rerank, _opts), do: :cohere_rerank
  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec contract(
          LLMDB.Model.t(),
          :chat | :object | :rerank | :transcription | :evaluate,
          keyword()
        ) ::
          {:ok, map()} | {:error, Exception.t()}
  def contract(%LLMDB.Model{} = model, operation, opts) do
    execution_operation = if operation == :chat, do: :text, else: operation
    execution = get_in(model.execution || %{}, [execution_operation])

    with :ok <- require_executable_model(model, operation),
         :ok <- require_execution(model, operation, execution),
         :ok <- require_streaming(model, operation, opts),
         {:ok, provider} <- fetch_provider(model, operation),
         {:ok, auth} <- require_bearer_auth(model, operation, provider),
         :ok <- require_plain_runtime(model, operation, provider),
         {:ok, base_url} <- require_base_url(model, operation, execution, provider, opts),
         {:ok, path} <- require_path(model, operation, execution, opts) do
      {:ok,
       %{
         auth: auth,
         wire_protocol: Map.get(execution, :wire_protocol),
         base_url: base_url,
         path: path,
         provider_model_id:
           Map.get(execution, :provider_model_id) || model.provider_model_id || model.id
       }}
    end
  end

  @impl ReqLLM.Provider
  def build_body(:rerank, model, input, opts) do
    ReqLLM.Providers.CohereRerank.build_body(:rerank, model, input, opts)
  end

  def build_body(operation, model, input, opts) do
    Defaults.default_build_body(operation, model, input, opts)
    |> ReqLLM.Providers.OpenAI.AdapterHelpers.translate_tool_choice_format()
  end

  @impl ReqLLM.Provider
  def decode_response(%Request{} = request, %HTTPResponse{} = response) do
    operation =
      Request.get_private(request, :operation) || Request.get_option(request, :operation)

    case operation do
      :evaluate ->
        ReqLLM.Evaluation.Protocol.decode_response(request, response)

      :rerank ->
        decode_rerank_response(response)

      _other ->
        Defaults.default_decode_response(request, response)
    end
  end

  @impl ReqLLM.Provider
  def extract_usage(%{"meta" => _meta} = body, _model) do
    ReqLLM.Providers.CohereRerank.extract_usage(body)
  end

  def extract_usage(body, model), do: Defaults.default_extract_usage(body, model)

  defp prepare_chat_request(model, contract, api_key, default_operation, input, opts) do
    wire_model = %{model | provider_model_id: contract.provider_model_id}

    RequestPreparation.prepare_chat_request(
      __MODULE__,
      wire_model,
      input,
      Keyword.put(opts, :base_url, contract.base_url),
      validate_provider: false,
      auth: {:bearer, api_key},
      base_url: contract.base_url,
      path: contract.path,
      default_operation: default_operation
    )
  end

  defp decode_rerank_response(%HTTPResponse{status: status} = response)
       when status in 200..299 do
    {:ok, ensure_parsed_body(response.body)}
  end

  defp decode_rerank_response(%HTTPResponse{status: status} = response) do
    {:error,
     ReqLLM.Error.API.Response.exception(
       reason: "Cohere-compatible rerank API error",
       status: status,
       headers: HTTPResponse.take_headers(response, ["retry-after"]),
       response_body: ensure_parsed_body(response.body)
     )}
  end

  defp require_executable_model(%{catalog_only: true} = model, operation) do
    ProviderDispatch.unsupported(model, operation, "the model is catalog only")
  end

  defp require_executable_model(_model, _operation), do: :ok

  defp require_execution(model, :evaluate, _execution) do
    case ReqLLM.Evaluation.Execution.contract(model) do
      {:ok, _execution} -> :ok
      {:error, _} = error -> error
    end
  end

  defp require_execution(
         model,
         operation,
         %{supported: true, family: "openai_chat_compatible", wire_protocol: "openai_chat"} =
           execution
       )
       when operation in [:chat, :object] do
    require_http_transport(model, operation, execution)
  end

  defp require_execution(
         model,
         :rerank,
         %{
           supported: true,
           family: "cohere_rerank_compatible",
           wire_protocol: "cohere_rerank"
         } = execution
       ) do
    require_http_transport(model, :rerank, execution)
  end

  defp require_execution(
         model,
         :transcription,
         %{supported: true, family: "openai_transcription", wire_protocol: "openai_transcription"} =
           execution
       ) do
    require_http_transport(model, :transcription, execution)
  end

  defp require_execution(model, operation, _execution) do
    requirement =
      case operation do
        :rerank ->
          "rerank execution contract with family cohere_rerank_compatible and " <>
            "wire protocol cohere_rerank"

        :transcription ->
          "transcription execution contract with family and wire protocol openai_transcription"

        _other ->
          "#{if operation == :chat, do: :text, else: operation} execution contract with " <>
            "family openai_chat_compatible and wire protocol openai_chat"
      end

    ProviderDispatch.unsupported(
      model,
      operation,
      "the model needs a supported #{requirement}"
    )
  end

  defp require_http_transport(model, operation, execution) do
    case Map.get(execution, :transport) do
      transport when transport in [nil, "http", "https", "http_request"] ->
        :ok

      transport ->
        ProviderDispatch.unsupported(
          model,
          operation,
          "transport #{inspect(transport)} is not supported"
        )
    end
  end

  defp require_streaming(model, operation, opts) do
    if opts[:stream] == true and get_in(model.capabilities || %{}, [:streaming, :text]) != true do
      ProviderDispatch.unsupported(
        model,
        operation,
        "the model does not declare text streaming support"
      )
    else
      :ok
    end
  end

  defp fetch_provider(model, operation) do
    case LLMDB.provider(model.provider) do
      {:ok, %{catalog_only: false, runtime: runtime}} when is_map(runtime) ->
        {:ok, runtime}

      _ ->
        ProviderDispatch.unsupported(
          model,
          operation,
          "the provider needs executable LLMDB runtime metadata"
        )
    end
  end

  defp require_bearer_auth(_model, _operation, %{auth: %{type: "bearer"} = auth}) do
    {:ok, auth}
  end

  defp require_bearer_auth(model, operation, _runtime) do
    ProviderDispatch.unsupported(model, operation, "only bearer authentication is supported")
  end

  defp require_plain_runtime(model, operation, runtime) do
    auth_headers = get_in(runtime, [:auth, :headers]) || []

    if auth_headers == [] && Map.get(runtime, :default_headers, %{}) == %{} &&
         Map.get(runtime, :default_query, %{}) == %{} do
      :ok
    else
      ProviderDispatch.unsupported(
        model,
        operation,
        "provider runtime headers or query parameters need a dedicated adapter"
      )
    end
  end

  defp require_base_url(model, operation, execution, runtime, opts) do
    base_url =
      opts[:base_url] || Map.get(execution, :base_url) || model.base_url ||
        Map.get(runtime, :base_url)

    uri =
      case is_binary(base_url) && URI.new(base_url) do
        {:ok, parsed_uri} -> parsed_uri
        _ -> nil
      end

    if uri && uri.scheme in ["https", "http"] && is_binary(uri.host) &&
         uri.host != "" && uri.userinfo == nil && uri.query == nil && uri.fragment == nil &&
         !String.contains?(base_url, ["{", "}"]) do
      {:ok, String.trim_trailing(base_url, "/")}
    else
      ProviderDispatch.unsupported(model, operation, "a full HTTP base URL is required")
    end
  end

  defp require_path(model, operation, execution, opts) do
    path =
      case operation do
        :evaluate -> opts[:evaluate_path] || Map.get(execution, :path)
        :transcription -> Map.get(execution, :path)
        _ -> opts[:rerank_path] || Map.get(execution, :path)
      end

    cond do
      is_binary(path) && byte_size(path) > 1 && String.starts_with?(path, "/") &&
        !String.starts_with?(path, "//") &&
          !String.contains?(path, ["?", "#", "{", "}", "..", "\\"]) ->
        {:ok, path}

      is_nil(path) ->
        ProviderDispatch.unsupported(model, operation, "the execution path is missing")

      true ->
        ProviderDispatch.unsupported(
          model,
          operation,
          "the execution path must be a plain absolute path"
        )
    end
  end

  defp credential(provider, auth, opts) do
    env_names = Map.get(auth, :env) || []

    api_key =
      opts[:api_key] ||
        Application.get_env(:req_llm, ReqLLM.Keys.config_key(provider)) ||
        Enum.find_value(env_names, fn name ->
          case System.get_env(name) do
            key when is_binary(key) and key != "" -> key
            _ -> nil
          end
        end)

    if is_binary(api_key) && api_key != "" do
      {:ok, api_key}
    else
      config_key = ReqLLM.Keys.config_key(provider)

      {:error,
       ReqLLM.Error.Invalid.Parameter.exception(
         parameter:
           "API key for #{provider} is missing; set :api_key, " <>
             "config :req_llm, #{config_key}, or one of #{inspect(env_names)}"
       )}
    end
  end

  defp resolve_model(%LLMDB.Model{} = model), do: {:ok, model}
  defp resolve_model(model_spec), do: ReqLLM.model(model_spec)
end

defmodule ReqLLM.Providers.TrustedRouter do
  @moduledoc """
  TrustedRouter provider using the OpenAI-compatible Chat Completions API.

  TrustedRouter exposes models from many vendors through `https://api.trustedrouter.com/v1`,
  so this provider reuses ReqLLM's OpenAI-compatible request, response, and streaming defaults.
  Model IDs use the `vendor/model` form, for example `deepseek/deepseek-v4-flash`.
  `GET https://api.trustedrouter.com/v1/models` lists the available models without a key.
  An ID that is not in LLMDB yet still works; ReqLLM logs an unverified-model warning.

  ## Configuration

      TRUSTEDROUTER_API_KEY=your-trustedrouter-api-key

  Create a key at https://trustedrouter.com/console/api-keys.

  ## Examples

      ReqLLM.generate_text("trustedrouter:deepseek/deepseek-v4-flash", "Hello!")

      ReqLLM.stream_text("trustedrouter:anthropic/claude-sonnet-5.5", "Tell me a story",
        max_tokens: 512
      )
  """

  use ReqLLM.Provider,
    id: :trustedrouter,
    default_base_url: "https://api.trustedrouter.com/v1",
    default_env_key: "TRUSTEDROUTER_API_KEY"

  alias ReqLLM.Provider.Defaults

  @provider_schema [
    provider: [type: :map, doc: "TrustedRouter routing preferences, including min_privacy."],
    session_id: [type: :string, doc: "TrustedRouter session identifier."],
    return_documents: [type: :boolean, doc: "Include the matched documents in rerank results."]
  ]
  @default_operations [:chat, :object, :embedding, :speech, :transcription]
  @supported_operations @default_operations ++ [:rerank]

  @impl ReqLLM.Provider
  def prepare_request(:transcription, model_spec, input, opts) do
    fields =
      opts
      |> Keyword.get(:provider_options, [])
      |> Enum.map(fn
        {:provider, preferences} when is_map(preferences) ->
          {:provider, Jason.encode!(preferences)}

        field ->
          field
      end)
      |> Keyword.put_new(:response_format, "json")

    Defaults.prepare_transcription_request(
      __MODULE__,
      model_spec,
      input,
      Keyword.put(opts, :provider_options, fields)
    )
  end

  def prepare_request(operation, model_spec, input, opts)
      when operation in @default_operations do
    Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  def prepare_request(:rerank, model_spec, %{query: query, documents: documents}, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, processed} <-
           ReqLLM.Provider.Options.process(
             __MODULE__,
             :rerank,
             model,
             Keyword.merge(opts, operation: :rerank, query: query, documents: documents)
           ) do
      request =
        Req.new(
          [
            url: "/rerank",
            method: :post,
            base_url: Keyword.get(processed, :base_url, default_base_url()),
            receive_timeout: Keyword.get(processed, :receive_timeout, 30_000)
          ] ++ Keyword.get(opts, :req_http_options, [])
        )
        |> Req.Request.register_options([
          :operation,
          :query,
          :documents,
          :top_n,
          :max_tokens_per_doc
        ])
        |> attach(model, processed)

      {:ok, request}
    end
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    unsupported_operation(operation)
  end

  @impl ReqLLM.Provider
  def build_body(%{options: %{operation: :rerank}} = request) do
    request.options
    |> Map.take([:model, :query, :documents, :top_n])
    |> add_options(request, [:provider, :session_id, :return_documents])
  end

  def build_body(request) do
    request
    |> Defaults.default_build_body()
    |> add_options(request, [:provider, :session_id])
  end

  @impl ReqLLM.Provider
  def encode_body(request), do: Defaults.encode_body_from_map(request, build_body(request))

  @impl ReqLLM.Provider
  def decode_response(
        {%{options: %{operation: :rerank}} = req, %Req.Response{status: 200} = resp}
      ) do
    {req, %{resp | body: ReqLLM.Provider.Utils.ensure_parsed_body(resp.body)}}
  end

  def decode_response(pair), do: Defaults.default_decode_response(pair)

  defp add_options(body, request, keys) do
    options = Map.new(request.options[:provider_options] || [])
    Map.merge(body, Map.take(options, keys))
  end

  defp unsupported_operation(operation) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(__MODULE__)}. Supported operations: #{inspect(@supported_operations)}"
     )}
  end
end

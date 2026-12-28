defmodule ReqLLM.Providers.TrustedRouter do
  @moduledoc """
  TrustedRouter provider for chat, structured output, embeddings, audio, reranking,
  images, video jobs and decisions. See the [provider guide](trustedrouter.html).

  TrustedRouter exposes models from many vendors through `https://api.trustedrouter.com/v1`,
  so this provider reuses ReqLLM's OpenAI-compatible request, response, and streaming defaults.
  Model IDs use the `vendor/model` form, for example `deepseek/deepseek-v4-flash`.
  `GET https://api.trustedrouter.com/v1/models` lists the available models without a key.
  Chat accepts unverified IDs. Video and evaluation require model metadata.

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

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Evaluation.{Codec, Execution}
  alias ReqLLM.Provider.{Defaults, Options, Utils}
  alias ReqLLM.Providers.TrustedRouter.Media

  @provider_schema [
    provider: [type: :map, doc: "TrustedRouter routing preferences, including min_privacy."],
    session_id: [type: :string, doc: "TrustedRouter session identifier."],
    tags: [type: {:map, :string, :string}, doc: "Cost allocation tags for chat and embeddings."],
    deidentify: [type: :boolean, doc: "Mask personal information for text requests (extra fee)."],
    reasoning: [type: :map, doc: "Reasoning settings for compatible models."],
    resolution: [type: :string, doc: "Image or video resolution supported by the route."],
    input_references: [type: {:list, :string}, doc: "Image reference URLs."],
    generate_audio: [type: :boolean, doc: "Generate audio with the video."],
    video_seed: [type: :non_neg_integer, doc: "Seed for supported video routes."],
    return_documents: [type: :boolean, doc: "Include the matched documents in rerank results."]
  ]
  @default_operations [:chat, :object, :embedding, :speech, :transcription]
  @supported_operations @default_operations ++ [:rerank, :image, :video, :video_query, :evaluate]

  @impl ReqLLM.Provider
  def evaluation_protocols, do: ["openrouter_decisions"]

  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, input, opts) do
    if operation not in [:chat, :object] and
         (opts[:deidentify] || opts[:provider_options][:deidentify]) do
      {:error, Parameter.exception(parameter: "TrustedRouter deidentify requires chat or object")}
    else
      prepare(operation, model_spec, input, opts)
    end
  end

  defp prepare(:speech, model_spec, input, opts) do
    with {:ok, request} <- Defaults.prepare_speech_request(__MODULE__, model_spec, input, opts) do
      {:ok, Req.Request.append_response_steps(request, trustedrouter_cost: &speech_cost/1)}
    end
  end

  defp prepare(:transcription, model_spec, input, opts) do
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

  defp prepare(operation, model_spec, input, opts)
       when operation in @default_operations do
    Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  defp prepare(:evaluate, model_spec, %{state: state, questions: questions}, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, endpoint} <- Execution.endpoint(model, default_base_url(), opts) do
      body = %{
        model: model.execution.evaluate.provider_model_id,
        state: state,
        questions: Codec.normalize_questions(questions)
      }

      preferences =
        Map.take(Map.new(opts[:provider_options] || []), [
          :provider,
          :reasoning,
          :reasoning_effort,
          :max_tokens,
          :images
        ])

      url = Execution.url(endpoint.base_url, endpoint.path)
      request(model, :evaluate, url, Map.merge(body, preferences), opts)
    end
  end

  defp prepare(operation, model_spec, input, opts) when operation in [:image, :video] do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, processed} <- Options.process(__MODULE__, operation, model, opts),
         {:ok, path, body, context} <- Media.encode(operation, input, processed, opts) do
      url = Execution.url(processed[:base_url] || default_base_url(), path)
      body = Map.put(body, :model, model.provider_model_id || model.id)
      request(model, operation, url, body, Keyword.put(processed, :context, context))
    end
  end

  defp prepare(:video_query, model_spec, id, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec) do
      if Media.valid_id?(id) do
        url = Execution.url(opts[:base_url] || default_base_url(), "/videos/" <> id)
        request(model, :video_query, url, nil, opts)
      else
        {:error, Parameter.exception(parameter: "Invalid TrustedRouter video job ID")}
      end
    end
  end

  defp prepare(:rerank, model_spec, %{query: query, documents: documents}, opts) do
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

  defp prepare(operation, _model_spec, _input, _opts) do
    unsupported_operation(operation)
  end

  defp request(model, operation, url, body, opts) do
    timeout = opts[:receive_timeout] || 120_000
    http = Defaults.merge_finch_options(opts[:req_http_options] || [], pool_timeout: timeout)
    payload = if body, do: [method: :post, json: body], else: [method: :get]

    req =
      Req.new([url: url, receive_timeout: timeout] ++ payload ++ http)
      |> Req.Request.register_options([:operation, :context, :model])
      |> Req.Request.merge_options(operation: operation, context: opts[:context], model: model.id)
      |> Req.Request.put_header("authorization", "Bearer " <> ReqLLM.Keys.get!(model, opts))
      |> ReqLLM.Step.Retry.attach(opts)
      |> ReqLLM.Step.Error.attach()
      |> Req.Request.append_response_steps(llm_decode_response: &decode_response/1)
      |> ReqLLM.Step.Usage.attach(model)
      |> ReqLLM.Step.Telemetry.attach(model, Keyword.put(opts, :operation, operation))
      |> ReqLLM.Step.Fixture.maybe_attach(model, opts)

    case operation do
      :evaluate ->
        {:ok, Req.Request.merge_options(req, retry: &retry_decision?/2)}

      :video_query ->
        {:ok, req}

      _ ->
        key = Base.url_encode64(:crypto.strong_rand_bytes(18))
        {:ok, Req.Request.put_new_header(req, "idempotency-key", key)}
    end
  rescue
    error in Parameter -> {:error, error}
  end

  defp retry_decision?(req, %Req.Response{} = resp) do
    "false" not in Req.Response.get_header(resp, "x-should-retry") and
      ReqLLM.Step.Retry.should_retry?(req, resp)
  end

  defp retry_decision?(req, error), do: ReqLLM.Step.Retry.should_retry?(req, error)

  @impl ReqLLM.Provider
  def build_body(%{options: %{operation: :rerank}} = request) do
    request.options
    |> Map.take([:model, :query, :documents, :top_n])
    |> add_options(request, [:provider, :session_id, :return_documents])
  end

  def build_body(request) do
    keys =
      if request.options[:operation] == :embedding,
        do: [:provider, :session_id, :tags],
        else: [:provider, :session_id, :tags, :deidentify, :reasoning]

    request
    |> Defaults.default_build_body()
    |> ReqLLM.Providers.OpenAI.AdapterHelpers.translate_tool_choice_format()
    |> add_options(request, keys)
    |> add_reasoning_effort(request.options)
  end

  defp add_reasoning_effort(body, %{operation: :embedding}), do: body

  defp add_reasoning_effort(body, %{reasoning_effort: effort})
       when effort not in [nil, :default] and not is_map_key(body, :reasoning) do
    Map.put(body, :reasoning_effort, effort)
  end

  defp add_reasoning_effort(body, _options), do: body

  @impl ReqLLM.Provider
  def encode_body(request), do: Defaults.encode_body_from_map(request, build_body(request))

  @impl ReqLLM.Provider
  def decode_response({req, %Req.Response{status: status} = resp}) when status in 200..299 do
    body = Utils.ensure_parsed_body(resp.body)

    case req.options[:operation] do
      :rerank ->
        {req, %{resp | body: report_cost(body)}}

      :evaluate ->
        decode_decision(req, resp, body)

      nil when is_map_key(body, "answers") ->
        decode_decision(req, resp, body)

      op when op in [:image, :video, :video_query] ->
        Media.decode(req, resp, body)

      _ ->
        body =
          case Req.Response.get_header(resp, "x-inference-receipt") do
            [receipt] when is_map(body) -> Map.put(body, "inference_receipt", receipt)
            _ -> body
          end

        Defaults.default_decode_response({req, %{resp | body: report_cost(body)}})
    end
  end

  def decode_response(pair), do: Defaults.default_decode_response(pair)

  defp decode_decision(req, resp, body) do
    case Codec.decode_response(body, :trustedrouter) do
      {:ok, result} ->
        usage = body["usage"]

        counts =
          case usage do
            %{"inputTokens" => input, "outputTokens" => output} ->
              ReqLLM.Usage.normalize(%{input: input, output: output})

            _ ->
              result.usage
          end

        {req, %{resp | body: %{result | usage: counts}}}

      :error ->
        {req,
         ReqLLM.Error.API.Response.exception(
           reason: "Invalid TrustedRouter decision response",
           status: resp.status,
           response_body: body
         )}
    end
  end

  @impl ReqLLM.Provider
  def decode_stream_event(%{data: data} = event, model) when is_map(data) do
    chunks = Defaults.default_decode_stream_event(%{event | data: report_cost(data)}, model)

    meta =
      data
      |> Map.take(["trustedrouter", "inference_receipt", "upstream_attestation"])
      |> add_stream_route(data)

    if map_size(meta) == 0,
      do: chunks,
      else: [ReqLLM.StreamChunk.meta(%{provider_meta: meta}) | chunks]
  end

  def decode_stream_event(event, model), do: Defaults.default_decode_stream_event(event, model)

  defp add_stream_route(meta, %{
         "usage" => %{"provider_usage" => %{"selected_provider" => _} = usage}
       }) do
    route =
      Map.take(
        usage,
        ~w(selected_provider selected_model selected_endpoint fallback_attempt_count fallback_candidate_count upstream_attempt_count)
      )

    Map.put_new(meta, "trustedrouter", %{"routing" => route})
  end

  defp add_stream_route(meta, _data), do: meta

  defp report_cost(%{"usage" => usage} = body) when is_map(usage) do
    case usage["total_cost_microdollars"] || usage["cost_microdollars"] do
      amount when is_integer(amount) and amount >= 0 ->
        %{body | "usage" => Map.put_new(usage, "cost", amount / 1_000_000)}

      _ ->
        body
    end
  end

  defp report_cost(body), do: body

  defp speech_cost({req, resp} = pair) do
    with :speech <- req.options[:operation],
         200 <- resp.status,
         [value] <- Req.Response.get_header(resp, "x-usage-cost"),
         {cost, ""} when cost >= 0 <- Float.parse(value) do
      usage = %{"usage" => %{"cost" => cost}}
      {req, priced} = ReqLLM.Step.Usage.handle({req, %{resp | body: usage}})
      {req, %{priced | body: resp.body}}
    else
      _ -> pair
    end
  end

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

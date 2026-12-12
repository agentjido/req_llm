defmodule ReqLLM.Providers.Google.RequestPreparation do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [extract_custom_headers: 1]
  import ReqLLM.Providers.Google.ModelSupport, only: [imagen_model_id?: 1]

  import ReqLLM.Providers.Google.Options,
    only: [
      effective_base_url: 1,
      reject_interactions_for_operation: 2,
      reject_object_tools_before_gemini_3: 2,
      resolve_api_version: 1,
      use_header_auth?: 1,
      validate_no_prefill: 2,
      validate_version_feature_compat: 1
    ]

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Error.Invalid.Provider, as: InvalidProvider
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.Google
  alias ReqLLM.Providers.Google.InteractionsAPI
  alias ReqLLM.Providers.Google.RequestEncoder

  @transport_option_keys [
    :total_timeout,
    :max_retries,
    :retry_statuses,
    :retry,
    :retry_delay,
    :on_retry,
    :pool_timeout,
    :request_timeout,
    :pool_strategy,
    :receive_timeout,
    :telemetry_context
  ]

  @hook_keys [:before_attempt, :on_finch_request, :post_decode]

  @spec prepare_request(atom(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_request(:chat, model_spec, prompt, opts) do
    with {:ok, mode} <- InteractionsAPI.resolve_mode(opts),
         :ok <- InteractionsAPI.validate_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts) do
      case mode do
        :interactions ->
          prepare_interactions_request(:chat, model, context, opts)

        :generate_content ->
          prepare_generate_content_chat(model, context, opts)
      end
    end
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    with {:ok, mode} <- InteractionsAPI.resolve_mode(opts),
         :ok <- InteractionsAPI.validate_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         :ok <- reject_object_tools_before_gemini_3(model, opts) do
      case mode do
        :interactions ->
          with {:ok, context} <- ReqLLM.Context.normalize(prompt, opts) do
            prepare_interactions_request(:object, model, context, opts)
          end

        :generate_content ->
          prepare_generate_content_object(model, prompt, opts)
      end
    end
  end

  def prepare_request(:embedding, model_spec, text, opts) do
    opts_normalized =
      case Keyword.pop(opts, :dimensions) do
        {nil, rest} ->
          rest

        {dimensions_value, rest} ->
          provider_options = Keyword.get(rest, :provider_options, [])
          updated_provider_options = Keyword.put(provider_options, :dimensions, dimensions_value)
          Keyword.put(rest, :provider_options, updated_provider_options)
      end

    with :ok <- reject_interactions_for_operation(:embedding, opts_normalized),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         opts_with_text = Keyword.merge(opts_normalized, text: text, operation: :embedding),
         {:ok, processed_opts0} <-
           Options.process(Google, :embedding, model, opts_with_text),
         :ok <- validate_version_feature_compat(processed_opts0) do
      base_url = effective_base_url(processed_opts0)
      processed_opts = Keyword.put(processed_opts0, :base_url, base_url)
      endpoint = if is_list(text), do: ":batchEmbedContents", else: ":embedContent"
      body = RequestEncoder.build_body(:embedding, model, text, processed_opts)
      default_timeout = Application.get_env(:req_llm, :receive_timeout, 30_000)

      {:ok,
       build_google_request(
         :embedding,
         model,
         endpoint,
         body,
         processed_opts,
         default_timeout,
         %{text: text}
       )}
    end
  end

  def prepare_request(:image, model_spec, prompt, opts) do
    with :ok <- reject_interactions_for_operation(:image, opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         :ok <- validate_image_n(model, opts),
         {:ok, context} <- image_context(prompt, opts),
         opts_with_context = Keyword.put(opts, :context, context),
         {:ok, processed_opts0} <- Options.process(Google, :image, model, opts_with_context),
         :ok <- validate_version_feature_compat(processed_opts0) do
      base_url = effective_base_url(processed_opts0)

      processed_opts =
        processed_opts0
        |> Keyword.put(:base_url, base_url)
        |> Keyword.put(:image_n_provided, Keyword.has_key?(opts, :n))

      endpoint = google_image_endpoint(model)
      body = RequestEncoder.build_body(:image, model, context, processed_opts)
      default_timeout = Application.get_env(:req_llm, :image_receive_timeout, 120_000)

      {:ok,
       build_google_request(
         :image,
         model,
         endpoint,
         body,
         processed_opts,
         default_timeout,
         %{context: context}
       )}
    end
  end

  def prepare_request(:evaluate, model_spec, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider_model(model),
         {:ok, opts} <- Options.normalize_flat_provider_options(Google, opts),
         {:ok, endpoint} <-
           ReqLLM.Evaluation.Execution.endpoint(model, Google.base_url(), opts),
         :ok <- validate_decisions_protocol(model, opts),
         {:ok, api_key, _source} <- ReqLLM.Keys.get(model, opts),
         contract = Map.merge(model.execution.evaluate, endpoint),
         {:ok, request} <-
           ReqLLM.Evaluation.Protocol.prepare_request(
             model,
             input,
             opts,
             contract,
             {"x-goog-api-key", api_key}
           ) do
      request =
        if use_header_auth?(opts) do
          request
        else
          request
          |> Request.delete_header("x-goog-api-key")
          |> Map.update!(:params, fn params -> (params || []) ++ [key: api_key] end)
        end

      {:ok, request}
    else
      {:error, message} when is_binary(message) ->
        {:error, Parameter.exception(parameter: message)}

      {:error, _} = error ->
        error
    end
  end

  def prepare_request(operation, model_spec, input, opts) do
    ReqLLM.Provider.Defaults.prepare_request(Google, operation, model_spec, input, opts)
  end

  defp prepare_interactions_request(:chat, model, context, opts) do
    opts_with_context = prepare_process_opts(opts, context, :chat)

    with {:ok, processed_opts} <- Options.process(Google, :chat, model, opts_with_context) do
      InteractionsAPI.prepare_request(:chat, model, context, opts, processed_opts)
    end
  end

  defp prepare_interactions_request(:object, model, context, opts) do
    opts_with_context = prepare_process_opts(opts, context, :object)

    with {:ok, processed_opts} <- Options.process(Google, :object, model, opts_with_context) do
      InteractionsAPI.prepare_request(:object, model, context, opts, processed_opts)
    end
  end

  defp prepare_generate_content_chat(model, context, opts) do
    with :ok <- validate_no_prefill(model, context),
         opts_with_context = prepare_process_opts(opts, context, :chat),
         {:ok, processed_opts0} <- Options.process(Google, :chat, model, opts_with_context),
         :ok <- validate_version_feature_compat(processed_opts0) do
      base_url = effective_base_url(processed_opts0)
      processed_opts = Keyword.put(processed_opts0, :base_url, base_url)
      build_generation_request(:chat, model, context, processed_opts)
    end
  end

  defp prepare_generate_content_object(model, prompt, opts) do
    with :ok <- reject_object_tools_before_gemini_3(model, opts),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         :ok <- validate_no_prefill(model, context) do
      opts_with_tokens =
        opts
        |> Options.put_model_max_tokens_default(model, fallback: 4096)
        |> enforce_object_min_tokens()

      opts_with_context = prepare_process_opts(opts_with_tokens, context, :object)

      with {:ok, processed_opts0} <- Options.process(Google, :object, model, opts_with_context),
           :ok <- validate_version_feature_compat(processed_opts0) do
        base_url = effective_base_url(processed_opts0)
        processed_opts = Keyword.put(processed_opts0, :base_url, base_url)
        build_generation_request(:object, model, context, processed_opts)
      end
    end
  end

  defp build_generation_request(operation, model, context, processed_opts) do
    stream? = Keyword.get(processed_opts, :stream, false) == true
    endpoint = if stream?, do: ":streamGenerateContent", else: ":generateContent"
    body = RequestEncoder.build_body(operation, model, context, processed_opts)
    default_timeout = default_generation_timeout(body, stream?)

    {:ok,
     build_google_request(
       operation,
       model,
       endpoint,
       body,
       processed_opts,
       default_timeout,
       %{context: context, stream: stream?}
     )}
  end

  defp build_google_request(
         operation,
         model,
         endpoint,
         body,
         processed_opts,
         default_timeout,
         extra_private
       ) do
    stream? = Keyword.get(processed_opts, :stream, false) == true
    api_key = ReqLLM.Keys.get!(model, processed_opts)
    header_auth? = use_header_auth?(processed_opts)
    http_options = extract_http_options(processed_opts)

    auth_params = if header_auth?, do: [], else: [key: api_key]
    params = if stream?, do: [alt: "sse"] ++ auth_params, else: auth_params

    headers =
      [{"content-type", "application/json"}]
      |> maybe_put_auth_header(header_auth?, api_key)
      |> maybe_append_accept_sse(stream?)
      |> Kernel.++(extract_custom_headers(http_options))

    request_options =
      build_transport_options(processed_opts, http_options, default_timeout)
      |> Map.put(:json, body)

    private =
      %{
        model: model,
        req_llm_model: model,
        operation: operation,
        options: processed_opts,
        provider_mod: Google,
        google_api_type: :generate_content,
        telemetry_original_opts: Keyword.get(processed_opts, :telemetry_original_opts),
        req_llm_pricing_context: Keyword.get(processed_opts, :pricing_context),
        fixture: Keyword.get(processed_opts, :fixture)
      }
      |> Map.merge(extra_private)

    Request.new(
      method: :post,
      base_url: processed_opts[:base_url],
      url: "/models/#{model.id}#{endpoint}",
      params: params,
      headers: headers,
      before_attempt: Map.get(http_options, :before_attempt),
      on_finch_request:
        Keyword.get(processed_opts, :on_finch_request) ||
          Map.get(http_options, :on_finch_request),
      post_decode: Map.get(http_options, :post_decode),
      options: request_options,
      private: private
    )
  end

  defp prepare_process_opts(opts, context, operation) do
    base =
      if Keyword.get(opts, :stream) == true do
        opts |> Options.strip_stream_request_options() |> Keyword.delete(:finch_name)
      else
        opts
      end

    base
    |> Keyword.put(:context, context)
    |> Keyword.put(:operation, operation)
  end

  defp enforce_object_min_tokens(opts) do
    case Keyword.get(opts, :max_tokens) do
      tokens when is_integer(tokens) and tokens < 200 -> Keyword.put(opts, :max_tokens, 200)
      _tokens -> opts
    end
  end

  defp validate_provider_model(%LLMDB.Model{provider: provider}) do
    if provider == Google.provider_id() do
      :ok
    else
      {:error, InvalidProvider.exception(provider: provider)}
    end
  end

  defp validate_decisions_protocol(model, opts) do
    if model.execution.evaluate.wire_protocol == "google_decisions" and
         resolve_api_version(opts) in [nil, "v1beta"] do
      :ok
    else
      {:error,
       Parameter.exception(
         parameter: "Gemini evaluation requires the google_decisions protocol and v1beta API"
       )}
    end
  end

  defp image_context(prompt, opts) do
    case Keyword.get(opts, :context) do
      %ReqLLM.Context{} = context -> {:ok, context}
      _ -> ReqLLM.Context.normalize(prompt, opts)
    end
  end

  defp validate_image_n(%LLMDB.Model{} = model, opts) do
    if Keyword.has_key?(opts, :n) and image_n_forbidden?(model) do
      {:error,
       Parameter.exception(
         parameter:
           "n is not supported for gemini-2.5-flash-image or gemini-3-pro-image-preview; specify the image count in the prompt"
       )}
    else
      :ok
    end
  end

  defp image_n_forbidden?(%LLMDB.Model{provider: :google, id: id}) do
    id in ["gemini-2.5-flash-image", "gemini-3-pro-image-preview"]
  end

  defp image_n_forbidden?(_), do: false

  defp google_image_endpoint(%LLMDB.Model{id: id}) do
    if imagen_model_id?(id), do: ":predict", else: ":generateContent"
  end

  defp extract_http_options(opts) do
    opts
    |> Keyword.get(:http_options, [])
    |> Map.new()
  end

  defp build_transport_options(opts, http_options, default_timeout) do
    top_level = opts |> Keyword.take(@transport_option_keys) |> Map.new()
    cleaned_http = Map.drop(http_options, [:headers | @hook_keys])

    %{receive_timeout: default_timeout}
    |> Map.merge(top_level)
    |> Map.merge(cleaned_http)
  end

  defp default_generation_timeout(_body, false) do
    Application.get_env(:req_llm, :receive_timeout, 30_000)
  end

  defp default_generation_timeout(body, true) do
    if thinking_enabled?(body) do
      Application.get_env(:req_llm, :thinking_timeout, 300_000)
    else
      Application.get_env(
        :req_llm,
        :stream_receive_timeout,
        Application.get_env(:req_llm, :receive_timeout, 30_000)
      )
    end
  end

  defp thinking_enabled?(%{generationConfig: %{thinkingConfig: _}}), do: true
  defp thinking_enabled?(%{"generationConfig" => %{"thinkingConfig" => _}}), do: true
  defp thinking_enabled?(_body), do: false

  defp maybe_put_auth_header(headers, true, api_key),
    do: headers ++ [{"x-goog-api-key", api_key}]

  defp maybe_put_auth_header(headers, false, _api_key), do: headers

  defp maybe_append_accept_sse(headers, false), do: headers
  defp maybe_append_accept_sse(headers, true), do: headers ++ [{"accept", "text/event-stream"}]
end

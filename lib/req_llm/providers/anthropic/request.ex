defmodule ReqLLM.Providers.Anthropic.Request do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [extract_custom_headers: 1]

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Error.Invalid.Provider, as: InvalidProvider
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.Headers
  alias ReqLLM.Providers.Anthropic.RequestBody
  alias ReqLLM.Providers.Anthropic.Shared
  alias ReqLLM.Providers.Anthropic.StructuredOutput
  alias ReqLLM.Providers.Anthropic.Subscription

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
    with {:ok, model} <- resolve_model(model_spec),
         :ok <- validate_provider(model),
         :ok <- validate_http_options(opts),
         {:ok, context} <- normalize_context(prompt, opts),
         operation = Keyword.get(opts, :operation, :chat),
         stream? = Keyword.get(opts, :stream, false) == true,
         {:ok, plan} <-
           ReqLLM.RequestPlan.declared_fast_plan(model, operation, Anthropic, context, opts),
         process_input = prepare_options_input(opts, context, operation, stream?),
         {:ok, processed_opts} <- Options.process(Anthropic, :chat, model, process_input) do
      {:ok,
       build_chat_http_request(model, operation, context, stream?, plan, opts, processed_opts)}
    end
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    with {:ok, model} <- resolve_model(model_spec),
         :ok <- validate_provider(model),
         :ok <- validate_http_options(opts),
         :ok <- StructuredOutput.validate_object_context(prompt) do
      compiled_schema = Keyword.fetch!(opts, :compiled_schema)

      case StructuredOutput.determine_output_mode(model, opts) do
        :json_schema ->
          StructuredOutput.prepare_json_schema_request(model, prompt, compiled_schema, opts)

        :tool_strict ->
          StructuredOutput.prepare_strict_tool_request(model, prompt, compiled_schema, opts)
      end
    end
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    supported = [:chat, :object]

    {:error,
     Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(Anthropic)}. " <>
           "Supported operations: #{inspect(supported)}"
     )}
  end

  defp build_chat_http_request(
         model,
         operation,
         context,
         stream?,
         plan,
         raw_opts,
         processed_opts
       ) do
    credential = Headers.resolve_credential(model, processed_opts)
    http_options = processed_opts |> Keyword.get(:http_options, []) |> Map.new()

    applied_context =
      ReqLLM.ToolCallIdCompat.apply_context(
        Anthropic,
        operation,
        model,
        context,
        processed_opts
      )

    body_opts =
      processed_opts
      |> Keyword.put(:stream, stream?)
      |> Keyword.put(:credential, credential)

    body = RequestBody.build_body(operation, model, applied_context, body_opts)
    effective_base_url = Options.effective_base_url(Anthropic, model, processed_opts)
    default_timeout = default_receive_timeout(processed_opts, stream?)

    request_options =
      raw_opts
      |> Keyword.merge(processed_opts)
      |> build_transport_options(http_options, default_timeout)
      |> Map.put(:json, body)
      |> Map.put(:model, Shared.get_api_model_id(model))
      |> Map.put(:operation, operation)
      |> Map.put(:stream, stream?)

    base_headers =
      [
        {"content-type", "application/json"},
        {"anthropic-version", Headers.get_anthropic_version(processed_opts)}
      ]
      |> maybe_append_accept_sse(stream?)

    beta_opts =
      processed_opts
      |> Keyword.put(:context, applied_context)
      |> preserve_top_level_beta(raw_opts)

    custom_headers = extract_custom_headers(http_options)

    private = %{
      model: model,
      req_llm_model: model,
      operation: operation,
      context: applied_context,
      stream: stream?,
      options: processed_opts,
      provider_mod: Anthropic,
      req_llm_request_plan: request_plan_metadata(plan),
      req_llm_claude_subscription?: Subscription.claude_subscription?(credential, processed_opts),
      telemetry_original_opts: Keyword.get(processed_opts, :telemetry_original_opts),
      req_llm_pricing_context: Keyword.get(processed_opts, :pricing_context),
      fixture: Keyword.get(processed_opts, :fixture)
    }

    on_finch =
      Keyword.get(processed_opts, :on_finch_request) || Map.get(http_options, :on_finch_request)

    Request.new(
      method: :post,
      base_url: effective_base_url,
      url: request_path(plan),
      headers: base_headers,
      before_attempt: Map.get(http_options, :before_attempt),
      on_finch_request: on_finch,
      post_decode: Map.get(http_options, :post_decode),
      options: request_options,
      private: private
    )
    |> Headers.put_auth_headers(credential)
    |> Subscription.put_subscription_headers(credential, processed_opts)
    |> Subscription.put_subscription_beta_param(credential, processed_opts)
    |> Headers.put_beta_header(beta_opts, credential)
    |> Request.put_headers(custom_headers)
  end

  defp preserve_top_level_beta(beta_opts, raw_opts) do
    case Keyword.fetch(raw_opts, :anthropic_beta) do
      {:ok, value} when not is_nil(value) -> Keyword.put(beta_opts, :anthropic_beta, value)
      _other -> beta_opts
    end
  end

  defp prepare_options_input(opts, context, operation, true) do
    opts
    |> Options.strip_stream_request_options()
    |> Keyword.merge(context: context, operation: operation, stream: true)
  end

  defp prepare_options_input(opts, context, _operation, false) do
    Keyword.put(opts, :context, context)
  end

  defp validate_http_options(opts) when is_list(opts) do
    if Keyword.has_key?(opts, :req_http_options) do
      {:error,
       Parameter.exception(
         parameter: ":req_http_options was removed in ReqLLM 2.0; pass :http_options instead"
       )}
    else
      :ok
    end
  end

  defp validate_http_options(_opts), do: :ok

  defp validate_provider(%LLMDB.Model{provider: :anthropic}), do: :ok

  defp validate_provider(%LLMDB.Model{provider: provider}),
    do: {:error, InvalidProvider.exception(provider: provider)}

  defp default_receive_timeout(opts, stream?) do
    if Keyword.has_key?(opts, :thinking) do
      Application.get_env(:req_llm, :thinking_timeout, 300_000)
    else
      if stream? do
        Application.get_env(
          :req_llm,
          :stream_receive_timeout,
          Application.get_env(:req_llm, :receive_timeout, 120_000)
        )
      else
        Application.get_env(:req_llm, :receive_timeout, 120_000)
      end
    end
  end

  defp build_transport_options(opts, http_options, default_timeout) do
    top_level = opts |> Keyword.take(@transport_option_keys) |> Map.new()
    cleaned_http = Map.drop(http_options, [:headers | @hook_keys])

    %{receive_timeout: default_timeout}
    |> Map.merge(top_level)
    |> Map.merge(cleaned_http)
  end

  defp maybe_append_accept_sse(headers, false), do: headers
  defp maybe_append_accept_sse(headers, true), do: headers ++ [{"accept", "text/event-stream"}]

  defp resolve_model(%LLMDB.Model{provider: provider, id: id} = model)
       when is_atom(provider) and not is_nil(provider) and is_binary(id) and id != "" do
    {:ok, model}
  end

  defp resolve_model(model_spec), do: ReqLLM.model(model_spec)

  defp normalize_context(%ReqLLM.Context{} = context, opts) do
    if context_needs_normalization?(context, opts) do
      ReqLLM.Context.normalize(context, opts)
    else
      {:ok, context}
    end
  end

  defp normalize_context(prompt, opts), do: ReqLLM.Context.normalize(prompt, opts)

  defp context_needs_normalization?(%ReqLLM.Context{} = context, opts) do
    needs_system? =
      is_binary(Keyword.get(opts, :system_prompt)) and
        not Enum.any?(context.messages, &(&1.role == :system))

    opts_tools = Keyword.get(opts, :tools)
    needs_tools? = is_list(opts_tools) and opts_tools != [] and context.tools != opts_tools

    needs_system? or needs_tools?
  end

  defp request_plan_metadata(plan) do
    Map.take(plan, [
      :operation,
      :provider,
      :surface,
      :transport,
      :provider_module,
      :api_module,
      :warnings
    ])
  end

  defp request_path(%{
         surface: :anthropic_messages,
         api_module: ReqLLM.Providers.Anthropic
       }),
       do: "/v1/messages"

  defp request_path(%{provider: provider}) do
    raise InvalidProvider.exception(provider: provider)
  end
end

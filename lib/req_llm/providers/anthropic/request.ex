defmodule ReqLLM.Providers.Anthropic.Request do
  @moduledoc false

  import ReqLLM.Provider.Defaults.RequestPreparation, only: [normalize_context: 2]
  import ReqLLM.Provider.Utils, only: [extract_custom_headers: 1]

  alias ReqLLM.Error.Invalid.Provider, as: InvalidProvider
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Provider.HTTPRequest, as: ProviderRequest
  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Providers.Anthropic.Headers
  alias ReqLLM.Providers.Anthropic.RequestBody
  alias ReqLLM.Providers.Anthropic.Shared
  alias ReqLLM.Providers.Anthropic.StructuredOutput
  alias ReqLLM.Providers.Anthropic.Subscription

  @spec prepare_request(atom(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_request(kind, model_spec, prompt, opts) when kind in [:chat, :object] do
    with {:ok, model} <- resolve_model(model_spec),
         :ok <- validate_provider(model),
         operation = Keyword.get(opts, :operation, kind),
         {:ok, plan} <- ReqLLM.RequestPlan.declared(model, operation, Anthropic, prompt, opts) do
      prepare_generation(plan, prompt, kind)
    end
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    ReqLLM.Provider.Defaults.RequestPreparation.unsupported_operation(Anthropic, operation, [
      :chat,
      :object
    ])
  end

  @doc false
  def prepare_planned_request(plan, prompt) do
    with :ok <- validate_provider(plan.model) do
      prepare_generation(plan, prompt, plan.operation)
    end
  end

  defp prepare_generation(%{model: model, options: opts} = plan, prompt, :chat) do
    operation = plan.operation
    stream? = plan.mode == :stream

    with {:ok, context} <- normalize_context(prompt, opts),
         process_input = Options.prepare_input(opts, context, operation, stream?),
         {:ok, processed_opts} <- Options.process_plan(plan, :chat, process_input) do
      {:ok,
       build_chat_http_request(model, operation, context, stream?, plan, opts, processed_opts)}
    end
  end

  defp prepare_generation(%{model: model, options: opts} = plan, prompt, :object) do
    with :ok <- StructuredOutput.validate_object_context(prompt),
         {:ok, opts} <- Options.normalize_flat_provider_options(Anthropic, opts),
         {:ok, opts} <-
           StructuredOutput.object_options(model, Keyword.fetch!(opts, :compiled_schema), opts) do
      prepare_generation(Options.object_plan(plan, opts), prompt, :chat)
    end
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
    http_options = ProviderRequest.extract_http_options(processed_opts)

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

    beta_opts =
      processed_opts
      |> Keyword.put(:context, applied_context)
      |> preserve_top_level_beta(raw_opts)

    custom_headers = extract_custom_headers(http_options)

    private =
      ProviderRequest.base_private(Anthropic, model, operation, processed_opts, %{
        context: applied_context,
        stream: stream?,
        req_llm_request_plan: ReqLLM.RequestPlan.metadata(plan),
        req_llm_claude_subscription?:
          Subscription.claude_subscription?(credential, processed_opts)
      })

    ProviderRequest.build(
      opts: processed_opts,
      transport_opts: Keyword.merge(raw_opts, processed_opts),
      http_options: http_options,
      base_url: effective_base_url,
      url: request_path(plan),
      default_timeout: default_timeout,
      stream: stream?,
      headers: [
        {"content-type", "application/json"},
        {"anthropic-version", Headers.get_anthropic_version(processed_opts)}
      ],
      append_custom_headers: false,
      request_options: %{
        json: body,
        model: Shared.get_api_model_id(model),
        operation: operation,
        stream: stream?
      },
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

  defp validate_provider(%LLMDB.Model{provider: :anthropic}), do: :ok

  defp validate_provider(%LLMDB.Model{provider: provider}),
    do: {:error, InvalidProvider.exception(provider: provider)}

  defp default_receive_timeout(opts, stream?) do
    if Keyword.has_key?(opts, :thinking) do
      Application.get_env(:req_llm, :thinking_timeout, 300_000)
    else
      if stream? do
        ProviderRequest.stream_receive_timeout(120_000)
      else
        Application.get_env(:req_llm, :receive_timeout, 120_000)
      end
    end
  end

  defp resolve_model(%LLMDB.Model{provider: provider, id: id} = model)
       when is_atom(provider) and not is_nil(provider) and is_binary(id) and id != "" do
    {:ok, model}
  end

  defp resolve_model(model_spec), do: ReqLLM.model(model_spec)

  defp request_path(%{
         surface: :anthropic_messages,
         api_module: ReqLLM.Providers.Anthropic
       }),
       do: "/v1/messages"

  defp request_path(%{provider: provider}) do
    raise InvalidProvider.exception(provider: provider)
  end
end

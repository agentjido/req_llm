defmodule ReqLLM.Provider.Defaults.Attach do
  @moduledoc false

  @spec filter_req_opts(keyword()) :: keyword()
  def filter_req_opts(opts) do
    internal_keys = [
      :api_key,
      :on_unsupported,
      :context,
      :text,
      :operation,
      :receive_timeout,
      :total_timeout,
      :stream_idle_timeout,
      :max_retries,
      :retry_statuses,
      :cache,
      :cache_key,
      :cache_ttl,
      :cache_options,
      :pricing_context,
      :req_http_options,
      :telemetry
    ]

    Keyword.drop(opts, internal_keys)
  end

  @spec default_attach(module(), Req.Request.t(), term(), keyword()) :: Req.Request.t()
  def default_attach(provider_mod, %Req.Request{} = request, model_input, user_opts) do
    {:ok, %LLMDB.Model{} = model} = ReqLLM.model(model_input)

    if model.provider != provider_mod.provider_id() do
      raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
    end

    {api_key, extra_option_keys} =
      fetch_api_key_and_extra_options(provider_mod, model_input, user_opts)

    attach_with_api_key(provider_mod, request, model, user_opts, api_key, extra_option_keys)
  end

  @spec attach_with_api_key(module(), Req.Request.t(), LLMDB.Model.t(), keyword(), binary(), [
          atom()
        ]) ::
          Req.Request.t()
  def attach_with_api_key(provider_mod, request, model, user_opts, api_key, extra_option_keys) do
    request
    |> Req.Request.put_header("content-type", "application/json")
    |> Req.Request.put_header("authorization", "Bearer #{api_key}")
    |> Req.Request.register_options(extra_option_keys)
    |> Req.Request.merge_options(
      finch_option(request) ++
        [
          model: model.provider_model_id || model.id,
          auth: {:bearer, api_key}
        ] ++ user_opts
    )
    |> ReqLLM.Step.Retry.attach(user_opts)
    |> ReqLLM.Step.Error.attach()
    |> Req.Request.prepend_request_steps(llm_encode_body: &provider_mod.encode_body/1)
    |> Req.Request.append_response_steps(llm_decode_response: &provider_mod.decode_response/1)
    |> ReqLLM.Step.Usage.attach(model)
    |> ReqLLM.Step.Telemetry.attach(model, user_opts)
    |> ReqLLM.Step.Fixture.maybe_attach(model, user_opts)
  end

  @spec merge_finch_options(keyword(), keyword()) :: keyword()
  def merge_finch_options(request_options, defaults \\ []) do
    {finch, request_options} = Keyword.pop(request_options, :finch)
    finch_options = Keyword.merge(defaults, normalize_finch_options(finch))

    Keyword.put(request_options, :finch, finch_options)
  end

  @spec finch_option(Req.Request.t(), keyword()) :: keyword()
  def finch_option(%Req.Request{} = request, options \\ []) do
    current_options =
      normalize_finch_options(request.options[:finch])

    [finch: Keyword.merge(current_options, options)]
  end

  defp normalize_finch_options(nil), do: [name: ReqLLM.Application.finch_name()]
  defp normalize_finch_options(name) when is_atom(name), do: [name: name]
  defp normalize_finch_options(options) when is_list(options), do: options

  @spec fetch_api_key_and_extra_options(module(), LLMDB.Model.t(), keyword()) ::
          {binary(), [atom()]}
  def fetch_api_key_and_extra_options(provider_mod, model, user_opts) do
    api_key = ReqLLM.Keys.get!(model, user_opts)
    {api_key, extra_option_keys(provider_mod)}
  end

  @spec extra_option_keys(module()) :: [atom()]
  def extra_option_keys(provider_mod) do
    [
      :model,
      :compiled_schema,
      :temperature,
      :max_tokens,
      :app_referer,
      :app_title,
      :fixture,
      :api_key,
      :access_token,
      :auth_mode,
      :oauth_file,
      :auth_file,
      :oauth_http_options,
      :provider_options,
      :on_unsupported,
      :n,
      :tools,
      :tool_choice,
      :tool_call_id_compat,
      :cache,
      :cache_key,
      :cache_ttl,
      :cache_options,
      :req_http_options,
      :telemetry,
      :telemetry_original_opts,
      :total_timeout,
      :stream_idle_timeout,
      :retry_statuses,
      :stream,
      :frequency_penalty,
      :system_prompt,
      :json_repair,
      :top_p,
      :top_k,
      :presence_penalty,
      :seed,
      :stop,
      :user,
      :reasoning_effort,
      :reasoning_token_budget,
      :dimensions,
      :encoding_format
    ] ++ provider_mod.supported_provider_options()
  end
end

defmodule ReqLLM.Providers.Azure.StreamRequest do
  @moduledoc false

  import ReqLLM.Providers.Azure, only: [provider_id: 0]

  import ReqLLM.Providers.Azure.Auth,
    only: [build_auth_header: 3, get_anthropic_headers: 2, resolve_api_key: 3]

  import ReqLLM.Providers.Azure.Endpoints,
    only: [
      extract_azure_credentials: 2,
      get_chat_endpoint_path: 5,
      get_image_endpoint_path: 4,
      join_url: 2,
      maybe_add_model_for_foundry: 3,
      resolve_base_url: 2
    ]

  import ReqLLM.Providers.Azure.ModelFamily,
    only: [effective_model_id: 1, get_formatter: 2, get_model_family: 1, validate_image_model: 1]

  import ReqLLM.Providers.Azure.Options,
    only: [
      maybe_clean_thinking_after_translation: 3,
      maybe_warn_service_tier: 3,
      validate_image_output_format: 1
    ]

  alias ReqLLM.Providers.Azure

  require Logger

  def attach_stream(model, context, opts, _finch_name) do
    if model.provider != provider_id() do
      raise ReqLLM.Error.Invalid.Provider.exception(provider: model.provider)
    end

    case opts[:operation] || :chat do
      :image -> attach_image_stream(model, context, opts)
      operation -> attach_chat_stream(model, context, opts, operation)
    end
  rescue
    error ->
      Logger.error(
        "Failed to build Azure stream request: #{Exception.message(error)}\n" <>
          "Stacktrace: #{Exception.format_stacktrace(__STACKTRACE__)}"
      )

      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build Azure stream request: #{Exception.message(error)}"
       )}
  end

  defp attach_image_stream(model, context, opts) do
    model_id = effective_model_id(model)
    model_family = get_model_family(model_id)

    with :ok <- validate_image_model(model_id),
         :ok <- ReqLLM.Images.OpenAICompatible.validate_options(opts),
         :ok <- ReqLLM.Images.OpenAICompatible.validate_stream_options(opts),
         {:ok, prompt} <- ReqLLM.Images.OpenAICompatible.prompt_from_context(context),
         processed_opts = process_image_stream_options(model, model_family, context, opts),
         :ok <- validate_image_output_format(processed_opts),
         {api_version, deployment, base_url} = extract_azure_credentials(model, processed_opts),
         {:ok, path} <- get_image_endpoint_path(:generation, deployment, api_version, base_url) do
      {api_key, _extra_option_keys} = resolve_api_key(model_family, model, processed_opts)

      headers =
        ReqLLM.Images.OpenAICompatible.stream_request_headers(
          [build_auth_header(api_key, model_family, base_url)],
          processed_opts
        )

      body =
        processed_opts
        |> ReqLLM.Images.OpenAICompatible.stream_generation_body(prompt, model_id)
        |> Map.delete("model")
        |> maybe_add_model_for_foundry(deployment, base_url)

      {:ok, Finch.build(:post, join_url(base_url, path), headers, Jason.encode!(body))}
    end
  end

  defp process_image_stream_options(model, model_family, context, opts) do
    ReqLLM.Provider.Options.process_stream!(
      Azure,
      :image,
      model,
      context,
      Keyword.put(opts, :base_url, resolve_base_url(model_family, opts))
    )
  end

  defp attach_chat_stream(model, context, opts, operation) do
    model_id = effective_model_id(model)
    model_family = get_model_family(model_id)
    resolved_base_url = resolve_base_url(model_family, opts)

    processed_opts =
      ReqLLM.Provider.Options.process_stream!(
        Azure,
        operation,
        model,
        context,
        Keyword.put(opts, :base_url, resolved_base_url)
      )
      |> maybe_clean_thinking_after_translation(model_family, operation)
      |> maybe_warn_service_tier(model_family, model_id)

    {api_key, _extra_option_keys} = resolve_api_key(model_family, model, processed_opts)

    {api_version, deployment, base_url} =
      extract_azure_credentials(model, processed_opts)

    formatter = get_formatter(model_id, model)

    path = get_chat_endpoint_path(model_id, model, deployment, api_version, base_url)
    url = join_url(base_url, path)

    Logger.debug(
      "[Azure attach_stream] model_family=#{model_family}, url=#{url}, formatter=#{inspect(formatter)}"
    )

    base_headers = [
      build_auth_header(api_key, model_family, base_url),
      {"content-type", "application/json"},
      {"accept", "text/event-stream"}
    ]

    extra_headers = get_anthropic_headers(model_id, processed_opts)

    custom_headers =
      ReqLLM.Provider.Utils.extract_custom_headers(processed_opts[:req_http_options])

    headers = base_headers ++ extra_headers ++ custom_headers

    body =
      formatter.format_request(
        model_id,
        ReqLLM.ToolCallIdCompat.apply_context(
          Azure,
          operation,
          model,
          context,
          processed_opts
        ),
        Keyword.put(processed_opts, :stream, true)
      )
      |> maybe_add_model_for_foundry(deployment, base_url)

    encoded = body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!()
    finch_request = Finch.build(:post, url, headers, encoded)
    {:ok, finch_request}
  end
end

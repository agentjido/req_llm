defmodule ReqLLM.Providers.Google.StreamRequest do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [sanitize_url: 1]

  import ReqLLM.Providers.Google.Options,
    only: [
      effective_base_url: 1,
      reject_object_tools_if_object: 2,
      resolve_api_version: 1,
      use_header_auth?: 1,
      validate_no_prefill: 2,
      validate_version_feature_compat: 1
    ]

  import ReqLLM.Providers.Google.RequestEncoder, only: [encode_body: 1]

  alias ReqLLM.Providers.Google.InteractionsAPI

  require Logger

  defp build_request_headers(_model, _opts), do: [{"Content-Type", "application/json"}]

  defp build_request_url(model_name, opts) do
    base_url = Keyword.fetch!(opts, :base_url)

    if use_header_auth?(opts) do
      "#{base_url}/models/#{model_name}:streamGenerateContent?alt=sse"
    else
      api_key = ReqLLM.Keys.get!(opts[:model_struct] || opts[:model], opts)
      "#{base_url}/models/#{model_name}:streamGenerateContent?key=#{api_key}&alt=sse"
    end
  end

  defp maybe_add_auth_header(headers, opts) do
    if use_header_auth?(opts) do
      api_key = ReqLLM.Keys.get!(opts[:model_struct] || opts[:model], opts)
      [{"x-goog-api-key", api_key} | headers]
    else
      headers
    end
  end

  defp build_request_body(model, context, opts) do
    operation = Keyword.get(opts, :operation, :chat)
    compiled_schema = Keyword.get(opts, :compiled_schema)

    base_options =
      [
        model: model.id,
        context: context,
        stream: true,
        operation: operation
      ]
      |> then(fn opts ->
        if compiled_schema, do: Keyword.put(opts, :compiled_schema, compiled_schema), else: opts
      end)

    all_options = Keyword.merge(base_options, Keyword.delete(opts, :finch_name))

    temp_request =
      Req.new(method: :post, url: URI.parse("https://example.com/temp"))
      |> Map.put(:options, Map.new(all_options))

    request_with_json = encode_body(temp_request)
    json_body = request_with_json.options[:json] || %{}
    Jason.encode_to_iodata!(json_body)
  end

  def attach_stream(model, context, opts, finch_name) do
    with {:ok, mode} <- InteractionsAPI.resolve_mode(opts),
         :ok <- InteractionsAPI.validate_options(opts),
         :ok <- reject_object_tools_if_object(model, opts) do
      case mode do
        :interactions ->
          InteractionsAPI.attach_stream(model, context, opts, finch_name)

        :generate_content ->
          with :ok <- validate_no_prefill(model, context) do
            do_attach_stream(model, context, opts)
          end
      end
    end
  rescue
    error in [ReqLLM.Error.Invalid.Parameter] ->
      {:error, error}

    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason:
           "Failed to build Google stream request: #{InteractionsAPI.redact_api_key(inspect(error))}"
       )}
  end

  defp do_attach_stream(model, context, opts) do
    require Logger

    Logger.debug("Google attach_stream - model: #{inspect(model)}")

    req_only_keys = [
      :params,
      :model,
      :base_url,
      :finch_name,
      :fixture,
      :retry,
      :max_retries,
      :retry_log_level,
      :google_api_type,
      :interactions_resume_id
    ]

    {req_opts, user_opts} = Keyword.split(opts, req_only_keys)

    operation = Keyword.get(user_opts, :operation, :chat)

    processed_opts0 =
      ReqLLM.Provider.Options.process_stream!(
        ReqLLM.Providers.Google,
        operation,
        model,
        context,
        user_opts
      )

    with :ok <- validate_version_feature_compat(processed_opts0) do
      require Logger

      Logger.debug(
        "Google attach_stream - processed_opts0[:base_url]: #{inspect(processed_opts0[:base_url])}, api_version: #{inspect(resolve_api_version(processed_opts0))}"
      )

      computed_base_url = effective_base_url(processed_opts0)
      processed_opts = Keyword.put(processed_opts0, :base_url, computed_base_url)

      base_url = Keyword.get(req_opts, :base_url, processed_opts[:base_url])

      Logger.debug(
        "Google attach_stream - computed_base_url: #{inspect(computed_base_url)}, req_opts[:base_url]: #{inspect(req_opts[:base_url])}, final base_url: #{inspect(base_url)}"
      )

      opts_with_base = Keyword.merge(processed_opts, base_url: base_url, model_struct: model)

      base_headers =
        build_request_headers(model, opts_with_base) ++ [{"Accept", "text/event-stream"}]

      headers_with_auth = maybe_add_auth_header(base_headers, opts_with_base)
      custom_headers = ReqLLM.Provider.Utils.extract_custom_headers(opts[:req_http_options])
      headers = headers_with_auth ++ custom_headers
      url = build_request_url(model.id, opts_with_base)
      body = build_request_body(model, context, processed_opts)

      Logger.debug("Google attach_stream URL: #{inspect(sanitize_url(url))}")

      finch_request = Finch.build(:post, url, headers, body)
      {:ok, finch_request}
    end
  end
end

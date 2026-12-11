defmodule ReqLLM.Providers.OpenAICodex do
  @moduledoc """
  OpenAI Codex provider backed by the ChatGPT Codex responses endpoint.

  Uses OAuth credentials against `https://chatgpt.com/backend-api/codex/responses`
  and reuses the standard OpenAI Responses API encoding/decoding where possible.
  """

  use ReqLLM.Provider,
    id: :openai_codex,
    default_base_url: "https://chatgpt.com/backend-api"

  import ReqLLM.Provider.Utils, only: [extract_custom_headers: 1]

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Error.Invalid.Provider, as: InvalidProvider
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.Options
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.Providers.OpenAI.ResponsesAPI
  alias ReqLLM.Providers.OpenAICodex.{ResponsesLite, TurnMetadata}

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

  @provider_schema [
    access_token: [
      type: :string,
      doc: "OAuth access token used as Authorization Bearer credential"
    ],
    auth_mode: [
      type: {:in, [:api_key, :oauth]},
      default: :oauth,
      doc: "Authentication mode. OpenAI Codex only supports :oauth."
    ],
    oauth_file: [
      type: :string,
      doc: "Path to an oauth/auth JSON file with provider credentials"
    ],
    auth_file: [
      type: :string,
      doc: "Alias for :oauth_file"
    ],
    oauth_http_options: [
      type: {:list, :any},
      doc: "HTTP options for OAuth refresh requests"
    ],
    chatgpt_account_id: [
      type: :string,
      doc: "Explicit ChatGPT account id override for Codex requests"
    ],
    session_id: [
      type: :string,
      doc: "Stable session identity sent as session-id and used as the default prompt cache key"
    ],
    thread_id: [
      type: :string,
      doc:
        "Thread identity sent as thread-id, separate from the session shared by related threads"
    ],
    prompt_cache_key: [
      type: :string,
      doc: "Explicit prompt cache key override; defaults to session_id when supplied"
    ],
    codex_turn_metadata: [
      type: {:custom, TurnMetadata, :validate, []},
      doc:
        "Caller-owned turn_id, window_id, request_kind and turn_started_at_unix_ms, " <>
          "with optional installation_id. Requires session_id and thread_id; no IDs are generated."
    ],
    codex_originator: [
      type: :string,
      default: "pi",
      doc: "Originator header sent to the ChatGPT Codex backend"
    ],
    max_completion_tokens: [
      type: :integer,
      doc: "Maximum completion tokens for responses-style models"
    ],
    openai_structured_output_mode: [
      type: {:in, [:auto, :json_schema, :tool_strict]},
      default: :auto,
      doc: "Structured output strategy reused from the OpenAI provider"
    ],
    openai_json_schema_strict: [
      type: :boolean,
      default: true,
      doc: "Whether json_schema structured output uses strict mode"
    ],
    response_format: [
      type: :map,
      doc: "Responses API response format configuration"
    ],
    openai_parallel_tool_calls: [
      type: {:or, [:boolean, nil]},
      default: nil,
      doc: "Override parallel_tool_calls setting"
    ],
    previous_response_id: [
      type: :string,
      doc: "Previous response ID for tool resume flow"
    ],
    store: [
      type: {:in, [false]},
      default: false,
      doc: "Codex requests are always sent with store disabled"
    ],
    tool_outputs: [
      type: {:list, :any},
      doc: "Tool execution results for Responses API tool resume flow"
    ],
    service_tier: [
      type: {:or, [:atom, :string]},
      doc: "Service tier for request prioritization"
    ],
    openai_stream_transport: [
      type: {:in, [:sse, :websocket, "sse", "websocket"]},
      default: :sse,
      doc: "Streaming transport for the Codex Responses endpoint"
    ],
    openai_reuse_websocket: [
      type: :boolean,
      default: false,
      doc:
        "Request that higher-level agent runtimes reuse one Codex Responses WebSocket across multiple response.create turns."
    ],
    openai_websocket_session: [
      type: :any,
      doc:
        "Existing ReqLLM.Streaming.WebSocketSession pid to reuse for Codex Responses streams. " <>
          "When set, ReqLLM sends the response.create event on that socket and leaves socket ownership to the caller."
    ],
    verbosity: [
      type: {:or, [:atom, :string]},
      doc: "Text verbosity. Defaults to medium."
    ]
  ]

  @codex_response_statuses ~w(completed incomplete failed cancelled queued in_progress)
  @codex_model_option :openai_codex_model

  @impl ReqLLM.Provider
  def oauth_provider_id, do: "openai-codex"

  @impl ReqLLM.Provider
  def refresh_oauth_credentials(credentials, opts) do
    ReqLLM.Providers.OpenAI.OAuth.refresh(credentials, opts)
  end

  def account_id_from_token(token) do
    ReqLLM.Providers.OpenAI.OAuth.account_id_from_token(token)
  end

  @impl ReqLLM.Provider
  def prepare_request(:chat, model_spec, prompt, opts) do
    with :ok <- validate_http_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider(model),
         :ok <- ensure_oauth_mode!(opts),
         {:ok, context} <- ReqLLM.Context.normalize(prompt, opts),
         operation = Keyword.get(opts, :operation, :chat),
         stream? = Keyword.get(opts, :stream, false) == true,
         process_input = prepare_options_input(opts, model, context, operation, stream?),
         {:ok, processed_opts} <- Options.process(__MODULE__, :chat, model, process_input) do
      {:ok, build_chat_http_request(model, operation, context, stream?, opts, processed_opts)}
    end
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    with :ok <- validate_http_options(opts),
         {:ok, model} <- ReqLLM.model(model_spec),
         :ok <- validate_provider(model) do
      compiled_schema = Keyword.fetch!(opts, :compiled_schema)

      case OpenAI.determine_output_mode(model, opts) do
        :json_schema ->
          prepare_json_schema_request(model_spec, prompt, compiled_schema, opts)

        :tool_strict ->
          prepare_strict_tool_request(model_spec, prompt, compiled_schema, opts)
      end
    end
  end

  def prepare_request(operation, model_spec, input, opts) do
    ReqLLM.Provider.Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  @impl ReqLLM.Provider
  def build_body(_operation, %LLMDB.Model{} = model, context, opts) do
    build_codex_body(context, model, opts, nil)
    |> ReqLLM.Schema.apply_property_ordering()
  end

  @impl ReqLLM.Provider
  def decode_response(%Request{} = req, %HTTPResponse{status: 200, body: body} = resp)
      when is_binary(body) do
    decode_sse_response(req, resp, body)
  end

  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    ResponsesAPI.decode_response(req, resp)
  end

  @impl ReqLLM.Provider
  def init_stream_state(_model), do: ResponsesAPI.init_stream_state()

  @impl ReqLLM.Provider
  def decode_stream_event(event, model) do
    {chunks, _state} = decode_stream_event(event, model, nil)
    chunks
  end

  @impl ReqLLM.Provider
  def decode_stream_event(event, model, state) do
    normalized_event = normalize_stream_event(event)
    ResponsesAPI.decode_stream_event(normalized_event, model, state)
  end

  @impl ReqLLM.Provider
  defdelegate stream_transport(model, opts), to: OpenAI

  def attach_websocket_stream(model, context, opts) do
    opts =
      opts
      |> normalize_stream_opts()
      |> ReqLLM.Provider.Options.put_model_max_tokens_default(model,
        key: :max_completion_tokens
      )
      |> then(fn opts ->
        ReqLLM.Provider.Options.process_stream!(
          __MODULE__,
          opts[:operation] || :chat,
          model,
          context,
          opts
        )
      end)

    ensure_oauth_mode!(opts)

    credential = ReqLLM.Auth.resolve!(model, opts)
    account_id = resolve_account_id!(credential, opts)
    base_url = ReqLLM.Provider.Options.effective_base_url(__MODULE__, model, opts)
    headers = websocket_headers(model, credential.token, account_id, opts)
    url = codex_websocket_url(base_url)

    cleaned_opts =
      opts
      |> Keyword.delete(:finch_name)
      |> Keyword.delete(:compiled_schema)
      |> Keyword.put(:provider_options, Keyword.get(opts, :provider_options, []))
      |> Keyword.put(:stream, nil)
      |> Keyword.put(:responses_transport, :websocket)
      |> Keyword.put(:model, model.id)
      |> Keyword.put(:context, context)
      |> Keyword.put(:base_url, base_url)

    body = build_codex_body(context, model, cleaned_opts, nil)
    create_event = Map.put(body, "type", "response.create")

    {:ok,
     %{
       url: url,
       headers: headers,
       initial_messages: [Jason.encode!(create_event)],
       http_context: ReqLLM.Providers.OpenAI.WebSocket.http_context(url, headers),
       canonical_json: body,
       fallback_transport: :http
     }}
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build OpenAI Codex websocket request: #{Exception.message(error)}"
       )}
  end

  def start_responses_session(%LLMDB.Model{} = model, opts \\ []) do
    Options.normalize_http_options!(opts)

    opts =
      __MODULE__
      |> Options.process!(:chat, model, opts)
      |> normalize_stream_opts()

    ensure_oauth_mode!(opts)

    credential = ReqLLM.Auth.resolve!(model, opts)
    account_id = resolve_account_id!(credential, opts)
    base_url = Options.effective_base_url(__MODULE__, model, opts)

    ReqLLM.Streaming.WebSocketSession.start_link(codex_websocket_url(base_url),
      headers: websocket_headers(model, credential.token, account_id, opts),
      connect_timeout: Keyword.get(opts, :connect_timeout, 10_000),
      http_options: Keyword.get(opts, :http_options)
    )
  end

  defp build_codex_body(context, %LLMDB.Model{} = model, opts, request) do
    opts = opts |> ensure_provider_options() |> force_store_false()
    provider_opts = provider_options(opts)

    body_opts =
      if tool_resume_context?(context, provider_opts),
        do: opts |> Map.new() |> Map.delete(:responses_transport),
        else: opts

    body =
      ResponsesAPI.build_request_body(
        context,
        effective_model_id(model),
        body_opts,
        request,
        model.provider
      )

    instructions = extract_instructions(context) || ""

    body =
      if tool_resume_body?(body) do
        Map.delete(body, "previous_response_id")
      else
        body
      end

    body
    |> Map.put("input", Enum.reject(List.wrap(body["input"]), &system_input?/1))
    |> Map.delete("max_output_tokens")
    |> Map.delete("max_completion_tokens")
    |> Map.put("store", false)
    |> Map.put("stream", true)
    |> Map.put("include", ["reasoning.encrypted_content"])
    |> Map.put_new("text", %{"verbosity" => normalize_codex_verbosity(provider_opts[:verbosity])})
    |> Map.put("instructions", instructions)
    |> maybe_put_prompt_cache_key(provider_opts[:prompt_cache_key] || provider_opts[:session_id])
    |> maybe_put_parallel_tool_calls(provider_opts[:openai_parallel_tool_calls])
    |> TurnMetadata.put_body(provider_opts)
    |> ResponsesLite.apply_body(model)
  end

  defp ensure_provider_options(opts) when is_list(opts),
    do: Keyword.put_new(opts, :provider_options, [])

  defp ensure_provider_options(opts), do: opts

  defp force_store_false(opts) when is_list(opts) do
    provider_opts = opts |> Keyword.get(:provider_options, []) |> provider_options_store_false()
    Keyword.put(opts, :provider_options, provider_opts)
  end

  defp force_store_false(opts) when is_map(opts) do
    provider_opts = opts |> Map.get(:provider_options, []) |> provider_options_store_false()
    Map.put(opts, :provider_options, provider_opts)
  end

  defp provider_options_store_false(provider_opts) when is_list(provider_opts),
    do: Keyword.put(provider_opts, :store, false)

  defp provider_options_store_false(provider_opts) when is_map(provider_opts),
    do: provider_opts |> Map.to_list() |> Keyword.put(:store, false)

  defp provider_options_store_false(_provider_opts), do: [store: false]

  defp tool_resume_context?(context, provider_opts) do
    tool_outputs = provider_opts[:tool_outputs]

    Enum.any?(context.messages, fn
      %{role: :tool, tool_call_id: id} when is_binary(id) -> true
      _ -> false
    end) or (is_list(tool_outputs) and tool_outputs != [])
  end

  defp tool_resume_body?(%{"input" => input}) when is_list(input) do
    Enum.any?(input, fn
      %{"type" => "function_call_output", "call_id" => id} when is_binary(id) -> true
      _ -> false
    end)
  end

  defp tool_resume_body?(_), do: false

  defp normalize_stream_event(%{data: "[DONE]"} = event), do: event

  defp normalize_stream_event(%{data: data} = event) when is_map(data) do
    case stream_event_type(event, data) do
      "response.done" ->
        put_event_type(event, data, "response.completed")

      "response.completed" ->
        normalize_response_status(event, data)

      "response.incomplete" ->
        normalize_response_status(event, data)

      _ ->
        event
    end
  end

  defp normalize_stream_event(event), do: event

  defp stream_event_type(event, data) do
    event[:event] || data["event"] || data["type"]
  end

  defp put_event_type(event, data, type) do
    data =
      data
      |> Map.put("type", type)
      |> Map.put("event", type)
      |> normalize_response_payload()

    event
    |> Map.put(:data, data)
    |> Map.put(:event, type)
  end

  defp normalize_response_status(event, data) do
    normalized = normalize_response_payload(data)

    event
    |> Map.put(:data, normalized)
    |> maybe_put_event(stream_event_type(event, normalized))
  end

  defp maybe_put_event(event, nil), do: event
  defp maybe_put_event(event, type), do: Map.put(event, :event, type)

  defp normalize_response_payload(data) do
    update_in(data, ["response"], fn
      %{} = response ->
        case Map.get(response, "status") do
          status when status in @codex_response_statuses -> response
          status when is_binary(status) -> Map.put(response, "status", status)
          _ -> response
        end

      other ->
        other
    end)
  end

  defp extract_instructions(%ReqLLM.Context{} = context) do
    messages = ReqLLM.Context.to_list(context)

    messages
    |> Enum.filter(&(&1.role == :system))
    |> Enum.map(&message_text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp message_text(%ReqLLM.Message{content: content}) when is_binary(content),
    do: String.trim(content)

  defp message_text(%ReqLLM.Message{content: content}) when is_list(content) do
    content
    |> Enum.filter(&(&1.type == :text))
    |> Enum.map_join("", &(&1.text || ""))
    |> String.trim()
  end

  defp message_text(_message), do: ""

  defp system_input?(%{"role" => "system"}), do: true
  defp system_input?(_item), do: false

  defp provider_options(opts) when is_list(opts), do: Keyword.get(opts, :provider_options, [])
  defp provider_options(opts) when is_map(opts), do: Map.get(opts, :provider_options, [])
  defp provider_options(_opts), do: []

  defp ensure_oauth_mode!(opts) do
    provider_opts = provider_options(opts)
    auth_mode = Keyword.get(opts, :auth_mode) || Keyword.get(provider_opts, :auth_mode) || :oauth

    if auth_mode not in [:oauth, "oauth"] do
      raise Parameter.exception(
              parameter: "OpenAI Codex requires provider_options[:auth_mode] to be :oauth"
            )
    end

    :ok
  end

  defp resolve_account_id!(credential, opts) do
    explicit =
      Keyword.get(opts, :chatgpt_account_id) ||
        opts |> provider_options() |> Keyword.get(:chatgpt_account_id)

    explicit || credential.account_id ||
      raise Parameter.exception(
              parameter:
                "OpenAI Codex requires :chatgpt_account_id or an OAuth token containing chatgpt_account_id"
            )
  end

  defp codex_originator(opts) do
    opts
    |> provider_options()
    |> Keyword.get(:codex_originator, "pi")
  end

  defp codex_path, do: "/codex/responses"

  defp codex_url(base_url) do
    normalized = String.replace_trailing(base_url, "/", "")

    cond do
      String.ends_with?(normalized, "/codex/responses") -> normalized
      String.ends_with?(normalized, "/codex") -> normalized <> "/responses"
      true -> normalized <> codex_path()
    end
  end

  defp codex_websocket_url(base_url) do
    base_url
    |> codex_url()
    |> ReqLLM.Providers.OpenAI.WebSocket.websocket_url("")
  end

  defp websocket_headers(model, token, account_id, opts) do
    [
      {"authorization", "Bearer " <> token},
      {"chatgpt-account-id", account_id},
      {"originator", codex_originator(opts)},
      {"openai-beta", "responses_websockets=2026-02-06"}
    ]
    |> Kernel.++(identity_headers(opts, codex_request_id(opts)))
    |> ResponsesLite.put_header(model)
    |> Kernel.++(extract_custom_headers(opts[:http_options]))
  end

  defp effective_model_id(%LLMDB.Model{provider_model_id: id}) when is_binary(id), do: id
  defp effective_model_id(%LLMDB.Model{id: id}), do: id

  defp codex_request_id(opts) do
    opts
    |> provider_options()
    |> Keyword.get_lazy(:thread_id, fn -> "req_#{System.unique_integer([:positive])}" end)
  end

  defp identity_headers(opts, fallback_request_id \\ nil) do
    options = provider_options(opts)

    [
      {"x-client-request-id", options[:thread_id] || fallback_request_id},
      {"session-id", options[:session_id]},
      {"thread-id", options[:thread_id]}
    ]
    |> Enum.reject(fn {_name, value} -> is_nil(value) end)
    |> Kernel.++(TurnMetadata.headers(options))
  end

  defp maybe_put_prompt_cache_key(body, nil), do: body
  defp maybe_put_prompt_cache_key(body, key), do: Map.put(body, "prompt_cache_key", key)

  defp normalize_stream_opts(opts) when is_list(opts) do
    provider_opts =
      opts
      |> provider_options()
      |> Keyword.put_new(:auth_mode, :oauth)

    opts
    |> Keyword.put(:provider_options, provider_opts)
    |> Keyword.put_new(:auth_mode, :oauth)
  end

  defp normalize_stream_opts(opts), do: opts

  defp get_timeout(opts) do
    Keyword.get(opts, :receive_timeout) ||
      Application.get_env(:req_llm, :thinking_timeout, 300_000)
  end

  defp maybe_put_parallel_tool_calls(map, nil), do: Map.put(map, "parallel_tool_calls", true)
  defp maybe_put_parallel_tool_calls(map, value), do: Map.put(map, "parallel_tool_calls", value)

  defp normalize_codex_verbosity(nil), do: "medium"
  defp normalize_codex_verbosity(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_codex_verbosity(value) when is_binary(value), do: value

  defp build_chat_http_request(model, operation, context, stream?, raw_opts, processed_opts) do
    ensure_oauth_mode!(processed_opts)

    credential = ReqLLM.Auth.resolve!(model, processed_opts)
    account_id = resolve_account_id!(credential, processed_opts)
    http_options = processed_opts |> Keyword.get(:http_options, []) |> Map.new()
    base_url = Options.effective_base_url(__MODULE__, model, processed_opts)

    body_opts =
      processed_opts
      |> Keyword.put(:stream, stream?)
      |> Keyword.put(:model, effective_model_id(model))

    body = build_body(operation, model, context, body_opts)

    request_options =
      raw_opts
      |> Keyword.merge(processed_opts)
      |> build_transport_options(http_options, get_timeout(processed_opts))
      |> Map.put(:json, body)
      |> Map.put(:model, effective_model_id(model))
      |> Map.put(:operation, operation)
      |> Map.put(:stream, stream?)
      |> Map.put(@codex_model_option, model)

    headers =
      [
        {"content-type", "application/json"},
        {"authorization", "Bearer " <> credential.token},
        {"chatgpt-account-id", account_id},
        {"originator", codex_originator(processed_opts)}
      ]
      |> maybe_append_stream_headers(stream?)
      |> Kernel.++(identity_headers(processed_opts))
      |> Kernel.++(extract_custom_headers(http_options))

    private = %{
      model: model,
      req_llm_model: model,
      operation: operation,
      context: context,
      stream: stream?,
      options: processed_opts,
      provider_mod: __MODULE__,
      telemetry_original_opts: Keyword.get(processed_opts, :telemetry_original_opts),
      req_llm_pricing_context: Keyword.get(processed_opts, :pricing_context),
      fixture: Keyword.get(processed_opts, :fixture)
    }

    on_finch =
      Keyword.get(processed_opts, :on_finch_request) || Map.get(http_options, :on_finch_request)

    Request.new(
      method: :post,
      url: codex_url(base_url),
      headers: headers,
      before_attempt: Map.get(http_options, :before_attempt),
      on_finch_request: on_finch,
      post_decode: Map.get(http_options, :post_decode),
      options: request_options,
      private: private
    )
    |> ResponsesLite.put_req_header(model)
  end

  defp prepare_options_input(opts, model, context, operation, true) do
    opts
    |> normalize_stream_opts()
    |> Options.put_model_max_tokens_default(model, key: :max_completion_tokens)
    |> Options.strip_stream_request_options()
    |> Keyword.merge(context: context, operation: operation, stream: true)
  end

  defp prepare_options_input(opts, _model, context, _operation, false) do
    Keyword.put(opts, :context, context)
  end

  defp validate_http_options(opts), do: OpenAI.validate_http_options(opts)

  defp validate_provider(%LLMDB.Model{provider: :openai_codex}), do: :ok

  defp validate_provider(%LLMDB.Model{provider: provider}),
    do: {:error, InvalidProvider.exception(provider: provider)}

  defp build_transport_options(opts, http_options, default_timeout) do
    top_level = opts |> Keyword.take(@transport_option_keys) |> Map.new()
    cleaned_http = Map.drop(http_options, [:headers | @hook_keys])

    %{receive_timeout: default_timeout, retry: :codex}
    |> Map.merge(top_level)
    |> Map.merge(cleaned_http)
  end

  defp maybe_append_stream_headers(headers, false), do: headers

  defp maybe_append_stream_headers(headers, true) do
    headers ++
      [
        {"accept", "text/event-stream"},
        {"openai-beta", "responses=experimental"}
      ]
  end

  defp prepare_json_schema_request(model_spec, prompt, compiled_schema, opts) do
    opts_with_format =
      OpenAI.json_schema_object_opts(
        model_spec,
        compiled_schema,
        opts,
        key: :max_completion_tokens,
        fallback: 4096
      )

    prepare_request(:chat, model_spec, prompt, opts_with_format)
  end

  defp prepare_strict_tool_request(model_spec, prompt, compiled_schema, opts) do
    opts_with_tool =
      OpenAI.strict_tool_object_opts(
        model_spec,
        compiled_schema,
        opts,
        key: :max_completion_tokens,
        fallback: 4096
      )

    prepare_request(:chat, model_spec, prompt, opts_with_tool)
  end

  defp decode_sse_response(req, resp, body) do
    model = resolve_codex_model(req)

    context =
      Request.get_private(req, :context) ||
        Request.get_option(req, :context) ||
        %ReqLLM.Context{messages: []}

    events = ReqLLM.Streaming.SSE.parse_sse_binary(body)
    state = ResponsesAPI.init_stream_state()

    {chunks, _state} =
      Enum.reduce(events, {[], state}, fn event, {acc_chunks, acc_state} ->
        {event_chunks, next_state} = decode_stream_event(event, model, acc_state)
        {acc_chunks ++ event_chunks, next_state}
      end)

    metadata = extract_metadata(chunks)
    builder = ReqLLM.Provider.ResponseBuilder.for_model(model)

    case builder.build_response(chunks, metadata, context: context, model: model) do
      {:ok, response} ->
        {:ok, response}

      {:error, error} ->
        {:error,
         ReqLLM.Error.API.Response.exception(
           reason: "Failed to decode OpenAI Codex SSE response: #{Exception.message(error)}",
           status: resp.status,
           headers: HTTPResponse.take_headers(resp, ["retry-after"]),
           response_body: body
         )}
    end
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Response.exception(
         reason: "Failed to decode OpenAI Codex SSE response: #{Exception.message(error)}",
         status: resp.status,
         headers: HTTPResponse.take_headers(resp, ["retry-after"]),
         response_body: body
       )}
  end

  defp resolve_codex_model(req) do
    case Request.get_private(req, :model) || Request.get_private(req, :req_llm_model) do
      %LLMDB.Model{} = model ->
        model

      _other ->
        model_id = Request.get_option(req, :model) || Request.get_option(req, :id)
        {:ok, model} = ReqLLM.model(%{provider: :openai_codex, id: model_id})
        model
    end
  end

  defp extract_metadata(chunks) do
    Enum.reduce(chunks, %{}, fn
      %ReqLLM.StreamChunk{type: :meta, metadata: meta}, acc when is_map(meta) ->
        usage = meta[:usage]

        acc =
          if is_map(usage) do
            Map.update(acc, :usage, usage, &ReqLLM.Usage.merge(&1, usage))
          else
            acc
          end

        Map.merge(acc, Map.drop(meta, [:usage, "usage", :terminal?, "terminal?"]))

      _chunk, acc ->
        acc
    end)
  end

  @doc false
  @spec resolved_wire_protocol(LLMDB.Model.t(), atom(), keyword()) ::
          ReqLLM.Provider.ResolvedExecution.wire_protocol()
  def resolved_wire_protocol(_model, operation, _opts) when operation in [:chat, :object],
    do: :openai_responses

  def resolved_wire_protocol(_model, _operation, _opts), do: :provider

  @doc false
  @spec resolved_model_normalization(LLMDB.Model.t()) :: {:wire_protocol, String.t()}
  def resolved_model_normalization(_model), do: {:wire_protocol, "openai_codex_responses"}

  @doc false
  @spec resolved_uncataloged_model(String.t()) :: {:ok, LLMDB.Model.t()} | {:inline, map()}
  def resolved_uncataloged_model(model_id) do
    case resolve_openai_model(model_id) do
      {:ok, %LLMDB.Model{} = model} ->
        provider_model_id = model.provider_model_id || model.id || model.model
        {:ok, %{model | provider: :openai_codex, provider_model_id: provider_model_id}}

      {:error, _reason} ->
        {:inline, %{provider: :openai_codex, id: model_id}}
    end
  end

  defp resolve_openai_model(model_id) do
    with {:module, llmdb} <- Code.ensure_loaded(LLMDB),
         true <- function_exported?(llmdb, :model, 3) do
      Function.capture(llmdb, :model, 2).({:openai, model_id}, request: true)
    else
      _ -> LLMDB.model(:openai, model_id)
    end
  end

  @doc false
  @spec resolved_doctor_requirement() :: :oauth_credential
  def resolved_doctor_requirement, do: :oauth_credential

  @doc false
  @spec resolved_credential_requirement() :: :required
  def resolved_credential_requirement, do: :required

  @doc false
  @spec resolved_credential_remediation() :: String.t()
  def resolved_credential_remediation,
    do: "Configure an openai-codex entry in oauth.json, auth.json, or REQ_LLM_OAUTH_FILE."
end

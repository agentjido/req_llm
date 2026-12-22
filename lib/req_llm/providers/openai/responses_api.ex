defmodule ReqLLM.Providers.OpenAI.ResponsesAPI do
  @moduledoc """
  OpenAI Responses API driver for Responses endpoint models.

  Implements the `ReqLLM.Providers.OpenAI.API` behaviour for OpenAI's Responses endpoint,
  which provides extended reasoning capabilities for advanced models.

  ## Endpoint

  `/v1/responses`

  ## Supported Models

  Models with `"api": "responses"` metadata:
  - o-series: o1, o3, o4, o1-preview, o1-mini
  - GPT-4.1 series: gpt-4.1, gpt-4.1-mini
  - GPT-5 series: gpt-5, gpt-5-preview

  ## Capabilities

  - **Reasoning**: Extended thinking with explicit reasoning token tracking when supported
  - **Streaming**: SSE-based streaming with reasoning deltas and usage events
  - **Tools**: Function calling with responses-specific format
  - **Reasoning effort**: Control computation intensity (minimal, low, medium, high)
  - **Enhanced usage**: Separate tracking of reasoning vs output tokens

  ## Encoding Specifics

  - Input messages use `input_text` content type instead of `text`
  - Token limits use `max_output_tokens` instead of `max_tokens`
  - Tool choice format: `{type: "function", name: "tool_name"}`
  - Reasoning effort: `{effort: "high"}` format
  - **Code Interpreter**: tool maps such as `%{"type" => "code_interpreter", "container" => ...}`
    are passed through unchanged to OpenAI. Both object containers
    (`%{"type" => "auto", ...}`) and string container IDs are supported.
    This is Responses-API-only; Chat Completions does not support the
    `code_interpreter` tool type.

  ## Code Interpreter

  Raw `code_interpreter_*` output items from the response are collected in
  `response.provider_meta["code_interpreter"]["items"]` and are excluded from
  normal text and function tool-call extraction.

  ## Decoding

  ### Non-streaming Responses

  Aggregates multiple output segment types:
  - `output_text` segments → text content
  - `reasoning` segments (summary + content) → thinking content
  - `function_call` segments → tool_call parts
  - `refusal` message parts → text content, `finish_reason: :content_filter`, and
    the refusal texts in `provider_meta["refusals"]` (see `ReqLLM.Response.refusals/1`)

  ### Streaming Events

  - `response.output_text.delta` → text chunks
  - `response.refusal.delta` → text chunks; `response.refusal.done` emits nothing
  - `response.reasoning.delta` / `response.reasoning_text.delta` → thinking chunks
  - `response.reasoning_summary_text.delta` → thinking chunks whose metadata carries
    `item_id`, `output_index` and `summary_index`
  - `response.reasoning_summary_part.added` / `.done` → meta chunks with a
    `reasoning_summary_part` map (`status`, `item_id`, `output_index`,
    `summary_index`, `text`) marking summary part boundaries
  - `response.output_item.done` with a `compaction` item → `:content_part` chunk
    holding a `:provider_block` that later requests replay verbatim
  - `response.usage` → usage metrics with reasoning_tokens
  - `response.completed` → terminal event with finish_reason, `:content_filter` when the
    output holds a refusal, whose texts are also put in `provider_meta["refusals"]`
  - `response.incomplete` → terminal event for truncated responses
  - `response.failed` → terminal event with `finish_reason: :error` and the failure message
  - `error` → terminal event with `finish_reason: :error` and the error message

  ## Usage Normalization

  Extracts reasoning tokens from `usage.output_tokens_details.reasoning_tokens` and provides:
  - `:reasoning_tokens` - Primary field (recommended)
  - `:reasoning` - Backward-compatibility alias (deprecated)
  """
  @behaviour ReqLLM.Providers.OpenAI.API

  alias ReqLLM.Providers.OpenAI.PersistentReasoning
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.InputEncoder
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ItemTypes
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseDecoder
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.StreamDecoder
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.ToolEncoder
  alias ReqLLM.Providers.OpenAI.ResponsesAPI.Usage

  require Logger

  @reasoning_encrypted_content_include ["reasoning.encrypted_content"]
  @responses_item_providers [:openai, :openai_codex, :azure, :meta]
  @tool_search_item_types ItemTypes.tool_search_item_types()

  @impl true
  def path, do: "/responses"

  @doc "Path of the Responses API compaction endpoint."
  @spec compact_path() :: String.t()
  def compact_path, do: "/responses/compact"

  @impl true
  def encode_body(request) do
    body = build_body(request)
    encoded = body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!()

    request
    |> ReqLLM.Providers.OpenAI.MultiAgent.put_http_header(body["model"])
    |> Map.put(:body, encoded)
  end

  def build_body(request) do
    context = request.options[:context] || %ReqLLM.Context{messages: []}
    model_name = request.options[:model] || request.options[:id]
    opts = request.options

    if opts[:operation] == :compact do
      build_compact_body(context, model_name, opts, request)
    else
      build_request_body(context, model_name, opts, request)
    end
  end

  @doc """
  Builds the request body for `POST /responses/compact`.

  Uses `previous_response_id` from `provider_options` when present; otherwise
  encodes the context into an `input` array, replaying reasoning and
  compaction items so the service can compact the full prior state.
  """
  @spec build_compact_body(ReqLLM.Context.t(), String.t(), map() | keyword(), map() | nil) ::
          map()
  def build_compact_body(context, model_name, opts, request \\ nil) do
    opts_map = if is_map(opts), do: opts, else: Map.new(opts)
    provider_opts = opts_map[:provider_options] || []

    ReqLLM.Providers.OpenAI.MultiAgent.configuration(
      Map.put(opts_map, :operation, :compact),
      model_name
    )

    case provider_opts[:previous_response_id] do
      id when is_binary(id) and id != "" ->
        %{"model" => model_name, "previous_response_id" => id}

      _ ->
        input = encode_input_items(context, model_name, request_provider(request), true)
        %{"model" => model_name, "input" => input}
    end
  end

  @impl true
  def decode_response({req, resp}) do
    case resp.status do
      200 ->
        decode_responses_success({req, resp})

      status ->
        err =
          ReqLLM.Error.API.Response.exception(
            reason: "OpenAI Responses API error",
            status: status,
            response_body: resp.body
          )

        {req, err}
    end
  end

  @impl true
  def decode_stream_event(event, model) do
    event
    |> StreamDecoder.decode_single_stream_event(model, nil)
    |> ReqLLM.Providers.OpenAI.MultiAgent.stamp_chunks(
      if(is_map(event), do: Map.get(event, :data), else: nil)
    )
  end

  def decode_stream_event(event, model, state) do
    state = StreamDecoder.ensure_stream_state(state)
    {event_type, data} = StreamDecoder.stream_event_type(event)

    state =
      state
      |> StreamDecoder.track_tool_call(event_type, data)
      |> StreamDecoder.track_message_phase(event_type, data)

    chunks =
      event
      |> StreamDecoder.decode_single_stream_event(model, state)
      |> StreamDecoder.stamp_text_phase(event_type, data, state)
      |> ReqLLM.Providers.OpenAI.MultiAgent.stamp_chunks(data)

    state = StreamDecoder.track_emitted_tool_call_chunks(state, chunks, event_type, data)
    {updated_chunks, updated_state} = StreamDecoder.merge_tool_usage_into_chunks(chunks, state)
    {updated_chunks, updated_state}
  end

  def init_stream_state do
    %{
      tool_call_ids: %{},
      usage_emitted?: false,
      emitted_tool_call_indexes: MapSet.new(),
      argument_fragment_indexes: MapSet.new(),
      text_delta_indexes: MapSet.new(),
      message_phases: %{}
    }
  end

  # ========================================================================
  # Shared Request Building Helpers (used by both encode_body and attach_stream)
  # ========================================================================

  defp build_request_headers(model, opts) do
    ReqLLM.Providers.OpenAI.auth_header_list(
      ReqLLM.Providers.OpenAI.resolve_request_credential!(model, opts)
    ) ++
      [{"Content-Type", "application/json"}] ++
      ReqLLM.Providers.OpenAI.MultiAgent.headers(opts, model.provider_model_id || model.id)
  end

  defp build_request_url(opts) do
    case Keyword.get(opts, :base_url) do
      nil -> ReqLLM.Providers.OpenAI.base_url() <> path()
      base_url -> "#{base_url}#{path()}"
    end
  end

  @doc false
  def build_request_body(context, model_name, opts, request) do
    build_request_body(context, model_name, opts, request, request_provider(request))
  end

  @doc false
  def build_request_body(context, model_name, opts, request, target_provider) do
    opts_map = if is_map(opts), do: opts, else: Map.new(opts)
    model = request_model(request) || opts_map[:req_llm_model] || %{id: model_name}
    ReqLLM.Providers.OpenAI.Astra.validate_options!(model, Map.to_list(opts_map))
    provider_opts = opts_map[:provider_options] || []

    store = Keyword.get(provider_opts, :store, default_store(model_name))

    previous_response_id = previous_response_id(store, opts_map, provider_opts, context)

    replay_output_items? = previous_response_id == nil

    input = encode_input_items(context, model_name, target_provider, replay_output_items?)

    # Only append explicit provider-supplied tool_outputs (e.g. for manual overrides).
    # Context-based tool outputs are now encoded inline above.
    input =
      case provider_opts[:tool_outputs] do
        outputs when is_list(outputs) and outputs != [] ->
          input ++ encode_tool_outputs(outputs)

        _ ->
          input
      end

    max_output_tokens =
      opts_map[:max_output_tokens] ||
        opts_map[:max_completion_tokens] ||
        opts_map[:max_tokens]

    temp_request = request || %{options: opts_map}

    tools =
      ToolEncoder.encode_tools_if_any(temp_request) |> ensure_deep_research_tools(temp_request)

    tool_choice = ToolEncoder.encode_tool_choice(opts_map[:tool_choice])
    reasoning = encode_reasoning(reasoning_input(opts_map, provider_opts))
    service_tier = opts_map[:service_tier] || provider_opts[:service_tier]
    persistent = PersistentReasoning.enabled?(opts_map)
    include = response_include(provider_opts, model_name, persistent)

    text_format = encode_text_format(provider_opts[:response_format], provider_opts[:verbosity])

    body =
      Map.new()
      |> Map.put("model", model_name)
      |> Map.put("input", input)
      |> InputEncoder.maybe_put_string("stream", opts_map[:stream])
      |> InputEncoder.maybe_put_string("max_output_tokens", max_output_tokens)
      |> InputEncoder.maybe_put_string("reasoning", reasoning)
      |> put_nonreasoning_sampling(model_name, opts_map)
      |> InputEncoder.maybe_put_string("tools", tools)
      |> PersistentReasoning.put_mode(persistent)
      |> InputEncoder.maybe_put_string("tool_choice", tool_choice)
      |> InputEncoder.maybe_put_string("parallel_tool_calls", opts_map[:parallel_tool_calls])
      |> InputEncoder.maybe_put_string("service_tier", service_tier)
      |> InputEncoder.maybe_put_string("max_tool_calls", provider_opts[:openai_max_tool_calls])
      |> InputEncoder.maybe_put_string(
        "multi_agent",
        ReqLLM.Providers.OpenAI.MultiAgent.configuration(opts_map, model_name)
      )
      |> InputEncoder.maybe_put_string("prompt_cache_key", provider_opts[:prompt_cache_key])
      |> InputEncoder.maybe_put_string(
        "prompt_cache_options",
        provider_opts[:prompt_cache_options]
      )
      |> InputEncoder.maybe_put_string(
        "access_programs",
        access_programs!(opts_map, provider_opts)
      )
      |> InputEncoder.maybe_put_string("include", include)
      |> InputEncoder.maybe_put_string("text", text_format)
      |> InputEncoder.maybe_put_string(
        "context_management",
        encode_context_management(provider_opts[:context_management])
      )

    body =
      if previous_response_id do
        body
        |> Map.put("previous_response_id", previous_response_id)
        |> maybe_put_store_true(store)
      else
        body
      end

    if store == false do
      Map.put(body, "store", false)
    else
      body
    end
  end

  defp put_nonreasoning_sampling(body, model_name, opts) do
    if ReqLLM.Providers.OpenAI.AdapterHelpers.gpt6_model?(model_name) and
         not ReqLLM.Providers.OpenAI.AdapterHelpers.required_reasoning_model?(model_name) and
         get_in(body, ["reasoning", "effort"]) == "none" do
      body
      |> InputEncoder.maybe_put_string("temperature", opts[:temperature])
      |> InputEncoder.maybe_put_string("top_p", opts[:top_p])
    else
      body
    end
  end

  @doc false
  def encode_input_items(context, model_name, target_provider, replay_output_items?) do
    context.messages
    |> Enum.reduce([], fn msg, input_acc ->
      encode_input_message(msg, input_acc, model_name, target_provider, replay_output_items?)
    end)
    |> Enum.reverse()
  end

  defp encode_input_message(
         %ReqLLM.Message{
           metadata: %{responses_replay: %{provider: provider, items: items}}
         },
         input_acc,
         _model_name,
         provider,
         true
       )
       when is_list(items) and provider in @responses_item_providers do
    push_input_items(input_acc, items)
  end

  defp encode_input_message(
         %ReqLLM.Message{role: :tool, tool_call_id: tool_call_id} = msg,
         input_acc,
         _model_name,
         _target_provider,
         _replay?
       )
       when is_binary(tool_call_id) do
    [InputEncoder.encode_tool_message_inline(msg) | input_acc]
  end

  defp encode_input_message(%ReqLLM.Message{role: :tool}, input_acc, _, _, _), do: input_acc

  defp encode_input_message(
         %ReqLLM.Message{role: :assistant} = msg,
         input_acc,
         _model_name,
         target_provider,
         replay_output_items?
       ) do
    {content_items, reasoning} =
      if replay_output_items? do
        {InputEncoder.encode_ordered_assistant_items(msg, target_provider),
         encode_reasoning_details_from_message(msg, target_provider)}
      else
        {InputEncoder.encode_assistant_message_items(msg), []}
      end

    {leading_blocks, remaining_items} =
      Enum.split_while(content_items, &(&1["type"] == "compaction"))

    input_acc
    |> push_input_items(leading_blocks)
    |> push_input_items(reasoning)
    |> push_input_items(remaining_items)
    |> push_input_items(ToolEncoder.encode_tool_calls_as_function_calls(msg.tool_calls || []))
  end

  defp encode_input_message(%ReqLLM.Message{} = msg, input_acc, model_name, _target, _replay?) do
    content =
      Enum.flat_map(msg.content, &InputEncoder.encode_input_content_part(&1, "input_text"))

    if content == [] do
      input_acc
    else
      updates = ReqLLM.Providers.OpenAI.Astra.configuration_items(msg, model_name)
      encoded = %{"role" => Atom.to_string(msg.role), "content" => content}
      [encoded | push_input_items(input_acc, updates)]
    end
  end

  defp push_input_items(reversed_input, items) do
    Enum.reverse(items, reversed_input)
  end

  defp include_previous_response_id?(false, %{responses_transport: :websocket}), do: true
  defp include_previous_response_id?(false, _opts), do: false
  defp include_previous_response_id?(_store, _opts), do: true

  defp previous_response_id(false, %{responses_transport: :background}, provider_opts, _context),
    do: provider_opts[:previous_response_id]

  defp previous_response_id(store, opts, provider_opts, context) do
    if include_previous_response_id?(store, opts) do
      provider_opts[:previous_response_id] || extract_previous_response_id_from_context(context)
    end
  end

  defp maybe_put_store_true(body, false), do: body
  defp maybe_put_store_true(body, _store), do: Map.put(body, "store", true)

  defp default_store(model_name) do
    !ReqLLM.Providers.OpenAI.AdapterHelpers.codex_model?(model_name)
  end

  defp response_include(provider_opts, _model_name, true) do
    Enum.uniq(Keyword.get(provider_opts, :include, []) ++ @reasoning_encrypted_content_include)
  end

  defp response_include(provider_opts, model_name, _persistent) do
    cond do
      Keyword.has_key?(provider_opts, :include) ->
        provider_opts[:include]

      ReqLLM.Providers.OpenAI.AdapterHelpers.reasoning_model?(model_name) ->
        @reasoning_encrypted_content_include

      true ->
        nil
    end
  end

  defp encode_reasoning_details_from_message(
         %ReqLLM.Message{reasoning_details: nil},
         _target_provider
       ),
       do: []

  defp encode_reasoning_details_from_message(
         %ReqLLM.Message{reasoning_details: []},
         _target_provider
       ),
       do: []

  defp encode_reasoning_details_from_message(
         %ReqLLM.Message{reasoning_details: details},
         target_provider
       ) do
    details
    |> Enum.sort_by(& &1.index)
    |> Enum.flat_map(&encode_single_reasoning_detail(&1, target_provider))
  end

  defp encode_single_reasoning_detail(
         %ReqLLM.Message.ReasoningDetails{provider: provider} = detail,
         target_provider
       )
       when provider == target_provider and provider in @responses_item_providers do
    encode_responses_reasoning_detail(detail)
  end

  defp encode_single_reasoning_detail(
         %ReqLLM.Message.ReasoningDetails{provider: provider},
         target_provider
       ) do
    Logger.debug(
      "Skipping reasoning detail from provider #{inspect(provider)} for #{inspect(target_provider)} request"
    )

    []
  end

  defp encode_single_reasoning_detail(_, _target_provider), do: []

  defp encode_responses_reasoning_detail(detail) do
    item = %{"type" => "reasoning"}

    item =
      if detail.provider_data["id"] do
        Map.put(item, "id", detail.provider_data["id"])
      else
        item
      end

    item =
      if detail.signature do
        Map.put(item, "encrypted_content", detail.signature)
      else
        item
      end

    [Map.put(item, "summary", reasoning_summary_items(detail))]
  end

  defp reasoning_summary_items(%ReqLLM.Message.ReasoningDetails{
         provider_data: %{"summary" => parts}
       })
       when is_list(parts),
       do: parts

  defp reasoning_summary_items(%ReqLLM.Message.ReasoningDetails{text: text}) when is_binary(text),
    do: [%{"type" => "summary_text", "text" => text}]

  defp reasoning_summary_items(_detail), do: []

  # ========================================================================

  @impl true
  def attach_stream(model, context, opts, _finch_name) do
    base_headers = build_request_headers(model, opts) ++ [{"Accept", "text/event-stream"}]
    custom_headers = ReqLLM.Provider.Utils.extract_custom_headers(opts[:req_http_options])
    headers = base_headers ++ custom_headers

    base_url = ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI, model, opts)

    cleaned_opts =
      opts
      |> Keyword.delete(:finch_name)
      |> Keyword.delete(:compiled_schema)
      |> Keyword.put(:provider_options, Keyword.get(opts, :provider_options, []))
      |> Keyword.put(:stream, true)
      |> Keyword.put(:model, model.provider_model_id || model.id)
      |> Keyword.put(:context, context)
      |> Keyword.put(:base_url, base_url)
      |> Keyword.put(:req_llm_model, model)

    body = build_request_body(context, model.provider_model_id || model.id, cleaned_opts, nil)
    url = build_request_url(cleaned_opts)

    encoded = body |> ReqLLM.Schema.apply_property_ordering() |> Jason.encode!()
    {:ok, Finch.build(:post, url, headers, encoded)}
  rescue
    error ->
      {:error,
       ReqLLM.Error.API.Request.exception(
         reason: "Failed to build Responses API streaming request: #{Exception.message(error)}"
       )}
  end

  @impl true
  def attach_websocket_stream(model, context, opts) do
    headers = ReqLLM.Providers.OpenAI.WebSocket.headers(model, opts)
    url = ReqLLM.Providers.OpenAI.WebSocket.responses_url(model, opts)

    cleaned_opts =
      opts
      |> Keyword.delete(:finch_name)
      |> Keyword.delete(:compiled_schema)
      |> Keyword.put(:provider_options, Keyword.get(opts, :provider_options, []))
      |> Keyword.put(:stream, nil)
      |> Keyword.put(:responses_transport, :websocket)
      |> Keyword.put(:model, model.provider_model_id || model.id)
      |> Keyword.put(:context, context)
      |> Keyword.put(
        :base_url,
        ReqLLM.Provider.Options.effective_base_url(ReqLLM.Providers.OpenAI, model, opts)
      )
      |> Keyword.put(:req_llm_model, model)

    body = build_request_body(context, model.provider_model_id || model.id, cleaned_opts, nil)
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
         reason: "Failed to build Responses API websocket request: #{Exception.message(error)}"
       )}
  end

  defp access_programs!(opts, provider_opts) do
    selection =
      case Keyword.fetch(provider_opts, :access_programs) do
        :error -> Map.fetch(opts, :access_programs)
        value -> value
      end

    with {:ok, programs} <- selection,
         {:ok, normalized_programs} <- ReqLLM.Providers.OpenAI.validate_access_programs(programs) do
      normalized_programs
    else
      :error ->
        nil

      {:error, message} ->
        raise ReqLLM.Error.Invalid.Parameter,
          parameter: "invalid access_programs value, #{message}"
    end
  end

  # Extract the most recent response_id from assistant messages.
  # This should be the LAST assistant message, not specifically one with tool_calls.
  # The response_id creates a chain: A -> B -> C, and we need to continue from the
  # most recent response in the chain.
  defp extract_previous_response_id_from_context(context) do
    context.messages
    |> Enum.reverse()
    |> Enum.find_value(fn msg ->
      case msg do
        %{role: :assistant, metadata: %{response_id: id}} when is_binary(id) ->
          id

        _ ->
          nil
      end
    end)
  end

  # NOTE: find_pending_tool_call_ids/1 and extract_tool_outputs_from_messages/1
  # were removed. Tool outputs are now encoded inline in build_request_body/4
  # during the message reduce, ensuring every function_call in the input array
  # has a matching function_call_output. The previous approach only included
  # outputs from the most recent tool round, causing "No tool output found"
  # errors on multi-turn tool calling.

  defp encode_tool_outputs(outputs) when is_list(outputs) do
    Enum.map(outputs, fn output ->
      call_id = output[:call_id]
      raw_output = output[:output]

      output_string =
        cond do
          is_binary(raw_output) -> raw_output
          is_map(raw_output) or is_list(raw_output) -> Jason.encode!(raw_output)
          true -> to_string(raw_output)
        end

      %{
        "type" => "function_call_output",
        "call_id" => call_id,
        "output" => output_string
      }
    end)
  end

  defp ensure_deep_research_tools(tools, request) do
    case request_model(request) || lookup_request_model(request) do
      %LLMDB.Model{} = model ->
        maybe_ensure_deep_research_tools(tools, model)

      _ ->
        tools
    end
  end

  defp request_model(%Req.Request{} = request) do
    Req.Request.get_private(request, :req_llm_model) || request.options[:req_llm_model]
  end

  defp request_model(%{options: options}) do
    options[:req_llm_model]
  end

  defp request_model(_), do: nil

  defp request_provider(request) do
    case request_model(request) do
      %{provider: provider} when is_atom(provider) -> provider
      _other -> :openai
    end
  end

  defp lookup_request_model(request) do
    model_name = request.options[:model] || request.options[:id]

    if is_binary(model_name) and model_name != "" do
      case ReqLLM.model("openai:#{model_name}") do
        {:ok, model} -> model
        _ -> nil
      end
    else
      nil
    end
  end

  defp maybe_ensure_deep_research_tools(tools, model) do
    category = get_in(model, [Access.key(:extra, %{}), :category])

    case category do
      "deep_research" ->
        ensure_deep_research_tool_present(tools)

      _ ->
        tools
    end
  end

  defp ensure_deep_research_tool_present(nil) do
    Logger.info("Auto-injecting web_search tool for deep research model (no tools provided)")

    [%{"type" => "web_search"}]
  end

  defp ensure_deep_research_tool_present(tools) when is_list(tools) do
    deep_tools = ["web_search", "web_search_preview", "mcp", "file_search"]

    has_deep_tool? =
      Enum.any?(tools, fn t ->
        t["type"] in deep_tools or (is_map(t) and Map.get(t, :type) in deep_tools)
      end)

    if has_deep_tool? do
      tools
    else
      Logger.info(
        "Auto-injecting web_search tool for deep research model (tools: #{inspect(Enum.map(tools, & &1["type"]))})"
      )

      [%{"type" => "web_search"} | tools]
    end
  end

  defp reasoning_input(opts_map, provider_opts) do
    effort = opts_map[:reasoning_effort]
    summary = provider_opts[:reasoning_summary]
    context = provider_opts[:reasoning_context]

    cond do
      is_nil(effort) and is_nil(summary) and is_nil(context) -> nil
      is_nil(summary) and is_nil(context) -> effort
      true -> %{effort: effort, summary: summary, context: context}
    end
  end

  defp encode_reasoning(nil), do: nil

  defp encode_reasoning(effort) when is_atom(effort),
    do: %{"effort" => Atom.to_string(effort)}

  defp encode_reasoning(effort) when is_binary(effort), do: %{"effort" => effort}

  defp encode_reasoning(%{effort: effort, summary: summary} = input) do
    %{}
    |> maybe_put_reasoning_key("effort", encode_reasoning_value(effort))
    |> maybe_put_reasoning_key("summary", encode_reasoning_value(summary))
    |> maybe_put_reasoning_key("context", encode_reasoning_value(input[:context]))
    |> case do
      empty when map_size(empty) == 0 -> nil
      reasoning -> reasoning
    end
  end

  defp encode_reasoning(_), do: nil

  defp encode_context_management(entries) when is_list(entries) and entries != [] do
    Enum.map(entries, &ToolEncoder.stringify_keys(Map.new(&1)))
  end

  defp encode_context_management(_), do: nil

  defp encode_reasoning_value(nil), do: nil
  defp encode_reasoning_value(value) when is_atom(value), do: Atom.to_string(value)
  defp encode_reasoning_value(value) when is_binary(value), do: value
  defp encode_reasoning_value(_), do: nil

  defp maybe_put_reasoning_key(map, _key, nil), do: map
  defp maybe_put_reasoning_key(map, key, value), do: Map.put(map, key, value)

  @doc false
  def encode_text_format(response_format, verbosity \\ nil)

  def encode_text_format(nil, nil), do: nil

  def encode_text_format(nil, verbosity) do
    %{"verbosity" => normalize_verbosity(verbosity)}
  end

  def encode_text_format(response_format, verbosity) when is_map(response_format) do
    response_format = ToolEncoder.stringify_keys(response_format)
    type = response_format["type"]

    base =
      case type do
        "json_schema" ->
          json_schema = ToolEncoder.stringify_keys(response_format["json_schema"])
          schema = ReqLLM.Schema.to_json(json_schema["schema"])

          %{
            "format" => %{
              "type" => "json_schema",
              "name" => json_schema["name"],
              "strict" => json_schema["strict"],
              "schema" => schema
            }
          }

        _ ->
          %{}
      end

    case {base, verbosity} do
      {b, nil} when map_size(b) == 0 -> nil
      {b, v} when map_size(b) == 0 -> %{"verbosity" => normalize_verbosity(v)}
      {b, nil} -> b
      {b, v} -> Map.put(b, "verbosity", normalize_verbosity(v))
    end
  end

  defp normalize_verbosity(v) when is_atom(v), do: Atom.to_string(v)
  defp normalize_verbosity(v) when is_binary(v), do: v

  defp decode_responses_success({req, resp}) do
    body = ReqLLM.Provider.Utils.ensure_parsed_body(resp.body)
    usage_data = Usage.response_usage(body)

    output_segments = body["output"] || []
    model = response_materialization_model(req, body)

    text = ResponseDecoder.aggregate_output_segments(body, output_segments)

    thinking =
      ResponseDecoder.aggregate_reasoning_segments(
        ReqLLM.Providers.OpenAI.MultiAgent.rendered_items(output_segments)
      )

    tool_calls = ResponseDecoder.extract_tool_calls_from_segments(output_segments)

    reasoning_details =
      ResponseDecoder.extract_reasoning_details_from_segments(output_segments, model.provider)

    code_interpreter_items = ResponseDecoder.extract_code_interpreter_items(output_segments)

    base_usage = Usage.response_token_usage(usage_data)

    usage = Usage.normalize_responses_usage(base_usage, body)

    refusals = ResponseDecoder.extract_refusals_from_segments(output_segments)

    finish_reason =
      ResponseDecoder.determine_finish_reason(
        body,
        Enum.reject(tool_calls, &ReqLLM.ToolCall.builtin?/1),
        refusals
      )

    message_metadata =
      body["id"]
      |> ResponseDecoder.build_message_metadata(output_segments)
      |> ResponseDecoder.put_output_replay(
        output_segments,
        model.provider,
        PersistentReasoning.replay?(body, req.options)
      )

    {object, object_meta} =
      ResponseDecoder.maybe_extract_object(req, text, tool_calls, refusals) || {nil, %{}}

    # Stamp `api_type` so Azure Responses (which calls this decoder
    # directly via `Azure.ResponsesAPI.parse_response/3`, bypassing the
    # OpenAI dispatcher) also surfaces `openai.api.type` on OTel spans.
    # The dispatcher's `has_api_type?/1` guard prevents double-stamping
    # when the OpenAI path runs through it.
    base_provider_meta =
      body
      |> Map.drop(["id", "model", "output_text", "output", "usage"])
      |> Map.put("api_type", "responses")

    provider_meta =
      base_provider_meta
      |> Map.merge(object_meta)
      |> ResponseDecoder.put_code_interpreter_meta(code_interpreter_items)
      |> ResponseDecoder.put_annotations_meta(
        ResponseDecoder.extract_annotations_from_segments(output_segments)
      )
      |> ResponseDecoder.put_refusals_meta(refusals)

    ctx = req.options[:context] || %ReqLLM.Context{messages: []}
    text_chunks = ResponseDecoder.buffered_text_chunks(text, output_segments)

    chunks =
      if Map.has_key?(message_metadata, :responses_replay) or
           Enum.any?(output_segments, &tool_search_item?/1) do
        ResponseDecoder.buffered_ordered_chunks(output_segments, model.provider)
      else
        ResponseDecoder.buffered_response_chunks(
          text_chunks,
          thinking,
          tool_calls,
          reasoning_details
        )
      end

    metadata = %{
      response_id: body["id"] || "unknown",
      response_model: body["model"] || req.options[:model],
      message_metadata: message_metadata,
      object: object,
      usage: usage,
      finish_reason: finish_reason,
      provider_meta: provider_meta
    }

    case ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder.build_buffered_response(
           chunks,
           metadata,
           context: ctx,
           model: model
         ) do
      {:ok, response} -> {req, %{resp | body: response}}
      {:error, error} -> {req, error}
    end
  end

  defp tool_search_item?(%{"type" => type}), do: type in @tool_search_item_types
  defp tool_search_item?(_segment), do: false

  defp response_materialization_model(req, body) do
    request_model(req) ||
      %LLMDB.Model{
        provider: :openai,
        id: body["model"] || req.options[:model] || req.options[:id] || "unknown"
      }
  end

  @doc false
  def build_responses_body_from_chunks(chunks, model) do
    state =
      Enum.reduce(
        chunks,
        %{
          text: "",
          reasoning: "",
          tool_calls: %{},
          tool_call_order: [],
          usage: nil,
          finish_reason: nil,
          response_id: nil
        },
        &accumulate_chunk_to_state/2
      )

    output_segments = []

    output_segments =
      if state.reasoning == "" do
        output_segments
      else
        [
          %{
            "type" => "reasoning",
            "content" => [%{"type" => "text", "text" => state.reasoning}]
          }
          | output_segments
        ]
      end

    tool_segments =
      Enum.map(state.tool_call_order, fn key ->
        tc = state.tool_calls[key]

        %{
          "type" => "function_call",
          "id" => tc.id || "call_#{key}",
          "name" => tc.name || "unknown",
          "arguments" => tc.arguments || "{}"
        }
        |> ReqLLM.Providers.OpenAI.Astra.put_async(tc)
      end)

    output_segments = output_segments ++ tool_segments

    response_id = state.response_id || "resp_stream_#{System.unique_integer([:positive])}"

    body = %{
      "id" => response_id,
      "model" => model,
      "status" => if(state.finish_reason == :stop, do: "completed", else: "incomplete"),
      "output" => output_segments
    }

    body =
      if state.text == "" do
        body
      else
        Map.put(body, "output_text", state.text)
      end

    body =
      if state.usage do
        Map.put(body, "usage", state.usage)
      else
        body
      end

    body
  end

  defp accumulate_chunk_to_state(%ReqLLM.StreamChunk{type: :content, text: text}, state) do
    %{state | text: state.text <> text}
  end

  defp accumulate_chunk_to_state(%ReqLLM.StreamChunk{type: :thinking, text: text}, state) do
    %{state | reasoning: state.reasoning <> text}
  end

  defp accumulate_chunk_to_state(%ReqLLM.StreamChunk{type: :tool_call} = chunk, state) do
    # Get tool call ID from metadata
    tool_id = chunk.metadata[:id] || chunk.metadata[:call_id]
    key = chunk.metadata[:index] || tool_id || 0

    existing = Map.get(state.tool_calls, key, %{})

    updated =
      %{
        id: tool_id || existing[:id],
        name: chunk.name || existing[:name],
        arguments: merge_tool_arguments(existing[:arguments], chunk.arguments)
      }
      |> Map.merge(ReqLLM.Providers.OpenAI.Astra.async_metadata(chunk.metadata))

    order =
      if key in state.tool_call_order,
        do: state.tool_call_order,
        else: state.tool_call_order ++ [key]

    %{state | tool_calls: Map.put(state.tool_calls, key, updated), tool_call_order: order}
  end

  defp accumulate_chunk_to_state(%ReqLLM.StreamChunk{type: :meta, metadata: meta}, state) do
    state
    |> maybe_put_usage(meta[:usage])
    |> maybe_put_finish(meta[:finish_reason])
    |> maybe_put_response_id(meta[:response_id])
    |> maybe_put_tool_metadata(meta[:tool_call_metadata])
  end

  defp accumulate_chunk_to_state(_chunk, state), do: state

  defp maybe_put_tool_metadata(state, %{index: index, metadata: metadata}) do
    case Map.fetch(state.tool_calls, index) do
      {:ok, call} ->
        %{state | tool_calls: Map.put(state.tool_calls, index, Map.merge(call, metadata))}

      :error ->
        state
    end
  end

  defp maybe_put_tool_metadata(state, _metadata), do: state

  defp merge_tool_arguments(nil, new), do: new
  defp merge_tool_arguments(existing, nil), do: existing

  defp merge_tool_arguments(existing, new) when is_binary(existing) and is_binary(new) do
    existing <> new
  end

  defp merge_tool_arguments(existing, new) when is_map(new) do
    merge_tool_arguments(existing, Jason.encode!(new))
  end

  defp merge_tool_arguments(existing, _new), do: existing

  defp maybe_put_usage(state, nil), do: state

  defp maybe_put_usage(state, usage) do
    normalized =
      Map.update(
        usage,
        :reasoning_tokens,
        usage[:reasoning] || usage[:thinking_tokens] || 0,
        & &1
      )

    %{state | usage: normalized}
  end

  defp maybe_put_finish(state, nil), do: state
  defp maybe_put_finish(state, reason), do: %{state | finish_reason: reason}

  defp maybe_put_response_id(state, nil), do: state
  defp maybe_put_response_id(state, id), do: %{state | response_id: id}
end

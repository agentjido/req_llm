defmodule ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseDecoder do
  @moduledoc false

  alias ReqLLM.Providers.OpenAI.ResponsesAPI.Shared

  import ReqLLM.Providers.OpenAI.ResponsesAPI.Shared,
    only: [request_model: 1, stringify_keys: 1, valid_assistant_phase?: 1]

  import ReqLLM.Providers.OpenAI.ResponsesAPI.Usage,
    only: [
      determine_finish_reason: 3,
      normalize_responses_usage: 2,
      response_token_usage: 1,
      response_usage: 1
    ]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse

  @tool_call_atom_keys %{
    "web_search_call" => :web_search_call,
    "web_search_preview_call" => :web_search_preview_call,
    "file_search_call" => :file_search_call,
    "mcp_call" => :mcp_call,
    "x_search_call" => :x_search_call
  }
  @assistant_phases ["commentary", "final_answer"]
  @message_text_types ["output_text", "text", "refusal"]
  @tool_search_item_types Shared.tool_search_types()
  @full_replay_item_types Shared.full_replay_types()
  @replayed_item_types Shared.replayed_item_types()
  @summary_part_separator "\n\n"

  @spec decode_response(Request.t(), HTTPResponse.t()) ::
          {:ok, ReqLLM.Response.t()} | {:error, Exception.t()}
  def decode_response(%Request{} = req, %HTTPResponse{status: status} = resp)
      when status in 200..299 do
    decode_body(resp.body, request_model(req), request: req)
  end

  def decode_response(%Request{} = _req, %HTTPResponse{status: status} = resp) do
    {:error,
     ReqLLM.HTTP.ErrorMapping.api_response(
       "OpenAI Responses API error",
       status,
       resp.body,
       headers: HTTPResponse.take_headers(resp, ["retry-after"])
     )}
  end

  @spec decode_body(term(), LLMDB.Model.t() | nil, keyword() | map()) ::
          {:ok, ReqLLM.Response.t()} | {:error, Exception.t()}
  def decode_body(body, model, opts \\ []) do
    parsed_body = ReqLLM.Provider.Utils.ensure_parsed_body(body)
    opts_map = normalize_decode_opts(opts)
    request_ctx = build_request_context(model, opts, opts_map)

    resolved_model =
      case model do
        %LLMDB.Model{} = llm_model -> llm_model
        _ -> response_materialization_model(request_ctx, parsed_body)
      end

    context =
      Map.get(opts_map, :context) ||
        request_field(request_ctx, :context, %ReqLLM.Context{messages: []})

    case ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder.from_buffered(
           parsed_body,
           resolved_model,
           request: request_ctx,
           context: context
         ) do
      {:ok, reduction} ->
        ReqLLM.Providers.OpenAI.ResponsesAPI.ResponseBuilder.to_response(reduction, [])

      {:error, _reason} = error ->
        error
    end
  end

  defp build_request_context(model, opts, opts_map) do
    case Map.get(opts_map, :request) do
      %Request{} = req ->
        req

      _ ->
        model_id =
          case model do
            %LLMDB.Model{id: id} -> id
            _ -> nil
          end

        %{
          options: Map.put_new(opts_map, :model, model_id),
          private: %{
            req_llm_model: model,
            operation: opts_map[:operation],
            context: opts_map[:context],
            options: opts
          }
        }
    end
  end

  defp normalize_decode_opts(opts) when is_list(opts), do: Map.new(opts)
  defp normalize_decode_opts(opts) when is_map(opts), do: opts
  defp normalize_decode_opts(_opts), do: %{}

  defp maybe_put_summary_parts(provider_data, parts) when is_list(parts) and parts != [],
    do: Map.put(provider_data, "summary", parts)

  defp maybe_put_summary_parts(provider_data, _parts), do: provider_data

  @doc false
  def provider_block_chunk(item, provider) do
    ReqLLM.StreamChunk.content_part(
      ReqLLM.Message.ContentPart.provider_block(provider, stringify_keys(item))
    )
  end

  @doc false
  def put_output_replay(metadata, [], _provider, _persistent), do: metadata

  def put_output_replay(metadata, segments, provider, persistent) do
    if persistent or Enum.any?(segments, &(&1["type"] in @full_replay_item_types)) or
         ReqLLM.Providers.OpenAI.MultiAgent.attributed?(segments) do
      Map.put(metadata, :responses_replay, %{provider: provider, items: segments})
    else
      metadata
    end
  end

  @doc false
  def message_item_text(%{"content" => content}) when is_list(content) do
    content
    |> Enum.filter(&(&1["type"] in @message_text_types))
    |> Enum.map_join("", &extract_text_field/1)
  end

  def message_item_text(%{content: content}) when is_list(content) do
    content
    |> Enum.filter(&((Map.get(&1, :type) || Map.get(&1, "type")) in @message_text_types))
    |> Enum.map_join("", &extract_text_field/1)
  end

  def message_item_text(_), do: ""

  # A call to a function that tool search loaded carries the namespace it was
  # loaded under: the namespace's name, or the function's own name when it has
  # none. Once the search items are replayed, the API rejects the call unless
  # the namespace comes back with it.
  defp namespace_metadata(item) do
    case item["namespace"] || item[:namespace] do
      namespace when is_binary(namespace) and namespace != "" -> %{namespace: namespace}
      _ -> %{}
    end
  end

  @doc false
  def function_call_item_metadata(item) do
    item
    |> ReqLLM.Providers.OpenAI.Astra.async_metadata()
    |> Map.merge(namespace_metadata(item))
  end

  @spec buffered_output(map(), LLMDB.Model.t(), Request.t() | map()) ::
          {[ReqLLM.StreamChunk.t()], map()}
  def buffered_output(body, model, req) do
    usage_data = response_usage(body)
    output_segments = body["output"] || []

    text = aggregate_output_segments(body, output_segments)

    thinking =
      aggregate_reasoning_segments(
        ReqLLM.Providers.OpenAI.MultiAgent.rendered_items(output_segments)
      )

    tool_calls = extract_tool_calls_from_segments(output_segments)
    reasoning_details = extract_reasoning_details_from_segments(output_segments, model.provider)
    code_interpreter_items = extract_code_interpreter_items(output_segments)

    base_usage = response_token_usage(usage_data)

    usage = normalize_responses_usage(base_usage, body)

    refusals = extract_refusals_from_segments(output_segments)

    finish_reason =
      determine_finish_reason(
        body,
        Enum.reject(tool_calls, &ReqLLM.ToolCall.builtin?/1),
        refusals
      )

    message_metadata =
      body["id"]
      |> build_message_metadata(output_segments)
      |> put_output_replay(
        output_segments,
        model.provider,
        ReqLLM.Providers.OpenAI.PersistentReasoning.replay?(body, req.options)
      )

    {object, object_meta} = maybe_extract_object(req, text, tool_calls, refusals) || {nil, %{}}

    base_provider_meta =
      body
      |> Map.drop(["id", "model", "output_text", "output", "usage"])
      |> Map.put("api_type", "responses")

    provider_meta =
      base_provider_meta
      |> Map.merge(object_meta)
      |> put_code_interpreter_meta(code_interpreter_items)
      |> put_annotations_meta(extract_annotations_from_segments(output_segments))
      |> put_refusals_meta(refusals)

    text_chunks = buffered_text_chunks(text, output_segments)

    chunks =
      if Map.has_key?(message_metadata, :responses_replay) or
           Enum.any?(output_segments, &tool_search_item?/1) do
        buffered_ordered_chunks(output_segments, model.provider)
      else
        buffered_response_chunks(text_chunks, thinking, tool_calls, reasoning_details)
      end

    metadata = %{
      response_id: body["id"] || "unknown",
      response_model: body["model"] || request_field(req, :model),
      message_metadata: message_metadata,
      object: object,
      usage: usage,
      finish_reason: finish_reason,
      provider_meta: provider_meta
    }

    {chunks, metadata}
  end

  defp tool_search_item?(%{"type" => type}), do: type in @tool_search_item_types
  defp tool_search_item?(_segment), do: false

  # Builds the message content in output order, so an item that must be
  # replayed in place, such as a compaction or tool search item, keeps its
  # position among the text and reasoning around it.
  defp buffered_ordered_chunks(segments, provider) do
    {content_chunks, _has_summary} =
      Enum.map_reduce(ReqLLM.Providers.OpenAI.MultiAgent.rendered_items(segments), false, fn
        %{"type" => type} = item, has_summary when type in @replayed_item_types ->
          {[provider_block_chunk(item, provider)], has_summary}

        item, has_summary ->
          summary = extract_reasoning_summary([item])
          thinking = aggregate_reasoning_segments([item])

          thinking =
            if has_summary and summary != nil,
              do: @summary_part_separator <> thinking,
              else: thinking

          chunks =
            buffered_response_chunks(
              buffered_text_chunks(aggregate_output_segments(%{}, [item]), [item]),
              thinking,
              [],
              []
            )

          {chunks, has_summary or summary != nil}
      end)

    List.flatten(content_chunks) ++
      buffered_response_chunks(
        [],
        "",
        extract_tool_calls_from_segments(segments),
        extract_reasoning_details_from_segments(segments, provider)
      )
  end

  defp buffered_text_chunks(text, output_segments) do
    message_segments =
      output_segments
      |> ReqLLM.Providers.OpenAI.MultiAgent.rendered_items()
      |> Enum.filter(&assistant_message_segment?/1)
      |> dedupe_phased_messages()

    cond do
      Enum.any?(message_segments, &valid_assistant_phase?(&1["phase"])) ->
        phased_text_chunks(message_segments) ++
          direct_text_chunks(extract_direct_output_text(output_segments))

      text == "" ->
        []

      true ->
        [ReqLLM.StreamChunk.text(text)]
    end
  end

  defp phased_text_chunks(message_segments) do
    Enum.flat_map(message_segments, fn segment ->
      case message_item_text(segment) do
        "" ->
          []

        text ->
          part = ReqLLM.Message.ContentPart.text(text, segment_phase_metadata(segment))
          [ReqLLM.StreamChunk.content_part(part)]
      end
    end)
  end

  defp segment_phase_metadata(%{"phase" => phase}) when phase in @assistant_phases,
    do: %{phase: phase}

  defp segment_phase_metadata(_segment), do: %{}

  defp direct_text_chunks(nil), do: []

  defp direct_text_chunks(text),
    do: [ReqLLM.StreamChunk.content_part(ReqLLM.Message.ContentPart.text(text))]

  defp buffered_response_chunks(text_chunks, thinking, tool_calls, reasoning_details) do
    thinking_chunks = if thinking == "", do: [], else: [ReqLLM.StreamChunk.thinking(thinking)]

    tool_chunks =
      tool_calls
      |> Enum.with_index()
      |> Enum.map(&buffered_tool_call_chunk/1)

    reasoning_chunks =
      if reasoning_details == [] do
        []
      else
        [ReqLLM.StreamChunk.meta(%{reasoning_details: reasoning_details})]
      end

    thinking_chunks ++ text_chunks ++ tool_chunks ++ reasoning_chunks
  end

  defp buffered_tool_call_chunk({%ReqLLM.ToolCall{} = tool_call, index}) do
    metadata =
      %{id: tool_call.id, index: index, buffered_arguments: ReqLLM.ToolCall.args_json(tool_call)}
      |> Map.merge(ReqLLM.ToolCall.metadata(tool_call))
      |> ReqLLM.ToolCall.put_builtin_flag(ReqLLM.ToolCall.builtin?(tool_call))

    ReqLLM.StreamChunk.tool_call(ReqLLM.ToolCall.name(tool_call), %{}, metadata)
  end

  defp response_materialization_model(req, body) do
    request_model(req) ||
      %LLMDB.Model{
        provider: :openai,
        id: body["model"] || request_field(req, :model) || request_field(req, :id) || "unknown"
      }
  end

  defp build_message_metadata(response_id, output_segments) do
    %{response_id: response_id}
    |> Map.merge(extract_assistant_phase_metadata(output_segments))
  end

  defp maybe_extract_object(_req, _text, _tool_calls, [_ | _]), do: nil

  defp maybe_extract_object(req, text, tool_calls, _refusals) do
    case request_field(req, :operation) do
      :object ->
        compiled_schema = request_field(req, :compiled_schema)
        extract_opts = request_extract_opts(req)

        case extract_object_payload(text, tool_calls, extract_opts) do
          {:ok, parsed_object} when is_map(parsed_object) ->
            case validate_object(parsed_object, compiled_schema) do
              {:ok, _} -> {parsed_object, %{}}
              {:error, reason} -> {nil, %{object_parse_error: reason}}
            end

          {:ok, _} ->
            {nil, %{object_parse_error: :not_an_object}}

          {:error, reason} ->
            {nil, %{object_parse_error: reason}}

          :none ->
            {nil, %{}}
        end

      _ ->
        nil
    end
  end

  defp request_field(req, key, default \\ nil)

  defp request_field(%Request{} = req, key, default) do
    Request.get_private(req, key) || Request.get_option(req, key, default)
  end

  defp request_field(%{private: private, options: options}, key, default)
       when is_map(private) and is_map(options) do
    Map.get(private, key) || Map.get(options, key, default)
  end

  defp request_field(%{options: options}, key, default) when is_map(options) do
    Map.get(options, key, default)
  end

  defp request_field(_req, _key, default), do: default

  defp request_extract_opts(%Request{private: private, options: options}) do
    Map.get(private, :options) || options
  end

  defp request_extract_opts(%{private: private, options: options}) when is_map(private) do
    Map.get(private, :options) || options
  end

  defp request_extract_opts(%{options: options}), do: options
  defp request_extract_opts(_req), do: %{}

  defp extract_object_payload(text, _tool_calls, opts) when is_binary(text) and text != "" do
    case ReqLLM.JSON.decode(text, opts) do
      {:ok, parsed_object} -> {:ok, parsed_object}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp extract_object_payload(_text, tool_calls, opts) do
    case Enum.find(tool_calls, &ReqLLM.ToolCall.matches_name?(&1, "structured_output")) do
      nil ->
        :none

      tool_call ->
        case ReqLLM.ToolCall.args_map(tool_call, opts) do
          nil -> {:error, :invalid_json}
          parsed_object -> {:ok, parsed_object}
        end
    end
  end

  defp validate_object(object, compiled_schema_result) when not is_nil(compiled_schema_result) do
    case compiled_schema_result do
      %{compiled: nil} ->
        {:ok, object}

      %{compiled: compiled} when not is_nil(compiled) ->
        keyword_data =
          object
          |> Enum.map(fn {k, v} ->
            key = if is_binary(k), do: String.to_existing_atom(k), else: k
            {key, deep_atomize_keys(v)}
          end)

        case NimbleOptions.validate(keyword_data, compiled) do
          {:ok, _validated} -> {:ok, object}
          {:error, _} -> {:error, :validation_failed}
        end

      _ ->
        {:ok, object}
    end
  rescue
    ArgumentError ->
      {:error, :invalid_keys}
  end

  defp validate_object(object, nil), do: {:ok, object}

  defp deep_atomize_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      key = if is_binary(k), do: String.to_existing_atom(k), else: k
      {key, deep_atomize_keys(v)}
    end)
  end

  defp deep_atomize_keys(list) when is_list(list), do: Enum.map(list, &deep_atomize_keys/1)
  defp deep_atomize_keys(value), do: value

  defp aggregate_output_segments(body, segments) do
    body =
      if ReqLLM.Providers.OpenAI.MultiAgent.attributed?(segments),
        do: Map.delete(body, "output_text"),
        else: body

    segments = ReqLLM.Providers.OpenAI.MultiAgent.rendered_items(segments)

    texts = [
      body["output_text"],
      extract_from_message_segments(segments),
      extract_direct_output_text(segments)
    ]

    texts
    |> Enum.reject(&is_nil/1)
    |> Enum.join()
  end

  defp extract_from_message_segments(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "message"))
    |> dedupe_phased_messages()
    |> Enum.flat_map(fn seg ->
      (seg["content"] || [])
      |> Enum.filter(&(&1["type"] in @message_text_types))
      |> Enum.map(&extract_text_field/1)
    end)
    |> Enum.join()
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp dedupe_phased_messages([
         %{"phase" => "commentary", "content" => content} = commentary,
         %{"phase" => "final_answer", "content" => content} | rest
       ]) do
    [%{commentary | "phase" => "final_answer"} | rest]
  end

  defp dedupe_phased_messages(messages), do: messages

  @doc false
  def extract_assistant_phase_metadata(segments) when is_list(segments) do
    message_segments =
      segments
      |> Enum.filter(&assistant_message_segment?/1)
      |> dedupe_phased_messages()

    if message_segments != [] and
         Enum.all?(message_segments, &valid_assistant_phase?(Map.get(&1, "phase"))) do
      phase_items =
        message_segments
        |> Enum.map(&phase_item_from_segment/1)
        |> Enum.reject(&is_nil/1)

      case phase_items do
        [] ->
          %{}

        [%{"phase" => phase}] ->
          %{phase: phase}

        items ->
          %{phase_items: items}
      end
    else
      %{}
    end
  end

  def extract_assistant_phase_metadata(_), do: %{}

  defp assistant_message_segment?(%{"type" => "message"}), do: true
  defp assistant_message_segment?(_), do: false

  defp phase_item_from_segment(segment) when is_map(segment) do
    content = normalize_phase_item_content(segment["content"])

    if content == [] do
      nil
    else
      %{"phase" => segment["phase"], "content" => content}
    end
  end

  defp extract_direct_output_text(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "output_text"))
    |> Enum.map_join("", &extract_text_field/1)
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_text_field(%{"text" => text}) when is_binary(text), do: text
  defp extract_text_field(%{"content" => content}) when is_binary(content), do: content

  defp extract_text_field(%{"type" => "refusal", "refusal" => refusal}) when is_binary(refusal),
    do: refusal

  defp extract_text_field(_), do: ""

  @doc false
  def normalize_phase_item_content(content) when is_list(content) do
    Enum.flat_map(content, fn
      %ReqLLM.Message.ContentPart{type: :text, text: text} when is_binary(text) and text != "" ->
        [%{"type" => "output_text", "text" => text}]

      %{type: :text, text: text} when is_binary(text) and text != "" ->
        [%{"type" => "output_text", "text" => text}]

      %{"type" => type} = part when type in @message_text_types ->
        text = extract_text_field(part)

        if text == "" do
          []
        else
          [%{"type" => "output_text", "text" => text}]
        end

      _ ->
        []
    end)
  end

  def normalize_phase_item_content(_), do: []

  defp aggregate_reasoning_segments(segments) do
    reasoning_parts = [
      extract_reasoning_summary(segments),
      extract_reasoning_content(segments)
    ]

    reasoning_parts
    |> Enum.reject(&is_nil/1)
    |> Enum.join()
  end

  defp extract_reasoning_summary(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "reasoning"))
    |> Enum.map(& &1["summary"])
    |> Enum.map(&extract_summary_text/1)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(@summary_part_separator)
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_reasoning_content(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "reasoning"))
    |> Enum.flat_map(fn seg ->
      (seg["content"] || [])
      |> Enum.map(& &1["text"])
      |> Enum.reject(&is_nil/1)
    end)
    |> Enum.join()
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_tool_calls_from_segments(segments) do
    Enum.flat_map(segments, fn
      %{"type" => "function_call"} = seg ->
        [function_call_segment_to_tool_call(seg)]

      %{"type" => type} = seg when is_binary(type) ->
        if Map.has_key?(@tool_call_atom_keys, type),
          do: [builtin_call_segment_to_tool_call(seg, type)],
          else: []

      _ ->
        []
    end)
  end

  defp function_call_segment_to_tool_call(seg) do
    args_json = normalize_arguments_json(seg["arguments"])
    id = seg["call_id"] || seg["id"]
    name = seg["name"] || "unknown"

    ReqLLM.ToolCall.new(id, name, args_json)
    |> ReqLLM.ToolCall.put_metadata(function_call_item_metadata(seg))
    |> ReqLLM.ToolCall.put_metadata(ReqLLM.Providers.OpenAI.MultiAgent.metadata(seg))
  end

  defp builtin_call_segment_to_tool_call(seg, type) do
    id = seg["id"] || seg["call_id"]

    args_json =
      seg
      |> Map.drop(["id", "call_id", "type", "status"])
      |> Jason.encode!()

    ReqLLM.ToolCall.new_builtin(id, type, args_json)
    |> ReqLLM.ToolCall.put_metadata(builtin_status_metadata(seg))
    |> ReqLLM.ToolCall.put_metadata(ReqLLM.Providers.OpenAI.MultiAgent.metadata(seg))
  end

  # The provider's terminal status for a builtin call (`completed`,
  # `failed`, `incomplete`). It stays off the wire arguments — the item is
  # not replayable anyway — and rides on the tool call's metadata so the
  # OTel bridge can tell a failed web search from one that found nothing.
  @doc false
  def builtin_status_metadata(item) do
    case item["status"] || item[:status] do
      status when is_binary(status) -> %{status: status}
      _ -> %{}
    end
  end

  @doc false
  def extract_reasoning_details_from_segments(segments, provider) do
    segments
    |> Enum.filter(&(&1["type"] == "reasoning"))
    |> Enum.with_index()
    |> Enum.map(fn {seg, index} ->
      summary_text = extract_summary_text(seg["summary"])

      %ReqLLM.Message.ReasoningDetails{
        text: summary_text,
        signature: seg["encrypted_content"],
        encrypted?: seg["encrypted_content"] != nil,
        provider: provider,
        format: "openai-responses-v1",
        index: index,
        provider_data:
          %{"id" => seg["id"], "type" => "reasoning"}
          |> maybe_put_summary_parts(seg["summary"])
      }
    end)
  end

  defp extract_summary_text(nil), do: nil
  defp extract_summary_text(summary) when is_binary(summary), do: summary

  defp extract_summary_text(summary) when is_list(summary) do
    summary
    |> Enum.filter(&(&1["type"] == "summary_text"))
    |> Enum.map(& &1["text"])
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(@summary_part_separator)
    |> case do
      "" -> nil
      text -> text
    end
  end

  defp extract_summary_text(_), do: nil

  @doc false
  def extract_code_interpreter_items(segments) when is_list(segments) do
    Enum.filter(segments, &code_interpreter_item?/1)
  end

  def extract_code_interpreter_items(_), do: []

  @doc false
  def code_interpreter_item?(%{"type" => "code_interpreter" <> _}), do: true
  def code_interpreter_item?(%{type: "code_interpreter" <> _}), do: true
  def code_interpreter_item?(_), do: false

  @doc false
  def put_code_interpreter_meta(provider_meta, []), do: provider_meta

  def put_code_interpreter_meta(provider_meta, items) when is_list(items) do
    Map.put(provider_meta, "code_interpreter", %{"items" => items})
  end

  @doc false
  def extract_annotations_from_segments(segments) when is_list(segments) do
    segments
    |> Enum.filter(&(&1["type"] == "message"))
    |> Enum.flat_map(fn seg ->
      (seg["content"] || [])
      |> Enum.filter(&(is_map(&1) and &1["type"] in ["output_text", "text"]))
      |> Enum.flat_map(&ReqLLM.Provider.Defaults.normalize_openai_annotations(&1["annotations"]))
    end)
  end

  def extract_annotations_from_segments(_), do: []

  @doc false
  def put_annotations_meta(provider_meta, []), do: provider_meta

  def put_annotations_meta(provider_meta, annotations) when is_list(annotations) do
    Map.put(provider_meta, "annotations", annotations)
  end

  @doc false
  def extract_refusals_from_segments(segments) when is_list(segments) do
    for %{"type" => "message"} = segment <- segments,
        ReqLLM.Providers.OpenAI.MultiAgent.root_item?(segment),
        %{"type" => "refusal", "refusal" => refusal} <- segment["content"] || [],
        is_binary(refusal) and refusal != "",
        do: refusal
  end

  def extract_refusals_from_segments(_), do: []

  @doc false
  def put_refusals_meta(provider_meta, []), do: provider_meta

  def put_refusals_meta(provider_meta, refusals) when is_list(refusals) do
    Map.put(provider_meta, "refusals", refusals)
  end

  defp normalize_arguments_json(nil), do: "{}"
  defp normalize_arguments_json(""), do: "{}"

  defp normalize_arguments_json(json) when is_binary(json) do
    trimmed = String.trim(json)

    case Jason.decode(trimmed) do
      {:ok, _} -> trimmed
      {:error, _} -> trimmed
    end
  end

  defp normalize_arguments_json(_), do: "{}"
end

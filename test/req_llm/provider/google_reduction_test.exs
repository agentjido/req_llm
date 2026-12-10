defmodule ReqLLM.Test.GoogleReduction.OldBuilder do
  @moduledoc """
  The `ReqLLM.Providers.Google.ResponseBuilder` body before roadmap step
  V2-09C, kept as the reference for the reduction equality test.
  """

  @behaviour ReqLLM.Provider.ResponseBuilder

  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Providers.Google.InteractionsAPI
  alias ReqLLM.Providers.Google.ToolHistory
  alias ReqLLM.StreamChunk

  @impl true
  def build_response(chunks, metadata, opts) do
    has_tool_calls? = Enum.any?(chunks, &tool_call_chunk?/1)

    metadata =
      if has_tool_calls? and finish_reason_is_stop?(metadata[:finish_reason]) do
        Map.put(metadata, :finish_reason, :tool_calls)
      else
        metadata
      end

    normalized_chunks = preserve_signed_text_parts(chunks)

    with {:ok, response} <-
           DefaultBuilder.build_response(normalized_chunks, metadata, opts) do
      response = maybe_preserve_interactions_content_order(response, normalized_chunks, metadata)
      reasoning_details = extract_google_reasoning_details(chunks)
      response_with_reasoning = attach_reasoning_details(response, reasoning_details)

      response =
        response_with_reasoning
        |> preserve_tool_history(metadata, opts)
        |> maybe_put_metadata_object(metadata)
        |> maybe_put_metadata_error(metadata)
        |> maybe_put_response_model(metadata)

      {:ok, put_raw_finish(response, metadata)}
    end
  end

  defp preserve_tool_history(response, %{google_tool_history: parts}, opts) do
    ReqLLM.Context.merge_response(
      Keyword.fetch!(opts, :context),
      ToolHistory.preserve(response, parts)
    )
  end

  defp preserve_tool_history(response, %{google_interactions_steps: steps}, opts) do
    preserved = InteractionsAPI.preserve_interactions_steps(response, steps)

    case Keyword.get(opts, :context) do
      %ReqLLM.Context{} = context -> ReqLLM.Context.merge_response(context, preserved)
      _ -> preserved
    end
  end

  defp preserve_tool_history(response, _metadata, _opts), do: response

  defp maybe_put_metadata_object(%ReqLLM.Response{} = response, %{object: object})
       when not is_nil(object) do
    %{response | object: object}
  end

  defp maybe_put_metadata_object(%ReqLLM.Response{} = response, %{
         google_interactions_steps: _steps
       }) do
    %{response | object: nil}
  end

  defp maybe_put_metadata_object(response, _metadata), do: response

  defp maybe_put_metadata_error(%ReqLLM.Response{error: nil} = response, %{error: error})
       when not is_nil(error) do
    %{response | error: error}
  end

  defp maybe_put_metadata_error(response, _metadata), do: response

  defp maybe_put_response_model(%ReqLLM.Response{} = response, %{response_model: response_model})
       when is_binary(response_model) and response_model != "" do
    %{response | model: response_model}
  end

  defp maybe_put_response_model(response, _metadata), do: response

  defp put_raw_finish(%ReqLLM.Response{} = response, metadata) do
    raw =
      metadata
      |> Map.take([:finish_reason_raw, :finish_message])
      |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)

    %{response | provider_meta: Map.merge(response.provider_meta, raw)}
  end

  defp preserve_signed_text_parts(chunks) do
    Enum.map(chunks, fn
      %StreamChunk{type: :content, text: text, metadata: %{thought_signature: signature}}
      when is_binary(signature) and signature != "" ->
        StreamChunk.content_part(%ReqLLM.Message.ContentPart{
          type: :text,
          text: text,
          metadata: %{thought_signature: signature}
        })

      chunk ->
        chunk
    end)
  end

  defp finish_reason_is_stop?(:stop), do: true
  defp finish_reason_is_stop?("stop"), do: true
  defp finish_reason_is_stop?(_), do: false

  defp tool_call_chunk?(%StreamChunk{type: :tool_call}), do: true
  defp tool_call_chunk?(_), do: false

  defp extract_google_reasoning_details(chunks) do
    {entries, rev_keys, _seq} =
      chunks
      |> Enum.filter(&thinking_chunk?/1)
      |> Enum.reduce({%{}, [], 0}, &accumulate_thinking_chunk/2)

    rev_keys
    |> Enum.reverse()
    |> Enum.with_index()
    |> Enum.map(fn {key, index} ->
      entry = Map.fetch!(entries, key)

      %ReqLLM.Message.ReasoningDetails{
        text: IO.iodata_to_binary(entry.text_iodata),
        signature: entry.signature,
        encrypted?: entry.signature != nil,
        provider: :google,
        format: entry.format,
        index: index,
        provider_data: entry.provider_data
      }
    end)
  end

  defp accumulate_thinking_chunk(chunk, {entries, rev_keys, seq}) do
    meta = chunk.metadata || %{}
    text = chunk.text || ""
    signature = Map.get(meta, :signature)
    format = Map.get(meta, :format, "google-gemini-v1")
    step_index = Map.get(meta, :step_index)

    provider_data =
      meta
      |> Map.get(:provider_data, %{"thought" => true})
      |> maybe_put_thought_step_index(format, step_index)

    {key, next_seq} =
      case {format, step_index} do
        {"google-interactions-v1", idx} when is_integer(idx) ->
          {{:interactions_step, idx}, seq}

        _ ->
          {{:chunk, seq}, seq + 1}
      end

    case Map.fetch(entries, key) do
      {:ok, existing} ->
        merged_provider_data =
          meta
          |> Map.get(:provider_data, existing.provider_data)
          |> maybe_put_thought_step_index(format, step_index)

        updated = %{
          existing
          | text_iodata: [existing.text_iodata, text],
            signature: signature || existing.signature,
            provider_data: merged_provider_data
        }

        {Map.put(entries, key, updated), rev_keys, next_seq}

      :error ->
        created = %{
          text_iodata: [text],
          signature: signature,
          format: format,
          provider_data: provider_data
        }

        {Map.put(entries, key, created), [key | rev_keys], next_seq}
    end
  end

  defp maybe_put_thought_step_index(provider_data, "google-interactions-v1", step_index)
       when is_map(provider_data) and is_integer(step_index) do
    Map.put_new(provider_data, "step_index", step_index)
  end

  defp maybe_put_thought_step_index(provider_data, _format, _step_index), do: provider_data

  defp thinking_chunk?(%StreamChunk{type: :thinking}), do: true
  defp thinking_chunk?(_), do: false

  defp maybe_preserve_interactions_content_order(
         %ReqLLM.Response{message: %ReqLLM.Message{} = message} = response,
         chunks,
         %{google_interactions_steps: _steps}
       ) do
    ordered = build_ordered_interactions_content(chunks)

    if ordered == message.content do
      response
    else
      updated_message = %{message | content: ordered}
      updated_context = replace_last_context_message(response.context, updated_message)
      %{response | message: updated_message, context: updated_context}
    end
  end

  defp maybe_preserve_interactions_content_order(response, _chunks, _metadata), do: response

  defp build_ordered_interactions_content(chunks) do
    chunks
    |> Enum.reduce([], fn
      %StreamChunk{type: :content, text: text}, acc when is_binary(text) and text != "" ->
        case acc do
          [{:text, rev_iodata} | rest] -> [{:text, [text | rev_iodata]} | rest]
          _ -> [{:text, [text]} | acc]
        end

      %StreamChunk{type: :thinking, text: text, metadata: meta}, acc
      when is_binary(text) and text != "" ->
        step_index = if is_map(meta), do: Map.get(meta, :step_index), else: nil

        case acc do
          [{:thinking, ^step_index, rev_iodata} | rest] ->
            [{:thinking, step_index, [text | rev_iodata]} | rest]

          _ ->
            [{:thinking, step_index, [text]} | acc]
        end

      %StreamChunk{type: :content_part, metadata: %{stream_only?: true}}, acc ->
        acc

      %StreamChunk{type: :content_part, content_part: %ReqLLM.Message.ContentPart{} = part},
      acc ->
        [{:part, part} | acc]

      _chunk, acc ->
        acc
    end)
    |> Enum.reverse()
    |> Enum.map(fn
      {:text, rev_iodata} ->
        %ReqLLM.Message.ContentPart{
          type: :text,
          text: rev_iodata |> Enum.reverse() |> IO.iodata_to_binary()
        }

      {:thinking, _step_index, rev_iodata} ->
        %ReqLLM.Message.ContentPart{
          type: :thinking,
          text: rev_iodata |> Enum.reverse() |> IO.iodata_to_binary()
        }

      {:part, part} ->
        part
    end)
  end

  defp attach_reasoning_details(response, []), do: response

  defp attach_reasoning_details(%ReqLLM.Response{message: nil} = response, _details), do: response

  defp attach_reasoning_details(
         %ReqLLM.Response{message: %ReqLLM.Message{} = message} = response,
         details
       ) do
    updated_message = %{message | reasoning_details: details}
    updated_context = replace_last_context_message(response.context, updated_message)
    %{response | message: updated_message, context: updated_context}
  end

  defp replace_last_context_message(context, updated_message) do
    case context.messages do
      [] ->
        %{context | messages: [updated_message]}

      msgs ->
        {init, [last]} = Enum.split(msgs, -1)

        if is_struct(last, ReqLLM.Message) and last.role == updated_message.role do
          %{context | messages: init ++ [updated_message]}
        else
          context
        end
    end
  end
end

defmodule ReqLLM.Test.GoogleReduction.OldDecode do
  @moduledoc """
  The Google `generateContent` buffered decode before roadmap step V2-09C,
  kept as the reference for the reduction equality test. Only the chat and
  object branches of `decode_generate_content_response/1` for status 200.
  """

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]

  alias ReqLLM.Providers.Google.ToolHistory

  def decode(req, resp) do
    case req.options[:operation] do
      :object ->
        model_name = ReqLLM.ModelId.normalize(req.options[:model], "google")
        model = LLMDB.Model.new!(%{id: model_name, provider: :google})
        body = ensure_parsed_body(resp.body)

        response =
          if object_response_has_function_call?(body) do
            decode_object_function_call_response(body, model)
          else
            decode_object_json_response(body, model, req.options)
          end

        merged_response =
          ReqLLM.Context.merge_response(
            req.options[:context] || %ReqLLM.Context{messages: []},
            put_raw_finish_provider_meta(response, body)
          )

        {req, %{resp | body: merged_response}}

      _ ->
        model_name = ReqLLM.ModelId.normalize(req.options[:model], "google")
        model = LLMDB.Model.new!(%{id: model_name, provider: :google})

        body = ensure_parsed_body(resp.body)

        grounding_metadata = extract_grounding_metadata(body)

        openai_format = convert_google_to_openai_format(body)

        reasoning_details = extract_reasoning_details_from_openai_format(openai_format)

        {:ok, response} =
          ReqLLM.Provider.Defaults.decode_response_body_openai_format(openai_format, model)

        response = attach_text_thought_signatures(response, body)

        response = attach_function_call_thought_signatures(response, body)

        replay_parts =
          if gemini_3_or_later?(model),
            do: ToolHistory.replay_parts(first_candidate_parts(body))

        response_with_reasoning =
          response
          |> attach_reasoning_details(reasoning_details)
          |> ToolHistory.preserve(replay_parts)

        tool_usage = google_tool_usage(body, model)
        image_usage = google_image_usage(body)

        response_with_usage =
          add_usage_details(response_with_reasoning, tool_usage, image_usage)

        response_with_grounding =
          case grounding_metadata do
            nil ->
              response_with_usage

            grounding_data ->
              %{
                response_with_usage
                | provider_meta:
                    Map.put(
                      response_with_usage.provider_meta,
                      "google",
                      grounding_data
                    )
              }
          end

        response_with_raw_finish =
          put_raw_finish_provider_meta(response_with_grounding, body)

        merged_response =
          ReqLLM.Context.merge_response(
            req.options[:context] || %ReqLLM.Context{messages: []},
            response_with_raw_finish
          )

        {req, %{resp | body: merged_response}}
    end
  end

  defp normalize_google_usage(usage_metadata) do
    google_usage_from_metadata(usage_metadata)
  end

  defp google_usage_from_metadata(usage_metadata) when is_map(usage_metadata) do
    input =
      google_metadata_count(usage_metadata, "promptTokenCount") ||
        google_token_details_count(usage_metadata["promptTokensDetails"]) ||
        0

    total = google_metadata_count(usage_metadata, "totalTokenCount")
    reasoning = google_metadata_count(usage_metadata, "thoughtsTokenCount") || 0
    tool_use_input = google_metadata_count(usage_metadata, "toolUsePromptTokenCount") || 0
    cached = google_metadata_count(usage_metadata, "cachedContentTokenCount") || 0
    candidates = google_metadata_count(usage_metadata, "candidatesTokenCount")
    output = google_output_tokens(candidates, reasoning, total, input, tool_use_input)

    %{
      input_tokens: input,
      output_tokens: output,
      total_tokens: total || input + output + tool_use_input,
      cached_tokens: cached,
      reasoning_tokens: reasoning,
      tool_use_input_tokens: tool_use_input
    }
  end

  defp google_usage_from_metadata(_usage_metadata), do: google_zero_usage()

  defp google_metadata_count(usage_metadata, key) do
    case Map.get(usage_metadata, key) do
      count when is_integer(count) and count >= 0 -> count
      _ -> nil
    end
  end

  defp google_token_details_count(details) when is_list(details) do
    Enum.reduce(details, nil, fn detail, total ->
      case detail do
        %{"tokenCount" => count} when is_integer(count) and count >= 0 ->
          add_google_token_count(total, count)

        _ ->
          total
      end
    end)
  end

  defp google_token_details_count(_details), do: nil

  defp add_google_token_count(nil, count), do: count
  defp add_google_token_count(total, count), do: total + count

  defp google_output_tokens(candidates, reasoning, _total, _input, _tool_use_input)
       when is_integer(candidates) do
    candidates + reasoning
  end

  defp google_output_tokens(_candidates, _reasoning, total, input, tool_use_input)
       when is_integer(total) do
    max(0, total - input - tool_use_input)
  end

  defp google_output_tokens(_candidates, reasoning, _total, _input, _tool_use_input)
       when reasoning > 0 do
    reasoning
  end

  defp google_output_tokens(_candidates, _reasoning, _total, _input, _tool_use_input), do: 0

  defp google_zero_usage do
    %{
      input_tokens: 0,
      output_tokens: 0,
      total_tokens: 0,
      cached_tokens: 0,
      reasoning_tokens: 0,
      tool_use_input_tokens: 0
    }
  end

  defp google_tool_usage(body, model) do
    queries =
      body
      |> Map.get("candidates", [])
      |> Enum.flat_map(fn candidate ->
        case get_in(candidate, ["groundingMetadata", "webSearchQueries"]) do
          queries when is_list(queries) -> queries
          _ -> []
        end
      end)

    if queries == [] do
      %{}
    else
      unit = ReqLLM.Pricing.tool_unit(model, :web_search)

      count =
        case unit do
          :query -> length(queries)
          "query" -> length(queries)
          _ -> 1
        end

      ReqLLM.Usage.Tool.build(:web_search, count, unit)
    end
  end

  defp google_image_usage(body) when is_map(body) do
    candidates = Map.get(body, "candidates", [])

    count =
      Enum.reduce(candidates, 0, fn candidate, acc ->
        parts = get_in(candidate, ["content", "parts"]) || []
        acc + ReqLLM.Usage.Image.count_inline_parts(parts)
      end)

    ReqLLM.Usage.Image.build_generated(count)
  end

  defp maybe_put_image_usage(usage, image_usage) do
    if map_size(image_usage) > 0 do
      Map.put(usage, :image_usage, image_usage)
    else
      usage
    end
  end

  defp google_model_name(model_id) do
    model_id
    |> String.split("/")
    |> List.last()
    |> String.replace_prefix("google:", "")
  end

  defp gemini_3_or_later?(%LLMDB.Model{} = model) do
    [model.provider_model_id, model.model, model.id, model.family]
    |> Enum.any?(&gemini_3_or_later?/1)
  end

  defp gemini_3_or_later?(id) when is_binary(id) do
    case Regex.run(~r/^gemini-(\d+)/, google_model_name(id)) do
      [_, major] -> String.to_integer(major) >= 3
      _ -> false
    end
  end

  defp gemini_3_or_later?(_), do: false

  defp add_usage_details(%ReqLLM.Response{} = response, tool_usage, image_usage) do
    usage = response.usage

    usage =
      if map_size(tool_usage) > 0 do
        Map.put(usage, :tool_usage, tool_usage)
      else
        usage
      end

    usage = maybe_put_image_usage(usage, image_usage)

    if usage == %{} do
      response
    else
      %{response | usage: usage}
    end
  end

  defp extract_grounding_metadata(%{"candidates" => [candidate | _]}) do
    case candidate do
      %{"groundingMetadata" => metadata} when is_map(metadata) ->
        sources =
          case metadata["groundingChunks"] do
            chunks when is_list(chunks) ->
              Enum.map(chunks, fn chunk ->
                case chunk do
                  %{"web" => %{"uri" => uri, "title" => title}} ->
                    %{"uri" => uri, "title" => title}

                  %{"web" => %{"uri" => uri}} ->
                    %{"uri" => uri}

                  _ ->
                    nil
                end
              end)
              |> Enum.reject(&is_nil/1)

            _ ->
              []
          end

        %{
          "grounding_metadata" => metadata,
          "sources" => sources
        }

      _ ->
        nil
    end
  end

  defp extract_grounding_metadata(_), do: nil

  defp convert_google_to_openai_format(%{"candidates" => candidates} = body) do
    choice =
      case List.first(candidates) do
        %{"content" => %{"parts" => parts}} = candidate ->
          {content_parts, has_thinking?} = convert_google_parts_to_content(parts)
          tool_calls = extract_tool_calls(parts)
          reasoning_details = extract_reasoning_details_from_parts(parts)

          message =
            if has_thinking? or tool_calls != [] do
              %{
                "role" => "assistant",
                "content" => content_parts
              }
            else
              text_content =
                content_parts
                |> Enum.filter(&(&1["type"] == "text"))
                |> Enum.map_join("", & &1["text"])

              %{
                "role" => "assistant",
                "content" => text_content
              }
            end

          message =
            case tool_calls do
              [] -> message
              _ -> Map.put(message, "tool_calls", tool_calls)
            end

          message =
            case reasoning_details do
              [] -> message
              details -> Map.put(message, "reasoning_details", details)
            end

          finish_reason =
            case {tool_calls, candidate["finishReason"]} do
              {[_ | _], "STOP"} -> "tool_calls"
              {_, reason} -> normalize_google_finish_reason(reason)
            end

          %{
            "message" => message,
            "finish_reason" => finish_reason
          }

        %{"content" => content, "finishReason" => finish_reason} when is_map(content) ->
          %{
            "message" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => normalize_google_finish_reason(finish_reason)
          }

        %{"finishReason" => finish_reason} when is_binary(finish_reason) ->
          %{
            "message" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => normalize_google_finish_reason(finish_reason)
          }

        _ ->
          %{
            "message" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => "stop"
          }
      end

    %{
      "id" => body["id"] || "google-#{System.unique_integer([:positive])}",
      "choices" => [choice],
      "usage" => convert_google_usage(body["usageMetadata"])
    }
  end

  defp convert_google_to_openai_format(body) when is_map(body), do: body
  defp convert_google_to_openai_format(_body), do: %{}

  defp put_raw_finish_provider_meta(%ReqLLM.Response{} = response, body) when is_map(body) do
    case body do
      %{"candidates" => [%{"finishReason" => raw} | _]} when is_binary(raw) ->
        meta = Map.put(response.provider_meta, "finish_reason_raw", raw)

        meta =
          case body do
            %{"candidates" => [%{"finishMessage" => message} | _]} when is_binary(message) ->
              Map.put(meta, "finish_message", message)

            _ ->
              meta
          end

        %{response | provider_meta: meta}

      _ ->
        response
    end
  end

  defp convert_google_json_mode_to_openai_format(%{"candidates" => candidates} = body) do
    choice =
      case List.first(candidates) do
        %{"content" => %{"parts" => parts}} = candidate ->
          json_text =
            parts
            |> Enum.filter(&Map.has_key?(&1, "text"))
            |> Enum.map_join("", & &1["text"])

          %{
            "message" => %{
              "role" => "assistant",
              "content" => json_text
            },
            "finish_reason" => normalize_google_finish_reason(candidate["finishReason"])
          }

        %{"finishReason" => finish_reason} when is_binary(finish_reason) ->
          %{
            "message" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => normalize_google_finish_reason(finish_reason)
          }

        _ ->
          %{
            "message" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => "stop"
          }
      end

    %{
      "id" => body["id"] || "google-#{System.unique_integer([:positive])}",
      "choices" => [choice],
      "usage" => convert_google_usage(body["usageMetadata"])
    }
  end

  defp convert_google_json_mode_to_openai_format(body) when is_map(body), do: body
  defp convert_google_json_mode_to_openai_format(_body), do: %{}

  defp decode_object_json_response(body, model, opts) do
    openai_format = convert_google_json_mode_to_openai_format(body)

    {:ok, response} =
      ReqLLM.Provider.Defaults.decode_response_body_openai_format(openai_format, model)

    response = attach_text_thought_signatures(response, body)

    case ReqLLM.Response.unwrap_object(response, opts) do
      {:ok, object} -> %{response | object: object}
      {:error, _} -> response
    end
  end

  defp decode_object_function_call_response(body, model) do
    openai_format = convert_google_to_openai_format(body)

    {:ok, response} =
      ReqLLM.Provider.Defaults.decode_response_body_openai_format(openai_format, model)

    response = attach_text_thought_signatures(response, body)

    attach_function_call_thought_signatures(response, body)
  end

  defp object_response_has_function_call?(body) do
    body
    |> first_candidate_parts()
    |> Enum.any?(&function_call_part?/1)
  end

  defp first_candidate_parts(%{"candidates" => [%{"content" => %{"parts" => parts}} | _]})
       when is_list(parts), do: parts

  defp first_candidate_parts(_body), do: []

  defp function_call_part?(%{"functionCall" => %{}}), do: true
  defp function_call_part?(_part), do: false

  defp attach_function_call_thought_signatures(%ReqLLM.Response{} = response, body) do
    parts = body |> first_candidate_parts() |> Enum.filter(&function_call_part?/1)

    case response.message do
      %ReqLLM.Message{tool_calls: tool_calls} = message when is_list(tool_calls) ->
        {updated_calls, _remaining} =
          Enum.map_reduce(tool_calls, parts, fn call, remaining ->
            {part, rest} = take_function_call_part(call, remaining)
            {put_part_thought_signature(call, part), rest}
          end)

        %{response | message: %{message | tool_calls: updated_calls}}

      _message ->
        response
    end
  end

  defp take_function_call_part(%ReqLLM.ToolCall{} = call, parts) do
    index =
      Enum.find_index(parts, &(function_call_id(&1) == call.id)) ||
        Enum.find_index(parts, &(function_call_name(&1) == tool_call_name(call)))

    case index do
      nil -> {nil, parts}
      index -> List.pop_at(parts, index)
    end
  end

  defp take_function_call_part(_call, parts), do: {nil, parts}

  defp function_call_id(%{"functionCall" => %{"id" => id}}) when is_binary(id) and id != "",
    do: id

  defp function_call_id(_part), do: nil

  defp function_call_name(%{"functionCall" => %{"name" => name}}) when is_binary(name), do: name
  defp function_call_name(_part), do: nil

  defp tool_call_name(%ReqLLM.ToolCall{function: %{name: name}}) when is_binary(name), do: name

  defp tool_call_name(%ReqLLM.ToolCall{function: %{"name" => name}}) when is_binary(name),
    do: name

  defp tool_call_name(_call), do: nil

  defp put_part_thought_signature(%ReqLLM.ToolCall{} = call, %{"thoughtSignature" => signature})
       when is_binary(signature) and signature != "" do
    ReqLLM.ToolCall.put_metadata(call, %{thought_signature: signature})
  end

  defp put_part_thought_signature(call, _part), do: call

  defp attach_text_thought_signatures(response, body) do
    parts = first_candidate_parts(body)

    if Enum.any?(parts, &signed_text_part?/1) do
      content =
        for %{"text" => text} = part <- parts, text != "" or signed_text_part?(part) do
          %ReqLLM.Message.ContentPart{
            type: if(Map.get(part, "thought", false), do: :thinking, else: :text),
            text: text,
            metadata: text_thought_signature_metadata(part)
          }
        end

      message = %{response.message | content: content}

      %{response | message: message}
    else
      response
    end
  end

  defp signed_text_part?(%{"text" => _, "thoughtSignature" => signature} = part)
       when is_binary(signature) and signature != "",
       do: not Map.get(part, "thought", false)

  defp signed_text_part?(_part), do: false

  defp text_thought_signature_metadata(part) do
    if signed_text_part?(part), do: %{thought_signature: part["thoughtSignature"]}, else: %{}
  end

  defp convert_google_parts_to_content(parts) do
    content_parts =
      parts
      |> Enum.filter(&Map.has_key?(&1, "text"))
      |> Enum.map(fn part ->
        if Map.get(part, "thought", false) do
          %{"type" => "thinking", "thinking" => part["text"]}
        else
          %{"type" => "text", "text" => part["text"]}
        end
      end)

    has_thinking? = Enum.any?(content_parts, &(&1["type"] == "thinking"))
    {content_parts, has_thinking?}
  end

  defp extract_tool_calls(parts) do
    for %{"functionCall" => %{} = call} = part <- parts do
      call_id = Map.get(call, "id", "tool_call_#{System.unique_integer([:positive])}")

      encoded_args =
        call
        |> Map.get("args", %{})
        |> Jason.encode!()

      tc = %{
        "id" => call_id,
        "type" => "function",
        "function" => %{
          "name" => call["name"],
          "arguments" => encoded_args
        }
      }

      case Map.get(part, "thoughtSignature") do
        nil -> tc
        sig -> Map.put(tc, "thought_signature", sig)
      end
    end
  end

  defp extract_reasoning_details_from_parts(parts) do
    parts
    |> Enum.filter(&(Map.get(&1, "thought", false) == true))
    |> Enum.with_index()
    |> Enum.map(fn {part, index} ->
      %ReqLLM.Message.ReasoningDetails{
        text: part["text"],
        signature: part["thoughtSignature"],
        encrypted?: part["thoughtSignature"] != nil,
        provider: :google,
        format: "google-gemini-v1",
        index: index,
        provider_data: %{"thought" => true}
      }
    end)
  end

  defp extract_reasoning_details_from_openai_format(%{"choices" => [first_choice | _]}) do
    case first_choice do
      %{"message" => %{"reasoning_details" => details}} when is_list(details) -> details
      _ -> nil
    end
  end

  defp extract_reasoning_details_from_openai_format(_), do: nil

  defp attach_reasoning_details(response, nil), do: response
  defp attach_reasoning_details(response, []), do: response

  defp attach_reasoning_details(%ReqLLM.Response{message: message} = response, details)
       when message != nil do
    updated_message = %{message | reasoning_details: details}

    updated_context =
      case Enum.split(ReqLLM.Context.to_list(response.context), -1) do
        {init, [last]} when is_struct(last, ReqLLM.Message) and last.role == message.role ->
          updated_last = %{last | reasoning_details: details}
          %{response.context | messages: init ++ [updated_last]}

        _ ->
          response.context
      end

    %{response | message: updated_message, context: updated_context}
  end

  defp attach_reasoning_details(response, _details), do: response

  defp normalize_google_finish_reason("STOP"), do: "stop"
  defp normalize_google_finish_reason("MAX_TOKENS"), do: "length"
  defp normalize_google_finish_reason("SAFETY"), do: "content_filter"
  defp normalize_google_finish_reason("RECITATION"), do: "content_filter"

  defp normalize_google_finish_reason("BLOCKLIST"), do: "content_filter"
  defp normalize_google_finish_reason("PROHIBITED_CONTENT"), do: "content_filter"
  defp normalize_google_finish_reason("SPII"), do: "content_filter"
  defp normalize_google_finish_reason("LANGUAGE"), do: "content_filter"
  defp normalize_google_finish_reason("IMAGE_SAFETY"), do: "content_filter"
  defp normalize_google_finish_reason("IMAGE_PROHIBITED_CONTENT"), do: "content_filter"
  defp normalize_google_finish_reason("IMAGE_RECITATION"), do: "content_filter"

  defp normalize_google_finish_reason("OTHER"), do: "error"
  defp normalize_google_finish_reason(_), do: "error"

  defp convert_google_usage(usage) when is_map(usage) do
    normalized = normalize_google_usage(usage)

    base = %{
      "prompt_tokens" => normalized.input_tokens,
      "completion_tokens" => normalized.output_tokens,
      "total_tokens" => normalized.total_tokens,
      "tool_use_input_tokens" => normalized.tool_use_input_tokens
    }

    base =
      if normalized.reasoning_tokens > 0 do
        Map.put(base, "completion_tokens_details", %{
          "reasoning_tokens" => normalized.reasoning_tokens
        })
      else
        base
      end

    if normalized.cached_tokens > 0 do
      Map.put(base, "prompt_tokens_details", %{"cached_tokens" => normalized.cached_tokens})
    else
      base
    end
  end

  defp convert_google_usage(_),
    do: %{"prompt_tokens" => 0, "completion_tokens" => 0, "total_tokens" => 0}
end

defmodule ReqLLM.Provider.GoogleReductionTest do
  @moduledoc """
  Proves that roadmap step V2-09C keeps every Google Gemini response equal.
  `ReqLLM.Providers.Google.ResponseBuilder` now reduces streamed and buffered
  `generateContent` output (native Google and Vertex Gemini) into one
  `ReqLLM.Provider.Reduction` value and projects it with `to_response/2`. Each
  test compares the full `ReqLLM.Response` with the reference copies of the
  builder and of the buffered decode taken before the step. Generated response
  ids and tool call ids are compared by shape, and the tool history
  fingerprint is checked against its message.
  """

  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder
  alias ReqLLM.Provider.Reduction
  alias ReqLLM.Providers.Google
  alias ReqLLM.Providers.Google.ResponseBuilder, as: GoogleBuilder
  alias ReqLLM.Providers.Google.ToolHistory
  alias ReqLLM.Providers.GoogleVertex
  alias ReqLLM.StreamChunk
  alias ReqLLM.Streaming.Decoder
  alias ReqLLM.Test.GoogleReduction.OldBuilder
  alias ReqLLM.Test.GoogleReduction.OldDecode
  alias ReqLLM.Test.ReductionParity
  alias ReqLLM.Test.StreamContractFixtures, as: Fixtures
  alias ReqLLM.Test.Transcript
  alias ReqLLM.Test.VCR

  @moduletag :capture_log

  @model LLMDB.Model.new!(%{provider: :google, id: "gemini-2.5-flash"})
  @context Context.new([Context.user("Hi")])
  @opts [context: @context, model: @model]
  @model_ids ["gemini-2.5-flash", "gemini-3-pro-preview"]

  describe "harness scenarios" do
    test "streamed responses equal the reference builder" do
      for scenario <- Fixtures.scenarios(), events <- scenario_streams(scenario) do
        {reduction, {:ok, _response}} =
          ReductionParity.reduce_stream(:google, events, Fixtures.scenario_options(scenario))

        chunks = Reduction.chunks(reduction)
        opts = [context: reduction.context, model: reduction.model]
        expected = OldBuilder.build_response(chunks, reduction.metadata, opts)

        assert_same(
          GoogleBuilder.build_response(chunks, reduction.metadata, opts),
          expected,
          {scenario, :build_response}
        )

        assert_same(GoogleBuilder.to_response(reduction, []), expected, {scenario, :to_response})
      end
    end

    test "buffered responses equal the reference decode" do
      for scenario <- Fixtures.scenarios(),
          model_id <- @model_ids,
          operation <- [:chat, :object] do
        assert_buffered_same(Fixtures.buffered_body(:google, scenario), model_id, operation)
      end
    end
  end

  describe "builder edge cases" do
    test "every chunk list and metadata map gives the reference response" do
      for {name, chunks, metadata} <- edge_cases() do
        assert_same(
          outcome(fn -> GoogleBuilder.build_response(chunks, metadata, @opts) end),
          outcome(fn -> OldBuilder.build_response(chunks, metadata, @opts) end),
          {:build_response, name}
        )

        if is_map(metadata) do
          reduction =
            [source: :stream, model: @model, context: @context]
            |> Reduction.new()
            |> Reduction.reduce(chunks)
            |> Reduction.finish(metadata)

          assert_same(
            outcome(fn -> GoogleBuilder.to_response(reduction, []) end),
            outcome(fn -> OldBuilder.build_response(chunks, metadata, @opts) end),
            {:to_response, name}
          )
        end
      end
    end

    test "missing options and nil metadata behave as the reference builder" do
      chunks = [StreamChunk.text("Hi")]

      for opts <- [[], [context: @context], [model: @model], @opts],
          metadata <- [%{}, nil, %{finish_reason: :stop}] do
        assert_same(
          outcome(fn -> GoogleBuilder.build_response(chunks, metadata, opts) end),
          outcome(fn -> OldBuilder.build_response(chunks, metadata, opts) end),
          {opts, metadata}
        )
      end
    end

    test "a buffered value without Gemini decode data projects through the default builder" do
      {:ok, reduction} =
        DefaultBuilder.reduce_output([StreamChunk.text("Hi")], %{}, @opts, :buffered)

      assert_same(
        GoogleBuilder.to_response(reduction, []),
        DefaultBuilder.to_response(reduction, []),
        :buffered_without_decode_data
      )
    end
  end

  describe "buffered body edge cases" do
    test "Gemini bodies give the reference response for chat and object" do
      for body <- gemini_bodies(),
          model_id <- @model_ids,
          operation <- [:chat, :object] do
        assert_buffered_same(body, model_id, operation)
      end
    end

    test "Vertex Gemini parses bodies to the reference response" do
      for body <- gemini_bodies(), operation <- [:chat, :object] do
        assert_vertex_same(body, "gemini-2.5-flash", operation)
      end
    end

    test "from_buffered/3 builds a buffered value that projects to the decoded response" do
      for body <- gemini_bodies(), is_map(body), operation <- [:chat, :object] do
        opts = [context: @context, operation: operation, request_options: %{}]
        {:ok, reduction} = GoogleBuilder.from_buffered(body, @model, opts)

        assert reduction.source == :buffered
        assert reduction.context == @context
        assert reduction.chunk_count == length(Reduction.chunks(reduction))
        assert %{google_buffered: %{body: ^body}} = reduction.metadata

        assert_same(
          GoogleBuilder.to_response(reduction, opts),
          {:ok, old_decode(body, @model.id, operation)},
          {:from_buffered, operation, body}
        )
      end
    end
  end

  describe "recorded fixtures" do
    test "every Gemini generateContent fixture gives the reference response" do
      counts =
        "test/support/fixtures/{google,google_vertex}/**/*.json"
        |> Path.wildcard()
        |> Enum.reduce(%{}, fn path, counts ->
          kind = compare_fixture(path)
          Map.update(counts, kind, 1, &(&1 + 1))
        end)

      assert Map.get(counts, {:google, :buffered}, 0) > 0
      assert Map.get(counts, {:google, :stream}, 0) > 0
      assert Map.get(counts, {:google_vertex, :buffered}, 0) > 0
      assert Map.get(counts, {:google_vertex, :stream}, 0) > 0
    end
  end

  defp scenario_streams(:text),
    do: [
      Fixtures.stream_events(:google, :text),
      Fixtures.error_stream_events(:google),
      Fixtures.truncated_stream_events(:google)
    ]

  defp scenario_streams(scenario), do: [Fixtures.stream_events(:google, scenario)]

  defp request(model_id, operation) do
    %Req.Request{
      options: %{model: model_id, operation: operation, context: @context, stream: false}
    }
  end

  defp old_decode(body, model_id, operation) do
    {_req, %Req.Response{body: response}} =
      OldDecode.decode(request(model_id, operation), %Req.Response{status: 200, body: body})

    response
  end

  defp new_decode(body, model_id, operation) do
    {_req, %Req.Response{body: response}} =
      Google.decode_response(
        {request(model_id, operation), %Req.Response{status: 200, body: body}}
      )

    response
  end

  defp assert_buffered_same(body, model_id, operation) do
    assert_same(
      outcome(fn -> new_decode(body, model_id, operation) end),
      outcome(fn -> old_decode(body, model_id, operation) end),
      {:buffered, model_id, operation, body}
    )
  end

  defp assert_vertex_same(body, model_id, operation) do
    model = LLMDB.Model.new!(%{provider: :google_vertex, id: model_id})

    assert_same(
      outcome(fn ->
        GoogleVertex.Gemini.parse_response(body, model, operation: operation, context: @context)
      end),
      outcome(fn -> {:ok, old_decode(body, model_id, operation)} end),
      {:vertex, model_id, operation, body}
    )
  end

  defp compare_fixture(path) do
    with {:ok, transcript} <- VCR.load(path),
         {:ok, family, model_id} <- gemini_fixture(transcript) do
      if Transcript.streaming?(transcript) or stream_url?(transcript) do
        compare_stream_fixture(family, transcript, model_id, path)
      else
        compare_buffered_fixture(family, transcript, model_id)
      end
    else
      _other -> :skipped
    end
  end

  defp compare_buffered_fixture(family, transcript, model_id) do
    body = VCR.replay_response_body(transcript)

    for operation <- [:chat, :object] do
      assert_buffered_same(body, model_id, operation)

      if family == :google_vertex, do: assert_vertex_same(body, model_id, operation)
    end

    {family, :buffered}
  end

  defp compare_stream_fixture(family, transcript, model_id, path) do
    model = LLMDB.Model.new!(%{provider: :google, id: model_id})
    chunks = stream_chunks(transcript, model)
    metadata = stream_metadata(chunks)
    opts = [context: @context, model: model]
    expected = outcome(fn -> OldBuilder.build_response(chunks, metadata, opts) end)

    assert_same(
      outcome(fn -> GoogleBuilder.build_response(chunks, metadata, opts) end),
      expected,
      path
    )

    reduction =
      [source: :stream, model: model, context: @context]
      |> Reduction.new()
      |> Reduction.reduce(chunks)
      |> Reduction.finish(metadata)

    assert_same(
      outcome(fn -> GoogleBuilder.to_response(reduction, []) end),
      expected,
      {:to_response, path}
    )

    {family, :stream}
  end

  defp stream_chunks(transcript, model) do
    decoder = Decoder.new(provider_mod: Google, model: model)

    {chunks, decoder} =
      transcript
      |> Transcript.data_chunks()
      |> Enum.reduce({[], decoder}, fn data, {acc, decoder} ->
        {:ok, chunks, _terminated?, decoder} = Decoder.decode(data, decoder)
        {acc ++ chunks, decoder}
      end)

    {protocol_chunks, _terminated?, decoder} = Decoder.flush_protocol(decoder)
    {provider_chunks, _decoder} = Decoder.flush_provider(decoder)
    chunks ++ protocol_chunks ++ provider_chunks
  end

  defp stream_metadata(chunks) do
    Enum.reduce(chunks, %{}, fn
      %StreamChunk{type: :meta, metadata: metadata}, acc ->
        Map.merge(acc, Map.delete(metadata, :terminal?))

      _chunk, acc ->
        acc
    end)
  end

  defp stream_url?(%Transcript{request: request}) do
    request
    |> Map.get("url", "")
    |> to_string()
    |> String.contains?(":streamGenerateContent")
  end

  defp gemini_fixture(%Transcript{request: request, model_spec: spec}) do
    url = to_string(Map.get(request, "url") || Map.get(request, :url) || "")
    [provider | rest] = String.split(spec, ":", parts: 2)

    cond do
      not String.contains?(url, "/publishers/google/") and
          not String.contains?(url, "generativelanguage.googleapis.com") ->
        :other

      String.contains?(url, ":generateContent") or String.contains?(url, ":streamGenerateContent") ->
        {:ok, String.to_existing_atom(provider), Enum.join(rest)}

      true ->
        :other
    end
  end

  defp outcome(fun) do
    fun.()
  rescue
    error -> {:raised, error}
  end

  defp assert_same(new, old, label) do
    assert_fingerprints(new)
    assert normalize(new) == normalize(old), "#{inspect(label, limit: 8)} differs"
  end

  defp assert_fingerprints({:ok, %ReqLLM.Response{message: %Message{} = message}}),
    do: assert_fingerprint(message)

  defp assert_fingerprints(%ReqLLM.Response{message: %Message{} = message}),
    do: assert_fingerprint(message)

  defp assert_fingerprints(_other), do: :ok

  defp assert_fingerprint(message) do
    case message.metadata do
      %{google_tool_history: %{"parts" => parts}} -> assert ToolHistory.parts(message) == parts
      _metadata -> :ok
    end
  end

  defp normalize(%Regex{} = regex), do: regex

  defp normalize(%_{} = struct),
    do: struct |> Map.from_struct() |> normalize() |> Map.put(:__struct__, struct.__struct__)

  defp normalize(%{"fingerprint" => fingerprint} = map) when is_binary(fingerprint),
    do: map |> Map.put("fingerprint", :fingerprint) |> normalize()

  defp normalize(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {normalize(key), normalize(value)} end)

  defp normalize(list) when is_list(list), do: Enum.map(list, &normalize/1)

  defp normalize(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> normalize() |> List.to_tuple()

  defp normalize(binary) when is_binary(binary) do
    cond do
      binary =~ ~r/^resp_[0-9a-f]{16}$/ ->
        {:generated, "resp_"}

      binary =~ ~r/^google-\d+$/ ->
        {:generated, "google-"}

      binary =~ ~r/^tool_call_\d+$/ ->
        {:generated, "tool_call_"}

      binary =~ ~r/^call_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/ ->
        {:generated, "call_"}

      true ->
        binary
    end
  end

  defp normalize(OldDecode), do: Google
  defp normalize(OldBuilder), do: GoogleBuilder
  defp normalize(value), do: value

  defp edge_cases do
    usage = %{input_tokens: 3, output_tokens: 2, total_tokens: 5, reasoning_tokens: 1}

    signed_text =
      StreamChunk.text("Signed", %{thought_signature: "sig_text"})

    [
      {:empty, [], %{}},
      {:text, [StreamChunk.text("Hel"), StreamChunk.text("lo")],
       %{finish_reason: :stop, usage: usage}},
      {:string_stop_with_tool, [StreamChunk.tool_call("lookup", %{"q" => "x"}, %{id: "fc_1"})],
       %{finish_reason: "stop"}},
      {:atom_stop_with_tool,
       [StreamChunk.text("Calling"), StreamChunk.tool_call("lookup", %{"q" => "x"})],
       %{finish_reason: :stop, finish_reason_raw: "STOP"}},
      {:tool_without_stop, [StreamChunk.tool_call("lookup", %{})],
       %{finish_reason: :length, finish_reason_raw: "MAX_TOKENS"}},
      {:signed_text, [signed_text, StreamChunk.text(" plain")], %{finish_reason: :stop}},
      {:empty_signature, [StreamChunk.text("x", %{thought_signature: ""})], %{}},
      {:thinking_with_signature,
       [
         StreamChunk.thinking("Think", %{signature: "sig_1"}),
         StreamChunk.thinking(" more"),
         StreamChunk.text("Answer")
       ], %{finish_reason: :stop, usage: usage}},
      {:interactions_thinking,
       [
         StreamChunk.thinking("A", %{format: "google-interactions-v1", step_index: 0}),
         StreamChunk.thinking("B", %{
           format: "google-interactions-v1",
           step_index: 0,
           signature: "sig_s"
         }),
         StreamChunk.text("Answer"),
         StreamChunk.thinking("C", %{format: "google-interactions-v1", step_index: 2})
       ], %{google_interactions_steps: [%{"type" => "thought"}], finish_reason: :stop}},
      {:interactions_with_part,
       [
         StreamChunk.text("A"),
         StreamChunk.content_part(ContentPart.text("part")),
         StreamChunk.content_part(ContentPart.text("hidden"), %{stream_only?: true}),
         StreamChunk.text("B")
       ], %{google_interactions_steps: [], object: %{"a" => 1}}},
      {:tool_history, [StreamChunk.tool_call("lookup", %{"q" => "x"}, %{id: "fc_1"})],
       %{
         google_tool_history: [
           %{"functionCall" => %{"id" => "fc_1", "name" => "lookup", "args" => %{"q" => "x"}}},
           %{"toolCall" => %{"id" => "t_1"}}
         ],
         finish_reason: :stop
       }},
      {:object_error_model, [StreamChunk.text("{\"a\":1}")],
       %{
         object: %{"a" => 2},
         error: "boom",
         response_model: "gemini-2.5-flash-001",
         finish_reason: :error,
         finish_reason_raw: "MALFORMED_FUNCTION_CALL",
         finish_message: "bad call"
       }},
      {:empty_response_model, [StreamChunk.text("x")], %{response_model: ""}},
      {:incomplete, [StreamChunk.text("Hel")], %{finish_reason: :incomplete}},
      {:grounding, [StreamChunk.text("x")],
       %{provider_meta: %{"google" => %{"sources" => [%{"uri" => "https://a"}]}}}},
      {:non_chunk_item, [StreamChunk.text("x"), :not_a_chunk], %{}},
      {:list_metadata_with_tool, [StreamChunk.tool_call("t", %{})], [finish_reason: :stop]},
      {:list_metadata, [StreamChunk.text("x")], [finish_reason: :stop]}
    ]
  end

  defp gemini_bodies do
    usage = %{"promptTokenCount" => 4, "candidatesTokenCount" => 2, "totalTokenCount" => 6}

    detailed_usage = %{
      "promptTokenCount" => 10,
      "candidatesTokenCount" => 5,
      "thoughtsTokenCount" => 3,
      "cachedContentTokenCount" => 4,
      "toolUsePromptTokenCount" => 2,
      "totalTokenCount" => 20
    }

    candidate = fn parts, finish ->
      %{"content" => %{"role" => "model", "parts" => parts}, "finishReason" => finish}
    end

    body = fn candidates -> %{"candidates" => candidates, "usageMetadata" => usage} end

    [
      body.([candidate.([%{"text" => "Hello"}], "STOP")]),
      Map.put(body.([candidate.([%{"text" => "Hello"}], "STOP")]), "responseId", "r_1"),
      Map.put(body.([candidate.([%{"text" => "Hello"}], "STOP")]), "id", "given_id"),
      Map.put(
        body.([candidate.([%{"text" => "Hello"}], "STOP")]),
        "modelVersion",
        "gemini-2.5-flash-001"
      ),
      body.([
        candidate.(
          [
            %{"text" => "Think", "thought" => true, "thoughtSignature" => "sig_t"},
            %{"text" => "More", "thought" => true},
            %{"text" => "Hello"}
          ],
          "STOP"
        )
      ]),
      body.([
        candidate.(
          [%{"text" => "Signed", "thoughtSignature" => "sig_text"}, %{"text" => ""}],
          "STOP"
        )
      ]),
      body.([
        candidate.(
          [
            %{"text" => "Think", "thought" => true},
            %{"text" => "", "thoughtSignature" => "sig_empty"},
            %{"text" => "Answer", "thoughtSignature" => ""}
          ],
          "STOP"
        )
      ]),
      body.([
        candidate.(
          [
            %{"text" => "Calling"},
            %{
              "functionCall" => %{"name" => "lookup", "args" => %{"q" => "x"}},
              "thoughtSignature" => "sig_fc"
            },
            %{"functionCall" => %{"id" => "fc_2", "name" => "lookup", "args" => %{"q" => "y"}}},
            %{"functionCall" => %{"name" => "other"}}
          ],
          "STOP"
        )
      ]),
      body.([
        candidate.(
          [
            %{"functionCall" => %{"id" => "fc_1", "name" => "lookup", "args" => %{}}},
            %{"toolCall" => %{"id" => "t_1", "toolType" => "GOOGLE_SEARCH"}},
            %{"toolResponse" => %{"id" => "t_1", "response" => %{}}}
          ],
          "STOP"
        )
      ]),
      body.([candidate.([%{"functionCall" => %{"id" => nil, "name" => "n"}}], "MAX_TOKENS")]),
      body.([
        candidate.([%{"text" => "One"}], "STOP"),
        candidate.([%{"text" => "Two"}], "STOP")
      ]),
      body.([
        Map.put(candidate.([%{"text" => "Grounded"}], "STOP"), "groundingMetadata", %{
          "webSearchQueries" => ["elixir", "erlang"],
          "groundingChunks" => [
            %{"web" => %{"uri" => "https://a", "title" => "A"}},
            %{"web" => %{"uri" => "https://b"}},
            %{"retrievedContext" => %{}}
          ],
          "groundingSupports" => []
        })
      ]),
      body.([Map.put(candidate.([%{"text" => "x"}], "STOP"), "groundingMetadata", %{})]),
      body.([%{"finishReason" => "SAFETY", "safetyRatings" => [%{"blocked" => true}]}]),
      body.([%{"content" => %{}, "finishReason" => "RECITATION"}]),
      body.([candidate.([%{"text" => "Cut"}], "MAX_TOKENS")]),
      body.([candidate.([%{"text" => "x"}], "PROHIBITED_CONTENT")]),
      body.([
        Map.put(
          candidate.([%{"text" => "x"}], "UNEXPECTED_TOOL_CALL"),
          "finishMessage",
          "Unexpected tool call"
        )
      ]),
      body.([candidate.([%{"text" => "x"}], "OTHER")]),
      body.([candidate.([%{"text" => "x"}], nil)]),
      body.([%{}]),
      body.([]),
      %{
        "candidates" => [candidate.([%{"text" => "x"}], "STOP")],
        "usageMetadata" => detailed_usage
      },
      %{"candidates" => [candidate.([%{"text" => "x"}], "STOP")]},
      %{"promptFeedback" => %{"blockReason" => "SAFETY"}, "usageMetadata" => usage},
      %{},
      body.([
        candidate.(
          [
            %{"text" => "Here"},
            %{"inlineData" => %{"mimeType" => "image/png", "data" => "aGVsbG8="}}
          ],
          "STOP"
        )
      ]),
      body.([candidate.([%{"text" => "{\"name\":\"Ada\",\"age\":36}"}], "STOP")]),
      body.([candidate.([%{"text" => "```json\n{\"name\":\"Ada\",}\n```"}], "STOP")]),
      body.([candidate.([%{"text" => "[1, 2]"}], "STOP")]),
      body.([candidate.([%{"text" => "42"}], "STOP")]),
      body.([
        candidate.(
          [
            %{"text" => "Thinking", "thought" => true},
            %{"text" => "{\"a\":", "thoughtSignature" => "sig_j"},
            %{"text" => "1}"}
          ],
          "STOP"
        )
      ]),
      body.([
        candidate.(
          [
            %{
              "functionCall" => %{
                "name" => "structured_output",
                "args" => %{"name" => "Ada", "age" => 36}
              }
            }
          ],
          "STOP"
        )
      ]),
      "not json",
      [%{"candidates" => []}]
    ]
  end
end

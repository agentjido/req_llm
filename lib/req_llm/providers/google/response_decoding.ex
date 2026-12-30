defmodule ReqLLM.Providers.Google.ResponseDecoding do
  @moduledoc false

  alias ReqLLM.Providers.Google.ModelCapabilities
  alias ReqLLM.Providers.Google.ToolHistory
  alias ReqLLM.Providers.Google.Usage

  import ReqLLM.Provider.Utils,
    only: [ensure_parsed_body: 1]

  defp normalize_embedding_response(%{"embedding" => %{"values" => values}} = body)
       when is_list(values) do
    %{"data" => [%{"index" => 0, "embedding" => values}]}
    |> maybe_put_embedding_usage_metadata(body)
  end

  defp normalize_embedding_response(%{"embeddings" => embeddings} = body)
       when is_list(embeddings) do
    data =
      embeddings
      |> Enum.with_index()
      |> Enum.map(fn
        {%{"values" => values}, idx} ->
          %{"index" => idx, "embedding" => values}

        {other, idx} ->
          vals = get_in(other, ["embedding", "values"]) || other["values"] || []
          %{"index" => idx, "embedding" => vals}
      end)

    %{"data" => data}
    |> maybe_put_embedding_usage_metadata(body)
  end

  defp normalize_embedding_response(other), do: other

  defp maybe_put_embedding_usage_metadata(normalized, body) do
    case Map.get(body, "usageMetadata") do
      usage_metadata when is_map(usage_metadata) ->
        Map.put(normalized, "usageMetadata", usage_metadata)

      _ ->
        normalized
    end
  end

  @spec decode_generate_content_response({Req.Request.t(), Req.Response.t()}) ::
          {Req.Request.t(), Req.Response.t() | Exception.t()}
  def decode_generate_content_response({req, resp}) do
    case resp.status do
      200 ->
        operation = req.options[:operation]
        is_streaming = req.options[:stream] == true

        case operation do
          :embedding ->
            body = ensure_parsed_body(resp.body)
            normalized = normalize_embedding_response(body)
            {req, %{resp | body: normalized}}

          :image when not is_streaming ->
            model_name = ReqLLM.ModelId.normalize(req.options[:model], "google")
            body = ensure_parsed_body(resp.body)
            merged_response = decode_image_response(req, model_name, body)
            {req, %{resp | body: merged_response}}

          :object when not is_streaming ->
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

          _ when is_streaming ->
            ReqLLM.Provider.Defaults.default_decode_response({req, resp})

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
              if ModelCapabilities.gemini_3_or_later?(model),
                do: ToolHistory.replay_parts(first_candidate_parts(body))

            response_with_reasoning =
              response
              |> Usage.put_google_cache_fact(body)
              |> attach_reasoning_details(reasoning_details)
              |> ToolHistory.preserve(replay_parts)

            tool_usage = Usage.google_tool_usage(body, model)
            image_usage = Usage.google_image_usage(body)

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
              response_with_grounding
              |> put_raw_finish_provider_meta(body)
              |> ReqLLM.Providers.Google.GeneratedMedia.buffered(
                first_candidate_parts(body),
                req.options
              )

            merged_response =
              ReqLLM.Context.merge_response(
                req.options[:context] || %ReqLLM.Context{messages: []},
                response_with_raw_finish
              )

            {req, %{resp | body: merged_response}}
        end

      status ->
        err =
          ReqLLM.Error.API.Response.exception(
            reason: "Google API error",
            status: status,
            response_body: resp.body
          )

        {req, err}
    end
  end

  defp decode_image_response(req, model_name, %{} = body) do
    if Map.has_key?(body, "predictions") do
      decode_imagen_response(req, model_name, body)
    else
      decode_gemini_image_response(req, model_name, body)
    end
  end

  defp decode_gemini_image_response(req, model_name, %{} = body) do
    parts = extract_candidate_parts(body)

    content_parts =
      parts
      |> Enum.map(&decode_image_part/1)
      |> Enum.reject(&is_nil/1)

    message = %ReqLLM.Message{role: :assistant, content: content_parts}

    usage =
      case Map.get(body, "usageMetadata") do
        usage_metadata when is_map(usage_metadata) -> Usage.normalize_google_usage(usage_metadata)
        _ -> %{}
      end

    image_usage = Usage.google_image_usage(body)
    usage = Usage.maybe_put_image_usage(usage, image_usage)
    usage = if usage != %{}, do: usage

    base_response = %ReqLLM.Response{
      id: image_response_id(),
      model: model_name,
      context: req.options[:context] || %ReqLLM.Context{messages: []},
      message: message,
      object: nil,
      stream?: false,
      stream: nil,
      usage: usage,
      finish_reason: :stop,
      provider_meta: %{"google" => Map.delete(body, "candidates")},
      error: nil
    }

    ReqLLM.Context.merge_response(base_response.context, base_response)
  end

  defp decode_imagen_response(req, model_name, %{} = body) do
    content_parts =
      body
      |> Map.get("predictions", [])
      |> Enum.map(&decode_imagen_prediction/1)
      |> Enum.reject(&is_nil/1)

    base_response = %ReqLLM.Response{
      id: image_response_id(),
      model: model_name,
      context: req.options[:context] || %ReqLLM.Context{messages: []},
      message: %ReqLLM.Message{role: :assistant, content: content_parts},
      object: nil,
      stream?: false,
      stream: nil,
      usage: nil,
      finish_reason: :stop,
      provider_meta: %{"google" => Map.delete(body, "predictions")},
      error: nil
    }

    ReqLLM.Context.merge_response(base_response.context, base_response)
  end

  defp extract_candidate_parts(%{"candidates" => candidates}) when is_list(candidates) do
    Enum.flat_map(candidates, fn
      %{"content" => %{"parts" => parts}} when is_list(parts) -> parts
      _ -> []
    end)
  end

  defp extract_candidate_parts(_), do: []

  defp decode_image_part(%{"text" => text}) when is_binary(text) and text != "" do
    %ReqLLM.Message.ContentPart{type: :text, text: text}
  end

  defp decode_image_part(%{"inlineData" => inline}) when is_map(inline) do
    decode_inline_data(inline)
  end

  defp decode_image_part(%{"inline_data" => inline}) when is_map(inline) do
    decode_inline_data(inline)
  end

  defp decode_image_part(_), do: nil

  defp decode_imagen_prediction(%{"bytesBase64Encoded" => b64, "mimeType" => mime_type})
       when is_binary(b64) and is_binary(mime_type) do
    %ReqLLM.Message.ContentPart{type: :image, data: Base.decode64!(b64), media_type: mime_type}
  end

  defp decode_imagen_prediction(%{"gcsUri" => uri, "mimeType" => mime_type})
       when is_binary(uri) and is_binary(mime_type) do
    ReqLLM.Message.ContentPart.image_url(uri, %{media_type: mime_type})
  end

  defp decode_imagen_prediction(_), do: nil

  defp decode_inline_data(%{"data" => b64, "mimeType" => mime_type})
       when is_binary(b64) and is_binary(mime_type) do
    %ReqLLM.Message.ContentPart{type: :image, data: Base.decode64!(b64), media_type: mime_type}
  end

  defp decode_inline_data(%{"data" => b64, "mime_type" => mime_type})
       when is_binary(b64) and is_binary(mime_type) do
    %ReqLLM.Message.ContentPart{type: :image, data: Base.decode64!(b64), media_type: mime_type}
  end

  defp decode_inline_data(_), do: nil

  defp image_response_id do
    "img_" <> (:crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false))
  end

  defp add_usage_details(%ReqLLM.Response{} = response, tool_usage, image_usage) do
    usage = response.usage

    usage =
      if map_size(tool_usage) > 0 do
        Map.put(usage, :tool_usage, tool_usage)
      else
        usage
      end

    usage = Usage.maybe_put_image_usage(usage, image_usage)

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

  # Non-streaming counterpart of put_raw_finish_meta/3. Normalization collapses
  # the abort reasons into "error" (or, before the clause above, into "stop"),
  # so without this the caller cannot tell UNEXPECTED_TOOL_CALL from any other
  # failure on this path — the streaming path has carried the raw value since
  # the finish-reason-preservation commit.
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

          # Return as text content (like OpenAI json_schema mode)
          # ReqLLM.Response.unwrap_object will parse the JSON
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
    response = Usage.put_google_cache_fact(response, body)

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

    response
    |> Usage.put_google_cache_fact(body)
    |> attach_function_call_thought_signatures(body)
  end

  defp object_response_has_function_call?(body) do
    body
    |> first_candidate_parts()
    |> Enum.any?(&function_call_part?/1)
  end

  @spec first_candidate_parts(term()) :: [map()]
  def first_candidate_parts(%{"candidates" => [%{"content" => %{"parts" => parts}} | _]})
      when is_list(parts), do: parts

  def first_candidate_parts(_body), do: []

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

      # Preserve thoughtSignature from Gemini response so consumers can
      # cache and round-trip it for multi-turn tool calling with thinking models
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
      case Enum.split(response.context.messages, -1) do
        {init, [last]} when is_struct(last, ReqLLM.Message) and last.role == message.role ->
          updated_last = %{last | reasoning_details: details}
          %{response.context | messages: init ++ [updated_last]}

        _ ->
          response.context
      end

    %{response | message: updated_message, context: updated_context}
  end

  defp attach_reasoning_details(response, _details), do: response

  # Preserve the provider's original finishReason (and finishMessage, when
  # present) alongside the normalized value. Normalization collapses every
  # unrecognized reason (MALFORMED_FUNCTION_CALL, UNEXPECTED_TOOL_CALL,
  # OTHER, ...) into "error", which makes provider failures undiagnosable
  # downstream.
  defp put_raw_finish_meta(meta, finish_reason, data) do
    finish_message =
      case data do
        %{"candidates" => [%{"finishMessage" => message} | _]} when is_binary(message) -> message
        _ -> nil
      end

    meta
    |> Map.put(:finish_reason_raw, finish_reason)
    |> then(fn m ->
      if finish_message, do: Map.put(m, :finish_message, finish_message), else: m
    end)
  end

  defp normalize_google_finish_reason("STOP"), do: "stop"
  defp normalize_google_finish_reason("MAX_TOKENS"), do: "length"
  defp normalize_google_finish_reason("SAFETY"), do: "content_filter"
  defp normalize_google_finish_reason("RECITATION"), do: "content_filter"

  # Gemini flags generated content under several names beyond SAFETY. The proto
  # describes this whole group in the same words — "the response candidate
  # content was flagged for ..." — so they are one outcome wearing different
  # labels and normalize the same way. Collapsing them into "error" instead
  # makes a deterministic, non-retryable stop look like a transient provider
  # fault, which callers then retry pointlessly.
  #
  # Source of truth is the FinishReason enum in googleapis/googleapis
  # (google/ai/generativelanguage/v1beta/generative_service.proto). Cross-check
  # both generated clients before adding names: the public REST reference omits
  # the IMAGE_* values, and google-genai's Python types omit
  # TOO_MANY_TOOL_CALLS, so neither is complete on its own.
  #
  # Deliberately NOT mapped here, because they are not content flags and want
  # different handling than "the model refused": UNEXPECTED_TOOL_CALL (a tool
  # call with no tools enabled in the request — a request-construction fault),
  # TOO_MANY_TOOL_CALLS (the system aborted a tool-call runaway), NO_IMAGE /
  # IMAGE_OTHER, and OTHER. Retrying most of these is equally futile, but they
  # need a non-retryable non-refusal classification that does not exist yet, so
  # they keep the existing "error" behaviour rather than borrow the wrong one.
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
    normalized = Usage.normalize_google_usage(usage)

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

  # Decode Google streaming events.
  #
  # Google's :streamGenerateContent endpoint returns JSON array format (not SSE) for 2.5 models.
  # This function handles both formats:
  # - SSE format: %{data: {...}}
  # - JSON array element: raw map from parsed JSON array
  @spec decode_google_event(map(), LLMDB.Model.t()) :: [ReqLLM.StreamChunk.t()]
  def decode_google_event(data, model) when is_map(data) do
    # Extract grounding metadata if present (for Google Search grounding)
    grounding_data = extract_grounding_metadata(data)
    provider_meta = if grounding_data, do: %{"google" => grounding_data}

    case data do
      %{
        "candidates" => [%{"content" => %{"parts" => parts}, "finishReason" => finish_reason} | _],
        "usageMetadata" => usage
      }
      when finish_reason != nil ->
        chunks = extract_chunks_from_parts(parts)

        meta =
          %{
            usage: convert_google_usage_for_streaming(usage),
            finish_reason: normalize_google_finish_reason(finish_reason),
            model: model.id,
            terminal?: true
          }
          |> put_raw_finish_meta(finish_reason, data)

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        chunks ++ [ReqLLM.StreamChunk.meta(meta)]

      %{
        "candidates" => [%{"content" => %{"parts" => parts}, "finishReason" => finish_reason} | _]
      }
      when finish_reason != nil ->
        chunks = extract_chunks_from_parts(parts)

        meta =
          %{
            finish_reason: normalize_google_finish_reason(finish_reason),
            terminal?: true
          }
          |> put_raw_finish_meta(finish_reason, data)

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        chunks ++ [ReqLLM.StreamChunk.meta(meta)]

      %{"candidates" => [%{"content" => %{"parts" => parts}} | _], "usageMetadata" => usage} ->
        chunks = extract_chunks_from_parts(parts)

        meta = %{
          usage: convert_google_usage_for_streaming(usage),
          model: model.id
        }

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        chunks ++ [ReqLLM.StreamChunk.meta(meta)]

      %{"candidates" => [%{"content" => %{"parts" => parts}} | _]} ->
        chunks = extract_chunks_from_parts(parts)

        if provider_meta do
          chunks ++ [ReqLLM.StreamChunk.meta(%{provider_meta: provider_meta})]
        else
          chunks
        end

      %{
        "candidates" => [%{"finishReason" => finish_reason} | _],
        "usageMetadata" => usage
      }
      when finish_reason != nil ->
        meta =
          %{
            usage: convert_google_usage_for_streaming(usage),
            finish_reason: normalize_google_finish_reason(finish_reason),
            model: model.id,
            terminal?: true
          }
          |> put_raw_finish_meta(finish_reason, data)

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        [ReqLLM.StreamChunk.meta(meta)]

      %{"candidates" => [%{"finishReason" => finish_reason} | _]}
      when finish_reason != nil ->
        meta =
          %{
            finish_reason: normalize_google_finish_reason(finish_reason),
            terminal?: true
          }
          |> put_raw_finish_meta(finish_reason, data)

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        [ReqLLM.StreamChunk.meta(meta)]

      %{"usageMetadata" => usage} ->
        meta = %{
          usage: convert_google_usage_for_streaming(usage),
          model: model.id,
          terminal?: true
        }

        meta = if provider_meta, do: Map.put(meta, :provider_meta, provider_meta), else: meta
        [ReqLLM.StreamChunk.meta(meta)]

      _ ->
        []
    end
  end

  defp extract_chunks_from_parts(parts) do
    parts
    |> Enum.flat_map(fn part ->
      cond do
        Map.has_key?(part, "text") ->
          text = Map.get(part, "text")

          signature = Map.get(part, "thoughtSignature")

          cond do
            Map.get(part, "thought", false) and text != "" ->
              meta = if signature, do: %{signature: signature}, else: %{}
              [ReqLLM.StreamChunk.thinking(text, meta)]

            signed_text_part?(part) ->
              [ReqLLM.StreamChunk.text(text, text_thought_signature_metadata(part))]

            text != "" ->
              [ReqLLM.StreamChunk.text(text)]

            true ->
              []
          end

        Map.has_key?(part, "functionCall") ->
          call = part["functionCall"]
          name = call["name"]
          args = call["args"] || %{}
          call_id = Map.get(call, "id", "call_#{System.unique_integer([:positive])}")
          meta = %{id: call_id}
          # Preserve thoughtSignature from Gemini response for consumers that
          # need to cache and round-trip it (e.g., OpenAI-compatible proxies)
          meta =
            case Map.get(part, "thoughtSignature") do
              nil -> meta
              sig -> Map.put(meta, :thought_signature, sig)
            end

          [ReqLLM.StreamChunk.tool_call(name, args, meta)]

        true ->
          []
      end
    end)
  end

  defp convert_google_usage_for_streaming(nil),
    do: %{
      input_tokens: 0,
      output_tokens: 0,
      total_tokens: 0,
      cached_tokens: 0,
      reasoning_tokens: 0,
      tool_use_input_tokens: 0
    }

  defp convert_google_usage_for_streaming(usage_metadata) do
    Usage.normalize_google_usage(usage_metadata)
  end
end

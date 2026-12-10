defmodule ReqLLM.Providers.Google.ResponseDecoder do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]
  import ReqLLM.Providers.Google.ImageDecoder, only: [decode_image_response: 3]
  import ReqLLM.Providers.Google.ModelSupport, only: [gemini_3_or_later?: 1]
  import ReqLLM.Providers.Google.Options, only: [interactions_request?: 1]

  import ReqLLM.Providers.Google.Usage,
    only: [convert_google_usage: 1, google_image_usage: 1, google_tool_usage: 2]

  alias ReqLLM.Provider.Defaults.OpenAIDecoder
  alias ReqLLM.Providers.Google.InteractionsAPI
  alias ReqLLM.Providers.Google.ResponseBuilder
  alias ReqLLM.Providers.Google.ToolHistory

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

  def decode_response({req, resp}) do
    if interactions_request?(req) do
      InteractionsAPI.decode_response({req, resp})
    else
      decode_generate_content_response({req, resp})
    end
  end

  defp decode_generate_content_response({req, resp}) do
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
            {req, %{resp | body: decode_buffered_generation(req, resp, :object)}}

          _ when is_streaming ->
            ReqLLM.Provider.Defaults.default_decode_response({req, resp})

          _ ->
            {req, %{resp | body: decode_buffered_generation(req, resp, :chat)}}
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

  defp decode_buffered_generation(req, resp, operation) do
    model_name = ReqLLM.ModelId.normalize(req.options[:model], "google")
    model = LLMDB.Model.new!(%{id: model_name, provider: :google})
    body = ensure_parsed_body(resp.body)

    opts = [
      context: req.options[:context] || %ReqLLM.Context{messages: []},
      operation: operation,
      request_options: req.options
    ]

    {:ok, reduction} = ResponseBuilder.from_buffered(body, model, opts)
    {:ok, response} = ResponseBuilder.to_response(reduction, opts)
    response
  end

  def buffered_output(body, model, opts) do
    case Keyword.get(opts, :operation) do
      :object -> object_buffered_output(body, model, Keyword.get(opts, :request_options, %{}))
      _operation -> chat_buffered_output(body, model)
    end
  end

  defp chat_buffered_output(body, model) do
    grounding_metadata = extract_grounding_metadata(body)
    openai_format = convert_google_to_openai_format(body)
    reasoning_details = extract_reasoning_details_from_openai_format(openai_format)
    {chunks, metadata} = OpenAIDecoder.buffered_output(openai_format, model)

    replay_parts =
      if gemini_3_or_later?(model),
        do: ToolHistory.replay_parts(first_candidate_parts(body))

    google_buffered = %{
      mode: :chat,
      body: body,
      reasoning_details: reasoning_details,
      replay_parts: replay_parts,
      tool_usage: google_tool_usage(body, model),
      image_usage: google_image_usage(body),
      grounding_metadata: grounding_metadata
    }

    {chunks, Map.put(metadata, :google_buffered, google_buffered)}
  end

  defp object_buffered_output(body, model, request_options) do
    {mode, openai_format} =
      if object_response_has_function_call?(body) do
        {:object_function_call, convert_google_to_openai_format(body)}
      else
        {:object_json, convert_google_json_mode_to_openai_format(body)}
      end

    {chunks, metadata} = OpenAIDecoder.buffered_output(openai_format, model)

    google_buffered = %{
      mode: mode,
      body: body,
      object_options: request_options
    }

    {chunks, Map.put(metadata, :google_buffered, google_buffered)}
  end

  @doc false
  def extract_grounding_metadata(%{"candidates" => [candidate | _]}) do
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

  def extract_grounding_metadata(_), do: nil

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
  def put_raw_finish_provider_meta(%ReqLLM.Response{} = response, body) when is_map(body) do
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

  defp object_response_has_function_call?(body) do
    body
    |> first_candidate_parts()
    |> Enum.any?(&function_call_part?/1)
  end

  @doc false
  def first_candidate_parts(%{"candidates" => [%{"content" => %{"parts" => parts}} | _]})
      when is_list(parts), do: parts

  def first_candidate_parts(_body), do: []

  @doc false
  def function_call_part?(%{"functionCall" => %{}}), do: true
  def function_call_part?(_part), do: false

  @doc false
  def signed_text_part?(%{"text" => _, "thoughtSignature" => signature} = part)
      when is_binary(signature) and signature != "",
      do: not Map.get(part, "thought", false)

  def signed_text_part?(_part), do: false

  @doc false
  def text_thought_signature_metadata(part) do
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

  @doc false
  def normalize_google_finish_reason("STOP"), do: "stop"
  def normalize_google_finish_reason("MAX_TOKENS"), do: "length"
  def normalize_google_finish_reason("SAFETY"), do: "content_filter"
  def normalize_google_finish_reason("RECITATION"), do: "content_filter"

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
  def normalize_google_finish_reason("BLOCKLIST"), do: "content_filter"
  def normalize_google_finish_reason("PROHIBITED_CONTENT"), do: "content_filter"
  def normalize_google_finish_reason("SPII"), do: "content_filter"
  def normalize_google_finish_reason("LANGUAGE"), do: "content_filter"
  def normalize_google_finish_reason("IMAGE_SAFETY"), do: "content_filter"
  def normalize_google_finish_reason("IMAGE_PROHIBITED_CONTENT"), do: "content_filter"
  def normalize_google_finish_reason("IMAGE_RECITATION"), do: "content_filter"

  def normalize_google_finish_reason("OTHER"), do: "error"
  def normalize_google_finish_reason(_), do: "error"
end

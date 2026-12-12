defmodule ReqLLM.Providers.Google.ResponseDecoder do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [ensure_parsed_body: 1]
  import ReqLLM.Providers.Google.ImageDecoder, only: [decode_image_response: 3]
  import ReqLLM.Providers.Google.ModelSupport, only: [gemini_3_or_later?: 1]
  import ReqLLM.Providers.Google.Options, only: [interactions_request?: 1]

  import ReqLLM.Providers.Google.Usage,
    only: [convert_google_usage: 1, google_image_usage: 1, google_tool_usage: 2]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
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

  @spec decode_response(Request.t(), HTTPResponse.t()) :: {:ok, term()} | {:error, Exception.t()}
  def decode_response(%Request{} = req, %HTTPResponse{} = resp) do
    operation = Request.get_private(req, :operation) || Request.get_option(req, :operation)

    cond do
      operation == :evaluate ->
        ReqLLM.Evaluation.Protocol.decode_response(req, resp)

      interactions_request?(req) ->
        InteractionsAPI.decode_response(req, resp)

      true ->
        decode_generate_content_response(req, resp, operation)
    end
  end

  @spec decode_body(term(), LLMDB.Model.t(), keyword()) ::
          {:ok, term()} | {:error, Exception.t()}
  def decode_body(body, %LLMDB.Model{} = model, opts \\ []) when is_list(opts) do
    parsed_body = ensure_parsed_body(body)
    operation = Keyword.get(opts, :operation)

    case operation do
      :embedding ->
        {:ok, normalize_embedding_response(parsed_body)}

      :image ->
        req_or_ctx = Keyword.get(opts, :request) || %{options: opts}
        {:ok, decode_image_response(req_or_ctx, model.id, parsed_body)}

      :object ->
        {:ok, decode_buffered_generation(parsed_body, model, :object, opts)}

      _other ->
        {:ok, decode_buffered_generation(parsed_body, model, :chat, opts)}
    end
  end

  defp decode_generate_content_response(req, %HTTPResponse{status: status} = resp, operation)
       when status in 200..299 do
    decode_body(resp.body, resolve_model(req),
      operation: operation,
      context: resolve_context(req),
      request_options: resolve_request_options(req),
      request: req
    )
  end

  defp decode_generate_content_response(_req, %HTTPResponse{status: status} = resp, _operation) do
    {:error, ReqLLM.HTTPErrorMapping.api_response("Google API error", status, resp.body)}
  end

  defp decode_buffered_generation(body, model, operation, opts) do
    request_options = normalize_request_options(Keyword.get(opts, :request_options, %{}))

    builder_opts = [
      context: Keyword.get(opts, :context) || %ReqLLM.Context{messages: []},
      operation: operation,
      request_options: request_options
    ]

    {:ok, reduction} = ResponseBuilder.from_buffered(body, model, builder_opts)
    {:ok, response} = ResponseBuilder.to_response(reduction, builder_opts)
    response
  end

  defp normalize_request_options(opts) when is_map(opts), do: opts
  defp normalize_request_options(opts) when is_list(opts), do: Map.new(opts)
  defp normalize_request_options(_opts), do: %{}

  defp resolve_model(req) do
    case Request.get_private(req, :model) || Request.get_private(req, :req_llm_model) do
      %LLMDB.Model{} = model ->
        model

      _other ->
        model_name = resolve_model_name(req)
        LLMDB.Model.new!(%{id: model_name, provider: :google})
    end
  end

  defp resolve_model_name(req) do
    case Request.get_private(req, :model) || Request.get_private(req, :req_llm_model) do
      %LLMDB.Model{id: id} -> id
      _other -> ReqLLM.ModelId.normalize(Request.get_option(req, :model), "google")
    end
  end

  defp resolve_context(req) do
    Request.get_private(req, :context) ||
      Request.get_option(req, :context) ||
      %ReqLLM.Context{messages: []}
  end

  defp resolve_request_options(req) do
    private_opts =
      case Request.get_private(req, :options) do
        opts when is_list(opts) -> Map.new(opts)
        opts when is_map(opts) -> opts
        _other -> %{}
      end

    Map.merge(private_opts, req.options)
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
              {_, reason} -> ReqLLM.Provider.FinishReason.normalize(:gemini, reason)
            end

          %{
            "message" => message,
            "finish_reason" => finish_reason
          }

        %{"content" => content, "finishReason" => finish_reason} when is_map(content) ->
          %{
            "message" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => ReqLLM.Provider.FinishReason.normalize(:gemini, finish_reason)
          }

        %{"finishReason" => finish_reason} when is_binary(finish_reason) ->
          %{
            "message" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => ReqLLM.Provider.FinishReason.normalize(:gemini, finish_reason)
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

          %{
            "message" => %{
              "role" => "assistant",
              "content" => json_text
            },
            "finish_reason" =>
              ReqLLM.Provider.FinishReason.normalize(:gemini, candidate["finishReason"])
          }

        %{"finishReason" => finish_reason} when is_binary(finish_reason) ->
          %{
            "message" => %{"role" => "assistant", "content" => ""},
            "finish_reason" => ReqLLM.Provider.FinishReason.normalize(:gemini, finish_reason)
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
end

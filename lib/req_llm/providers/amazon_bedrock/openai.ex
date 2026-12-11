defmodule ReqLLM.Providers.AmazonBedrock.OpenAI do
  @moduledoc """
  OpenAI model family support for AWS Bedrock.

  Handles OpenAI's OSS models (gpt-oss-120b, gpt-oss-20b) on AWS Bedrock.

  This module acts as a thin adapter between Bedrock's AWS-specific wrapping
  and OpenAI's native Chat Completions format.
  """

  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Providers.AmazonBedrock
  alias ReqLLM.Providers.AmazonBedrock.OpenAI.ResponseBuilder
  alias ReqLLM.Providers.OpenAI.AdapterHelpers

  @doc """
  Returns whether this model family supports toolChoice in Bedrock Converse API.
  """
  def supports_converse_tool_choice?, do: false

  @doc """
  Formats a ReqLLM context into OpenAI request format for Bedrock.

  Uses standard OpenAI Chat Completions format with Bedrock-specific restrictions:
  - Tool response messages must NOT include the "name" field (Bedrock limitation)

  For :object operations, creates a synthetic "structured_output" tool to
  leverage tool calling for structured JSON output.
  """
  def format_request(model_id, context, opts) do
    operation = opts[:operation]

    {context, opts} =
      if operation == :object do
        prepare_structured_output_context(context, opts)
      else
        {context, opts}
      end

    tools = opts[:tools] || Map.get(context, :tools, [])
    model = LLMDB.Model.new!(%{id: model_id, provider: :amazon_bedrock})

    build_opts =
      opts
      |> Keyword.drop([:model, :tools, :operation])
      |> Keyword.merge(operation: operation || :chat, tools: tools)

    body =
      (operation || :chat)
      |> Defaults.default_build_body(model, context, build_opts)
      |> AdapterHelpers.translate_tool_choice_format()

    messages = body[:messages]

    if is_list(messages) do
      updated_messages = strip_name_from_tool_messages(messages)

      if is_map_key(body, :messages) do
        Map.put(body, :messages, updated_messages)
      else
        Map.put(body, "messages", updated_messages)
      end
    else
      body
    end
  end

  defp strip_name_from_tool_messages(messages) when is_list(messages) do
    Enum.map(messages, fn message ->
      role = message[:role]

      if role == "tool" do
        Map.drop(message, [:name, "name"])
      else
        message
      end
    end)
  end

  defp prepare_structured_output_context(context, opts) do
    compiled_schema = Keyword.fetch!(opts, :compiled_schema)

    structured_output_tool =
      ReqLLM.Tool.new!(
        name: "structured_output",
        description: "Generate structured output matching the provided schema",
        parameter_schema: compiled_schema.schema,
        callback: fn _args -> {:ok, "structured output generated"} end
      )

    existing_tools = Map.get(context, :tools, [])
    updated_context = Map.put(context, :tools, [structured_output_tool | existing_tools])

    updated_opts =
      opts
      |> Keyword.put(:tools, [structured_output_tool | Keyword.get(opts, :tools, [])])
      |> Keyword.put(
        :tool_choice,
        %{type: "function", function: %{name: "structured_output"}}
      )

    {updated_context, updated_opts}
  end

  @doc """
  Parses OpenAI response from Bedrock into ReqLLM format.

  Manually decodes the OpenAI Chat Completions format.

  For :object operations, extracts the structured output from the tool call.
  """
  def parse_response(body, opts) when is_map(body) do
    with {:ok, reduction} <- ResponseBuilder.from_buffered(body, opts[:model], opts) do
      ResponseBuilder.to_response(reduction, opts)
    end
  end

  @doc false
  @spec buffered_output(map(), term()) ::
          {:ok, {[ReqLLM.StreamChunk.t()], map()}} | {:error, String.t()}
  def buffered_output(body, opts) do
    with {:ok, choices} <- Map.fetch(body, "choices"),
         [choice | _] <- choices,
         {:ok, message_data} <- Map.fetch(choice, "message") do
      message = parse_message(message_data)

      usage = Map.get(body, "usage", %{})

      raw_finish_reason = Map.get(choice, "finish_reason")

      finish_reason =
        ReqLLM.Provider.FinishReason.normalize(:openai_chat_stop_default, raw_finish_reason)

      metadata = %{
        response_id: Map.get(body, "id", "unknown"),
        response_model: Map.get(body, "model", opts[:model] || "openai.gpt-oss-20b-1:0"),
        usage: parse_usage(usage),
        finish_reason: finish_reason,
        raw_finish_reason: raw_finish_reason,
        provider_meta: Map.drop(body, ["choices", "usage", "id", "model"]),
        message_role: message.role,
        tool_calls?: not is_nil(message.tool_calls)
      }

      chunks =
        message_chunks(message) ++
          [ReqLLM.StreamChunk.meta(%{finish_reason: finish_reason, terminal?: true})]

      {:ok, {chunks, metadata}}
    else
      :error -> {:error, "Invalid OpenAI response format"}
      [] -> {:error, "Empty choices array"}
    end
  end

  defp message_chunks(%ReqLLM.Message{} = message) do
    content_chunks =
      Enum.map(message.content, fn %ReqLLM.Message.ContentPart{type: :text, text: text} ->
        %ReqLLM.StreamChunk{type: :content, text: text, metadata: %{}}
      end)

    tool_call_chunks =
      Enum.map(message.tool_calls || [], fn %ReqLLM.ToolCall{} = call ->
        %ReqLLM.StreamChunk{
          type: :tool_call,
          name: call.function.name,
          arguments: %{},
          metadata: %{id: call.id, buffered_arguments: call.function.arguments}
        }
      end)

    content_chunks ++ tool_call_chunks
  end

  defp parse_message(%{"role" => role, "content" => content} = data) do
    tool_calls =
      if tc_data = Map.get(data, "tool_calls") do
        Enum.map(tc_data, fn tc ->
          ReqLLM.ToolCall.new(
            tc["id"],
            get_in(tc, ["function", "name"]),
            get_in(tc, ["function", "arguments"]) || "{}"
          )
        end)
      end

    content_parts =
      if content && content != "" do
        [%ReqLLM.Message.ContentPart{type: :text, text: content}]
      else
        []
      end

    message = %ReqLLM.Message{
      role: parse_role(role),
      content: content_parts
    }

    if tool_calls do
      %{message | tool_calls: tool_calls}
    else
      message
    end
  end

  defp parse_role("assistant"), do: :assistant
  defp parse_role("user"), do: :user
  defp parse_role("system"), do: :system
  defp parse_role("tool"), do: :tool
  defp parse_role(_), do: :assistant

  defp parse_usage(usage), do: build_usage_map(usage, false)

  @doc """
  Parses a streaming chunk for OpenAI models.

  Unwraps the Bedrock-specific encoding then delegates to standard OpenAI
  SSE event parsing. Handles Bedrock-specific usage metrics.
  """
  def parse_stream_chunk(chunk, opts) when is_map(chunk) do
    with {:ok, event} <- AmazonBedrock.Response.unwrap_stream_chunk(chunk) do
      case event do
        %{"amazon-bedrock-invocationMetrics" => metrics} ->
          usage = %{
            input_tokens: Map.get(metrics, "inputTokenCount", 0),
            output_tokens: Map.get(metrics, "outputTokenCount", 0),
            cached_tokens: 0,
            reasoning_tokens: 0
          }

          {:ok, ReqLLM.StreamChunk.meta(%{usage: usage})}

        _ ->
          model_id = ReqLLM.ModelId.normalize(opts[:model], "bedrock-openai")
          model = LLMDB.Model.new!(%{id: model_id, provider: :openai})
          sse_event = %{data: event}

          case Defaults.default_decode_stream_event(sse_event, model) do
            [] -> {:ok, nil}
            chunks -> {:ok, chunks}
          end
      end
    end
  rescue
    e -> {:error, "Failed to parse stream chunk: #{inspect(e)}"}
  end

  @doc """
  Extracts usage metadata from the response body.

  Delegates to standard OpenAI usage extraction.
  """
  def extract_usage(body, _model) when is_map(body) do
    case build_usage_map(Map.get(body, "usage"), true) do
      nil -> {:error, :no_usage}
      usage -> {:ok, usage}
    end
  end

  def extract_usage(_, _), do: {:error, :no_usage}

  defp build_usage_map(
         %{"prompt_tokens" => input, "completion_tokens" => output} = usage,
         use_reported_total?
       ) do
    cached = get_in(usage, ["prompt_tokens_details", "cached_tokens"]) || 0

    total =
      if use_reported_total? do
        Map.get(usage, "total_tokens", input + output)
      else
        input + output
      end

    %{
      input_tokens: input,
      output_tokens: output,
      total_tokens: total,
      cached_tokens: cached,
      reasoning_tokens: 0
    }
  end

  defp build_usage_map(_, _), do: nil
end

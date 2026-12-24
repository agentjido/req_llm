defmodule ReqLLM.StreamResponse do
  @moduledoc """
  A streaming response container that provides both real-time streaming and asynchronous metadata.

  `StreamResponse` is the new return type for streaming operations in ReqLLM, designed to provide
  efficient access to streaming data while maintaining backward compatibility with the legacy
  Response format.

  ## Structure

  - `stream` - Lazy enumerable of `ReqLLM.StreamChunk` structs for real-time consumption
  - `metadata_handle` - Concurrent handle for metadata collection (usage, finish_reason)
  - `cancel` - Function to terminate streaming and cleanup resources
  - `model` - Model specification that generated this response
  - `context` - Conversation context for multi-turn workflows

  ## Usage Patterns

  ### Real-time streaming
  ```elixir
  {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Tell a story")

  stream_response
  |> ReqLLM.StreamResponse.tokens()
  |> Stream.each(&IO.write/1)
  |> Stream.run()
  ```

  ### Collecting complete text
  ```elixir
  {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Hello!")

  text = ReqLLM.StreamResponse.text(stream_response)
  usage = ReqLLM.StreamResponse.usage(stream_response)
  :ok = ReqLLM.StreamResponse.close(stream_response)
  ```

  ### Backward compatibility
  ```elixir
  {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Hello!")
  {:ok, legacy_response} = ReqLLM.StreamResponse.to_response(stream_response)

  # Now works with existing Response-based code
  text = ReqLLM.Response.text(legacy_response)
  ```

  ### Early cancellation
  ```elixir
  {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Long story...")

  stream_response.stream
  |> Stream.take(5)  # Take only first 5 chunks
  |> Stream.each(&IO.write/1)
  |> Stream.run()

  # Cancel remaining work and close the metadata handle
  ReqLLM.StreamResponse.close(stream_response)
  ```

  ## Design Philosophy

  This struct separates concerns between streaming data (available immediately) and
  metadata (available after completion). This allows for:

  - Zero-latency streaming of content
  - Concurrent metadata processing
  - Resource cleanup via cancellation
  - Seamless backward compatibility
  """

  alias ReqLLM.Context
  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.Response
  alias ReqLLM.Response.Stream, as: ResponseStream
  alias ReqLLM.StreamResponse.EventProjector
  alias ReqLLM.StreamResponse.MetadataHandle
  alias ReqLLM.ToolCall

  @schema Zoi.struct(__MODULE__, %{
            stream: Zoi.any() |> Zoi.required(),
            metadata_handle: Zoi.any() |> Zoi.required(),
            cancel: Zoi.any() |> Zoi.required(),
            model: Zoi.any() |> Zoi.required(),
            context: Zoi.any() |> Zoi.required()
          })

  @typedoc """
  A streaming response with concurrent metadata processing.

  Contains a stream of chunks, a handle for metadata collection, cancellation function,
  and contextual information for multi-turn conversations.

  - `stream` - Lazy stream of StreamChunk structs
  - `metadata_handle` - Handle collecting usage and finish_reason
  - `cancel` - Function to cancel streaming and cleanup resources
  - `model` - Model specification that generated this response
  - `context` - Conversation context including new messages
  """
  @type t :: %__MODULE__{
          stream: Enumerable.t(),
          metadata_handle: MetadataHandle.t(),
          cancel: (-> :ok),
          model: LLMDB.Model.t(),
          context: Context.t()
        }

  @enforce_keys Zoi.Struct.enforce_keys(@schema)
  defstruct Zoi.Struct.struct_fields(@schema)

  @spec schema() :: Zoi.schema()
  def schema, do: @schema

  @doc """
  Extract text tokens from the stream, filtering out metadata chunks.

  Returns a stream that yields only the text content from `:content` type chunks,
  suitable for real-time display or processing.

  ## Parameters

    * `stream_response` - The StreamResponse struct

  ## Returns

  A lazy stream of text strings from content chunks.

  ## Examples

      {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Hello!")

      stream_response
      |> ReqLLM.StreamResponse.tokens()
      |> Stream.each(&IO.write/1)
      |> Stream.run()

  """
  @spec tokens(t()) :: Enumerable.t()
  def tokens(%__MODULE__{stream: stream}) do
    stream
    |> Stream.filter(&(&1.type == :content))
    |> Stream.map(& &1.text)
  end

  @doc """
  Extract generated images from the stream response.

  Returns a lazy stream of `ReqLLM.Message.ContentPart` structs of type `:image`
  or `:image_url`, in arrival order. For `ReqLLM.stream_image/3` that is every
  preview frame (`metadata.partial?` true, with `partial_image_index`) followed by
  the final image (`metadata.partial?` false). Only the final image reaches
  `to_response/1`.

  Consumes the underlying chunk stream like `tokens/1`, so use one or the other.

  ## Examples

      {:ok, stream_response} = ReqLLM.stream_image("openai:gpt-image-1.5", "A red fox", partial_images: 2)

      stream_response
      |> ReqLLM.StreamResponse.images()
      |> Enum.each(fn part -> render_preview(part.data, part.metadata) end)

  """
  @spec images(t()) :: Enumerable.t()
  def images(%__MODULE__{stream: stream}) do
    stream
    |> Stream.filter(&image_chunk?/1)
    |> Stream.map(& &1.content_part)
  end

  defp image_chunk?(%ReqLLM.StreamChunk{
         type: :content_part,
         content_part: %ReqLLM.Message.ContentPart{type: type}
       }),
       do: type in [:image, :image_url]

  defp image_chunk?(_chunk), do: false

  @doc """
  Project the one consumable chunk stream into canonical tagged events.

  This is a lazy view over `stream_response.stream`; it does not create or
  buffer a second stream. Choose either the legacy chunk stream, `tokens/1`,
  or `events/1` for a response because consuming one consumes the underlying
  stream.

  A fully consumed event stream starts with `:start` and ends with exactly one
  `:finish`, `:cancelled`, or `:error` event. Output deltas and provider
  extensions retain their arrival order. Final assembled tool calls, usage,
  and warnings are emitted immediately before the terminal event. Early
  enumeration halts the underlying stream and therefore cannot deliver a
  terminal event to a consumer that has already stopped requesting values.

  Provider and transport failures encountered by this projection are yielded
  as terminal `:error` events. Consuming `stream_response.stream` directly or
  through `tokens/1` retains the existing exception behavior.

  `StreamResponse.stream` and every `StreamChunk` value remain unchanged in
  ReqLLM 1.x.

  ## Examples

      {:ok, response} = ReqLLM.stream_text("openai:gpt-4o-mini", "Hello")

      response
      |> ReqLLM.StreamResponse.events()
      |> Enum.each(fn
        %ReqLLM.StreamEvent{type: :text_delta, data: text} -> IO.write(text)
        %ReqLLM.StreamEvent{type: :error, data: error} -> IO.inspect(error)
        _event -> :ok
      end)

  """
  @spec events(t()) :: Enumerable.t()
  def events(%__MODULE__{} = stream_response) do
    EventProjector.events(stream_response)
  end

  @doc """
  Collect all text tokens into a single binary string.

  Consumes the entire stream to build the complete text response. This is a
  convenience function for cases where you want the full text but still benefit
  from streaming's concurrent metadata collection.

  ## Parameters

    * `stream_response` - The StreamResponse struct

  ## Returns

  The complete text content as a binary string.

  ## Examples

      {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Hello!")

      text = ReqLLM.StreamResponse.text(stream_response)
      #=> "Hello! How can I help you today?"

  ## Performance

  This function will consume the entire stream. If you need both streaming display
  and final text, consider splitting the stream with an intermediate collection step.
  """
  @spec text(t()) :: String.t()
  def text(%__MODULE__{} = stream_response) do
    stream_response
    |> tokens()
    |> Enum.join()
  end

  @doc """
  Extract tool call chunks from the stream.

  Returns a stream that yields only `:tool_call` type chunks, suitable for
  processing function calls made by the assistant.

  ## Parameters

    * `stream_response` - The StreamResponse struct

  ## Returns

  A lazy stream of tool call chunks.

  ## Examples

      {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Call get_time tool")

      stream_response
      |> ReqLLM.StreamResponse.tool_calls()
      |> Stream.each(fn tool_call -> IO.inspect(tool_call.name) end)
      |> Stream.run()

  """
  @spec tool_calls(t()) :: Enumerable.t()
  def tool_calls(%__MODULE__{stream: stream}) do
    stream
    |> Stream.filter(&(&1.type == :tool_call))
  end

  @doc """
  Collect all tool calls from the stream into a list.

  Consumes the stream chunks and extracts all tool call information into
  a structured format suitable for execution.

  ## Parameters

    * `stream_response` - The StreamResponse struct

  ## Returns

  A list of maps with tool call details including `:id`, `:name`, and `:arguments`.

  ## Examples

      {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Call calculator")

      tool_calls = ReqLLM.StreamResponse.extract_tool_calls(stream_response)
      #=> [%{id: "call_123", name: "calculator", arguments: %{"operation" => "add", "a" => 2, "b" => 3}}]

  """
  @spec extract_tool_calls(t()) :: [map()]
  def extract_tool_calls(%__MODULE__{stream: stream}) do
    stream
    |> ResponseStream.summarize()
    |> Map.fetch!(:tool_calls)
  end

  @typedoc """
  Result of classifying a streaming response.

  - `type` - `:tool_calls` if the model requested tool execution, `:final_answer` otherwise
  - `text` - Accumulated text content from the response
  - `thinking` - Accumulated thinking/reasoning content (if any)
  - `tool_calls` - List of complete tool calls with parsed arguments
  - `finish_reason` - The normalized finish reason (`:stop`, `:tool_calls`, `:length`, etc.)
  """
  @type classify_result :: %{
          type: :tool_calls | :final_answer,
          text: String.t(),
          thinking: String.t(),
          tool_calls: [map()],
          finish_reason: atom() | nil
        }

  @doc """
  Classify a streaming response for tool-calling workflows.

  Consumes the stream and returns a structured result indicating whether the model
  wants to call tools or has provided a final answer. This is the recommended API
  for ReAct agents and function-calling applications.

  ## Parameters

    * `stream_response` - The StreamResponse struct

  ## Returns

  A map with:
    - `type` - `:tool_calls` if the model requested tool execution, `:final_answer` otherwise
    - `text` - Accumulated text content from the response
    - `thinking` - Accumulated thinking/reasoning content
    - `tool_calls` - List of complete tool calls with parsed arguments
    - `finish_reason` - The normalized finish reason

  ## Examples

      {:ok, stream_response} = ReqLLM.stream_text(model, messages, tools: tools)

      case ReqLLM.StreamResponse.classify(stream_response) do
        %{type: :tool_calls, tool_calls: calls} ->
          # Execute tools and continue conversation
          results = Enum.map(calls, &execute_tool/1)
          # Build tool result messages and continue...

        %{type: :final_answer, text: answer} ->
          # Done - return answer to user
          {:ok, answer}
      end

  ## Classification Logic

  The classification uses multiple signals:

  1. If `tool_calls` is non-empty, type is `:tool_calls`
  2. If `finish_reason` is `:tool_calls`, type is `:tool_calls`
  3. Otherwise, type is `:final_answer`

  """
  @spec classify(t()) :: classify_result()
  def classify(%__MODULE__{stream: stream}) do
    summary = ResponseStream.summarize(stream)

    actionable_tool_calls = Enum.reject(summary.tool_calls, &ToolCall.flagged_builtin?/1)

    type =
      cond do
        actionable_tool_calls != [] -> :tool_calls
        summary.finish_reason == :tool_calls -> :tool_calls
        true -> :final_answer
      end

    %{
      type: type,
      text: summary.text,
      thinking: summary.thinking,
      tool_calls: summary.tool_calls,
      finish_reason: summary.finish_reason
    }
  end

  @doc """
  Process a stream with real-time callbacks for chunk activity and visible output.

  Unlike `to_response/1`, this function processes the stream incrementally and invokes
  callbacks as chunks arrive, enabling real-time streaming to UIs or other consumers.
  After processing completes, returns a complete Response struct with all accumulated
  data and metadata, including reconstructed tool calls.

  ## Parameters

    * `stream_response` - The StreamResponse struct to process
    * `opts` - Keyword list of options:
      * `:on_chunk` - Callback invoked immediately for every chunk that reaches
                      `process_stream/2`, including metadata-only chunks.
                      Receives the full `StreamChunk` struct.
                      Signature: `(StreamChunk.t() -> any())`
      * `:on_meta` - Callback invoked immediately for each `:meta` chunk.
                     Receives the full `StreamChunk` struct.
                     Signature: `(StreamChunk.t() -> any())`
      * `:on_result` - Callback invoked immediately for each `:content` chunk.
                       Signature: `(String.t() -> any())`
      * `:on_thinking` - Callback invoked immediately for each `:thinking` chunk.
                        Signature: `(String.t() -> any())`
      * `:on_tool_call` - Callback invoked immediately for each `:tool_call` chunk.
                         Receives the full `StreamChunk` struct.
                         Signature: `(StreamChunk.t() -> any())`

  ## Returns

  `{:ok, Response.t()}` with complete response data including:
    - All accumulated text content in `message.content`
    - All accumulated thinking content in `message.content`
    - All reconstructed tool calls in `message.tool_calls`
    - Usage metadata in `usage`
    - Finish reason in `finish_reason`

  Returns `{:error, reason}` if stream processing or metadata collection fails.

  ## Examples

      # Stream text to console and get final response
      {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Tell a story")

      {:ok, response} = ReqLLM.StreamResponse.process_stream(stream_response,
        on_result: &IO.write/1,
        on_thinking: fn thinking -> IO.puts("[Thinking: \#{thinking}]") end
      )

      # Response contains all accumulated data
      IO.inspect(response.message)  # Complete message with text and thinking
      IO.inspect(response.usage)    # Token usage metadata

      # Stream to Phoenix LiveView
      {:ok, response} = ReqLLM.StreamResponse.process_stream(stream_response,
        on_result: fn text ->
          Phoenix.PubSub.broadcast!(MyApp.PubSub, "chat:\#{id}", {:chunk, text})
        end
      )

      # Tool calls are available in the response
      tool_calls = response.message.tool_calls || []
      Enum.each(tool_calls, &execute_tool/1)

  ## Implementation Notes

  - Raw chunk callbacks fire immediately as chunks arrive, including metadata/keepalive chunks
  - Content and thinking callbacks fire immediately as chunks arrive (real-time streaming)
  - Tool calls are reconstructed from stream chunks and available in the returned Response
  - The stream is consumed exactly once (no double-consumption bugs)
  - All callbacks are optional - omitted callbacks are simply not invoked
  - The returned Response struct contains all accumulated data plus metadata
  - The metadata handle is closed before this function returns
  """
  @spec process_stream(t(), keyword()) :: {:ok, Response.t()} | {:error, term()}
  def process_stream(%__MODULE__{} = stream_response, opts \\ []) do
    callbacks = extract_callbacks(opts)

    chunks = process_stream_with_callbacks(stream_response.stream, callbacks)

    stream_response
    |> materialize_chunks(chunks)
    |> finish_conversion(stream_response)
  rescue
    error -> finish_conversion({:error, error}, stream_response)
  catch
    :exit, reason ->
      finish_conversion({:error, reason}, stream_response)

    kind, reason ->
      finish_conversion({:error, reason}, stream_response)
      :erlang.raise(kind, reason, __STACKTRACE__)
  after
    MetadataHandle.stop(stream_response.metadata_handle)
  end

  # Process stream chunks, invoking callbacks and collecting chunks
  defp process_stream_with_callbacks(stream, callbacks) do
    Enum.map(stream, fn chunk ->
      invoke_callbacks(chunk, callbacks)
      chunk
    end)
  end

  defp invoke_callbacks(chunk, callbacks) do
    if callbacks.on_chunk, do: callbacks.on_chunk.(chunk)
    if callbacks.on_meta && chunk.type == :meta, do: callbacks.on_meta.(chunk)

    case chunk.type do
      :content ->
        if callbacks.on_result && chunk.text, do: callbacks.on_result.(chunk.text)

      :thinking ->
        if callbacks.on_thinking && chunk.text, do: callbacks.on_thinking.(chunk.text)

      :tool_call ->
        if callbacks.on_tool_call, do: callbacks.on_tool_call.(chunk)

      _ ->
        :ok
    end
  end

  # Extract callbacks from options
  defp extract_callbacks(opts) do
    %{
      on_chunk: Keyword.get(opts, :on_chunk),
      on_meta: Keyword.get(opts, :on_meta),
      on_result: Keyword.get(opts, :on_result),
      on_thinking: Keyword.get(opts, :on_thinking),
      on_tool_call: Keyword.get(opts, :on_tool_call)
    }
  end

  @doc """
  Await the metadata task and return usage statistics.

  Blocks until the metadata collection task completes and returns the usage map
  containing token counts and cost information.

  Provider-native cache reads and writes surface separately as
  `cache_read_tokens` and `cache_write_tokens`. The `cached_tokens` and
  `cache_creation_tokens` fields are compatibility aliases. When the result
  came from ReqLLM's application-layer response cache instead, this function
  returns a zeroed usage map and the materialized response includes
  `provider_meta.response_cache_hit == true`.

  ## Parameters

    * `stream_response` - The StreamResponse struct

  ## Returns

  A usage map with token counts and costs, or nil if no usage data available.

  ## Examples

      {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Hello!")

      usage = ReqLLM.StreamResponse.usage(stream_response)
      #=> %{input_tokens: 8, output_tokens: 12, total_cost: 0.024}

  ## Timeout

  This function will block until metadata collection completes. The timeout is
  determined by the provider's streaming implementation.
  """
  @spec usage(t()) :: map() | nil
  def usage(%__MODULE__{metadata_handle: handle}) do
    metadata = MetadataHandle.await(handle)

    case metadata do
      %{usage: usage} when is_map(usage) -> usage
      _ -> nil
    end
  end

  @doc """
  Await the metadata task and return the finish reason.

  Blocks until the metadata collection task completes and returns the finish reason
  indicating why the generation stopped.

  ## Parameters

    * `stream_response` - The StreamResponse struct

  ## Returns

  An atom indicating the finish reason (`:stop`, `:length`, `:tool_calls`, etc.) or nil.

  ## Examples

      {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Hello!")

      reason = ReqLLM.StreamResponse.finish_reason(stream_response)
      #=> :stop

  ## Timeout

  This function will block until metadata collection completes. The timeout is
  determined by the provider's streaming implementation.
  """
  @spec finish_reason(t()) :: atom() | nil
  def finish_reason(%__MODULE__{metadata_handle: handle}) do
    metadata = MetadataHandle.await(handle)

    case metadata do
      %{finish_reason: finish_reason} when is_atom(finish_reason) ->
        normalize_finish_reason(finish_reason)

      %{finish_reason: finish_reason} when is_binary(finish_reason) ->
        normalize_finish_reason(finish_reason)

      _ ->
        nil
    end
  end

  @doc """
  Closes a streaming response and releases its resources.

  This operation cancels any remaining stream work and terminates the metadata
  handle. It is safe to call more than once. After closing, metadata accessors
  such as `usage/1` and `finish_reason/1` are no longer available.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{cancel: cancel, metadata_handle: handle}) do
    cancel.()
  after
    MetadataHandle.stop(handle)
  end

  defp normalize_finish_reason(reason) when is_atom(reason) do
    case reason do
      :tool_use -> :tool_calls
      :completed -> :stop
      :end_turn -> :stop
      :max_tokens -> :length
      :max_output_tokens -> :length
      :stop -> :stop
      :tool_calls -> :tool_calls
      :length -> :length
      :content_filter -> :content_filter
      :error -> :error
      :cancelled -> :cancelled
      :incomplete -> :incomplete
      :unknown -> :unknown
      _ -> :unknown
    end
  end

  defp normalize_finish_reason(reason) when is_binary(reason) do
    case reason do
      "stop" -> :stop
      "completed" -> :stop
      "tool_calls" -> :tool_calls
      "tool_use" -> :tool_calls
      "length" -> :length
      "max_tokens" -> :length
      "max_output_tokens" -> :length
      "content_filter" -> :content_filter
      "end_turn" -> :stop
      "error" -> :error
      "cancelled" -> :cancelled
      "incomplete" -> :incomplete
      "unknown" -> :unknown
      _ -> :unknown
    end
  end

  @doc """
  Convert a StreamResponse to a legacy Response struct for backward compatibility.

  Consumes the entire stream to build a complete Response struct that's compatible
  with existing ReqLLM.Response-based code. This function handles both stream
  consumption and metadata collection concurrently.

  ## Parameters

    * `stream_response` - The StreamResponse struct to convert

  ## Returns

    * `{:ok, response}` - Successfully converted Response struct
    * `{:error, reason}` - Stream consumption or metadata collection failed

  ## Examples

      {:ok, stream_response} = ReqLLM.stream_text("anthropic:claude-3-sonnet", "Hello!")
      {:ok, response} = ReqLLM.StreamResponse.to_response(stream_response)

      # Now compatible with existing Response-based code
      text = ReqLLM.Response.text(response)
      usage = ReqLLM.Response.usage(response)

  ## Implementation Note

  This function materializes the entire stream and awaits metadata collection,
  so it negates the streaming benefits. Use this only when backward compatibility
  is required. The metadata handle is closed before this function returns.
  """
  @spec to_response(t()) :: {:ok, Response.t()} | {:error, term()}
  def to_response(%__MODULE__{} = stream_response) do
    chunks = Enum.to_list(stream_response.stream)

    stream_response
    |> materialize_chunks(chunks)
    |> finish_conversion(stream_response)
  rescue
    error -> finish_conversion({:error, error}, stream_response)
  catch
    :exit, reason ->
      finish_conversion({:error, reason}, stream_response)

    kind, reason ->
      finish_conversion({:error, reason}, stream_response)
      :erlang.raise(kind, reason, __STACKTRACE__)
  after
    MetadataHandle.stop(stream_response.metadata_handle)
  end

  defp finish_conversion({:error, _reason} = result, stream_response) do
    try do
      close(stream_response)
    rescue
      _error -> :ok
    catch
      _kind, _reason -> :ok
    end

    result
  end

  defp finish_conversion(result, _stream_response), do: result

  defp materialize_chunks(stream_response, chunks) do
    metadata = MetadataHandle.await(stream_response.metadata_handle)
    {output_config, metadata} = ReqLLM.Output.Validation.pop_stream_config(metadata)

    case metadata do
      %{error: reason} ->
        {:error, reason}

      _metadata ->
        builder = ResponseBuilder.for_model(stream_response.model)

        result =
          builder.build_response(
            chunks,
            metadata,
            context: stream_response.context,
            model: stream_response.model
          )

        ReqLLM.Output.Validation.finalize_stream_response(result, output_config)
    end
  end
end

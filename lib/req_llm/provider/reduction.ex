defmodule ReqLLM.Provider.Reduction do
  @moduledoc false

  # The one internal value that buffered and streamed generation output reduce
  # into. Roadmap V2-08 defines it; V2-09A to V2-09D move each protocol family's
  # reduction onto it. The streamed path still calls the selected
  # `ReqLLM.Provider.ResponseBuilder` with the chunk list and the stream
  # metadata; a migrated builder wraps them into this value and projects it
  # with `to_response/2`. Migrated (V2-09A to V2-09D), on both paths:
  # `Provider.Defaults.ResponseBuilder` (OpenAI Chat Completions and
  # OpenAI-compatible hosts), `OpenAI.ResponsesAPI.ResponseBuilder`,
  # `Anthropic.ResponseBuilder`, `Google.ResponseBuilder`, the MiniMax,
  # Reflection, and xAI builders, and `AmazonBedrock.Converse.ResponseBuilder`.
  #
  # Shape. The value keeps the ordered `ReqLLM.StreamChunk` list as the
  # lossless record and a `ReqLLM.Provider.ChunkAccumulator` as the running
  # reduction of that list, so the stream side reuses the accumulator that
  # `StreamServer` and `Provider.Defaults.ResponseBuilder` already share
  # instead of adding a parallel one. Everything a family adds on top of the
  # chunks (identity, finish reason forms, usage reports, provider and message
  # metadata, HTTP data, and the terminal state) sits in named fields, and the
  # exact builder metadata map is kept in `metadata` so that a projection can
  # reproduce today's `ReqLLM.Response` without loss.
  #
  # Per-family work is a behaviour with two callbacks, because the existing
  # dispatch point, `ResolvedExecution.response_builder`, already holds one
  # module per request. A V2-09 step makes that module also implement this
  # behaviour; plain function heads would need a second dispatch table.
  #
  #   * `from_buffered/3` builds the value from a decoded buffered body. Today
  #     each family decodes its body into chunks and builder metadata before it
  #     builds a response; this callback stops at the value.
  #   * `to_response/2` projects the value to the `ReqLLM.Response` that the
  #     family returns today for its `source`.
  #
  # The protocol-independent part is implemented here: `new/1`, `push/2`,
  # `reduce/2`, `finish/2`, the readers, and `builder_response/2`, which hands
  # the value to an existing builder exactly as the streamed path does today.

  alias ReqLLM.Context
  alias ReqLLM.Provider.ChunkAccumulator
  alias ReqLLM.Response
  alias ReqLLM.StreamChunk

  @typedoc """
  Where the output came from. The streamed path puts text before thinking in
  arrival order. The buffered path keeps the provider block order, thinking
  first. `source` selects which order a projection keeps.
  """
  @type source :: :stream | :buffered

  @typedoc """
  The terminal state of the output.

    * `:open` - output is still arriving.
    * `:complete` - the provider or the transport ended the output cleanly.
    * `:incomplete` - the output ended without a terminal marker.
    * `:cancelled` - the consumer or the caller cancelled the output.
    * `{:error, reason}` - a provider error event, an HTTP error, or a
      transport error; `reason` is the term the public functions return today.
  """
  @type terminal :: :open | :complete | :incomplete | :cancelled | {:error, term()}

  @typedoc """
  The finish reason in its three forms: `raw` is the provider value (for
  example `"end_turn"`), `carried` is the last value a chunk carries (an atom
  or a string), or the builder metadata value when no chunk carries one, and
  `normalized` is the `ReqLLM.Response` value. The family sets `raw`, because
  only the family decoder sees the provider value. `normalized` stays nil
  until a projection sets it, because the tool-call inference rule differs by
  family and by path.
  """
  @type finish_reason :: %{
          raw: term(),
          carried: atom() | String.t() | nil,
          normalized: atom() | nil
        }

  @typedoc """
  The reduction value.

    * `source` - `:stream` or `:buffered`.
    * `model` - the request model.
    * `context` - the input context that the projection appends to.
    * `chunks` - every output delta in arrival order: text, thinking (with
      signatures and reasoning metadata), tool calls (with ids, names,
      indexes, start markers, and argument fragments), content parts, empty
      text deltas, and `:meta` chunks (usage reports, finish reasons, terminal
      markers, `reasoning_details`, and `anthropic_content_blocks` at their
      positions). Stored newest first while reducing; read with `chunks/1`.
    * `chunk_count` - the number of chunks pushed.
    * `accumulator` - the `ChunkAccumulator` reduction of `chunks`: text and
      thinking buffers, ordered content events, tool calls with joined
      argument fragments, reasoning details, logprobs, and annotations.
    * `terminal_positions` - the zero-based positions of chunks with
      `terminal?: true`. A stream can have none, one, or two. Stored newest
      first while reducing and reversed in `finish/2`; read with
      `terminal_positions/1`.
    * `usage_reports` - each usage map in arrival order, before the merge.
      Stored newest first while reducing and reversed in `finish/2`; read with
      `usage_reports/1`.
    * `usage` - the merged usage map that the response carries, and
      `usage_source` - `:stream`, `:buffered`, or nil when no usage arrived.
    * `response_id`, `response_model` - the provider response identity.
    * `finish_reason` - see `t:finish_reason/0`.
    * `provider_meta` - provider metadata for the response.
    * `message_metadata` - assistant message metadata, such as `response_id`
      and the Anthropic content snapshot.
    * `warnings` - warnings collected during reduction.
    * `http` - `%{status: status, headers: headers}` from the stream metadata.
    * `terminal` - see `t:terminal/0`.
    * `metadata` - the builder metadata map exactly as today's builders
      receive it, so a projection can reproduce today's response.
  """
  @type t :: %__MODULE__{
          source: source(),
          model: LLMDB.Model.t() | nil,
          context: Context.t(),
          chunks: [StreamChunk.t()],
          chunk_count: non_neg_integer(),
          accumulator: ChunkAccumulator.t(),
          terminal_positions: [non_neg_integer()],
          usage_reports: [map()],
          usage: map() | nil,
          usage_source: source() | nil,
          response_id: String.t() | nil,
          response_model: String.t() | nil,
          finish_reason: finish_reason(),
          provider_meta: map(),
          message_metadata: map(),
          warnings: [term()],
          http: %{status: term(), headers: term()} | nil,
          terminal: terminal(),
          metadata: map()
        }

  defstruct source: :stream,
            model: nil,
            context: %Context{messages: []},
            chunks: [],
            chunk_count: 0,
            accumulator: %ChunkAccumulator{},
            terminal_positions: [],
            usage_reports: [],
            usage: nil,
            usage_source: nil,
            response_id: nil,
            response_model: nil,
            finish_reason: %{raw: nil, carried: nil, normalized: nil},
            provider_meta: %{},
            message_metadata: %{},
            warnings: [],
            http: nil,
            terminal: :open,
            metadata: %{}

  @doc """
  Builds the value from a decoded buffered response body for one protocol
  family. Implemented per family by V2-09A to V2-09D.
  """
  @callback from_buffered(body :: map(), model :: LLMDB.Model.t(), opts :: keyword()) ::
              {:ok, t()} | {:error, term()}

  @doc """
  Projects the value to the `ReqLLM.Response` the family returns today for the
  value's `source`. Implemented per family by V2-09A to V2-09D.
  """
  @callback to_response(t(), opts :: keyword()) :: {:ok, Response.t()} | {:error, term()}

  @doc """
  Starts an open value. Options: `:source` (default `:stream`), `:model`, and
  `:context`.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    %__MODULE__{
      source: Keyword.get(opts, :source, :stream),
      model: Keyword.get(opts, :model),
      context: Keyword.get(opts, :context, %Context{messages: []}),
      accumulator: ChunkAccumulator.new()
    }
  end

  @doc """
  Adds one chunk in arrival order. A list item that is not a
  `ReqLLM.StreamChunk` is kept in `chunks` and ignored by the readers, as the
  response builders have always ignored it.
  """
  @spec push(t(), StreamChunk.t() | term()) :: t()
  def push(%__MODULE__{} = reduction, chunk) do
    position = reduction.chunk_count

    %{
      reduction
      | chunks: [chunk | reduction.chunks],
        chunk_count: position + 1,
        accumulator: ChunkAccumulator.push(reduction.accumulator, chunk),
        terminal_positions: terminal_positions(reduction.terminal_positions, chunk, position),
        usage_reports: usage_reports(reduction.usage_reports, chunk),
        finish_reason: carried_finish_reason(reduction.finish_reason, chunk)
    }
  end

  @doc """
  Adds chunks in arrival order.
  """
  @spec reduce(t(), [StreamChunk.t()]) :: t()
  def reduce(%__MODULE__{} = reduction, chunks) when is_list(chunks) do
    Enum.reduce(chunks, reduction, &push(&2, &1))
  end

  @doc """
  Closes the value with the builder metadata map: the stream metadata that
  `StreamResponse.to_response/1` awaits, or the metadata a buffered decoder
  builds. It records identity, usage, provider metadata, HTTP data, and the
  terminal state, and keeps the map unchanged in `metadata`.
  """
  @spec finish(t(), map()) :: t()
  def finish(%__MODULE__{} = reduction, metadata) when is_map(metadata) do
    usage = Map.get(metadata, :usage)

    %{
      reduction
      | metadata: metadata,
        terminal_positions: terminal_positions(reduction),
        usage_reports: usage_reports(reduction),
        usage: usage,
        usage_source: if(is_nil(usage), do: nil, else: reduction.source),
        response_id: Map.get(metadata, :response_id),
        response_model: Map.get(metadata, :response_model),
        finish_reason: %{
          reduction.finish_reason
          | carried: reduction.finish_reason.carried || metadata_finish_reason(metadata)
        },
        provider_meta: Map.get(metadata, :provider_meta) || %{},
        message_metadata: Map.get(metadata, :message_metadata) || %{},
        http: http(metadata),
        terminal: terminal(metadata)
    }
  end

  @doc """
  The chunks in arrival order.
  """
  @spec chunks(t()) :: [StreamChunk.t()]
  def chunks(%__MODULE__{chunks: chunks}), do: Enum.reverse(chunks)

  @doc """
  The terminal chunk positions in arrival order.
  """
  @spec terminal_positions(t()) :: [non_neg_integer()]
  def terminal_positions(%__MODULE__{terminal: :open, terminal_positions: positions}),
    do: Enum.reverse(positions)

  def terminal_positions(%__MODULE__{terminal_positions: positions}), do: positions

  @doc """
  The usage reports in arrival order.
  """
  @spec usage_reports(t()) :: [map()]
  def usage_reports(%__MODULE__{terminal: :open, usage_reports: reports}),
    do: Enum.reverse(reports)

  def usage_reports(%__MODULE__{usage_reports: reports}), do: reports

  @doc """
  Projects the value through an existing `ReqLLM.Provider.ResponseBuilder`,
  with the same chunks, metadata, context, and model that the streamed path
  passes today. A value with an error terminal state returns that error, as
  `StreamResponse.to_response/1` does today.
  """
  @spec builder_response(t(), module()) :: {:ok, Response.t()} | {:error, term()}
  def builder_response(%__MODULE__{terminal: {:error, reason}}, _builder), do: {:error, reason}

  def builder_response(%__MODULE__{} = reduction, builder) when is_atom(builder) do
    builder.build_response(chunks(reduction), reduction.metadata,
      context: reduction.context,
      model: reduction.model
    )
  end

  defp terminal_positions(positions, %StreamChunk{type: :meta, metadata: %{terminal?: true}}, at),
    do: [at | positions]

  defp terminal_positions(positions, _chunk, _at), do: positions

  defp usage_reports(reports, %StreamChunk{type: :meta, metadata: %{usage: usage}})
       when is_map(usage),
       do: [usage | reports]

  defp usage_reports(reports, _chunk), do: reports

  defp carried_finish_reason(
         finish_reason,
         %StreamChunk{type: :meta, metadata: %{finish_reason: reason}}
       )
       when not is_nil(reason),
       do: %{finish_reason | carried: reason}

  defp carried_finish_reason(finish_reason, _chunk), do: finish_reason

  defp metadata_finish_reason(%{finish_reason: reason}) when not is_nil(reason), do: reason
  defp metadata_finish_reason(_metadata), do: nil

  defp http(%{status: status, headers: headers}) when is_integer(status),
    do: %{status: status, headers: headers}

  defp http(_metadata), do: nil

  defp terminal(%{error: reason}), do: {:error, reason}
  defp terminal(%{finish_reason: :cancelled}), do: :cancelled
  defp terminal(%{finish_reason: :incomplete}), do: :incomplete
  defp terminal(_metadata), do: :complete
end

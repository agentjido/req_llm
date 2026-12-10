defmodule ReqLLM.Provider.FinishReason do
  @moduledoc false

  @type vocabulary ::
          :openai_chat
          | :openai_chat_stop_default
          | :openai_responses
          | :openai_responses_background
          | :openai_realtime_incomplete
          | :anthropic_messages
          | :bedrock_converse
          | :gemini
          | :google_interactions_status
          | :llama
          | :chunk_metadata
          | :canonical
          | :public_stream
          | :telemetry_stream
          | :telemetry_summary

  @canonical_strings %{
    "stop" => :stop,
    "completed" => :stop,
    "end_turn" => :stop,
    "tool_calls" => :tool_calls,
    "tool_use" => :tool_calls,
    "length" => :length,
    "max_tokens" => :length,
    "max_output_tokens" => :length,
    "content_filter" => :content_filter,
    "error" => :error,
    "cancelled" => :cancelled,
    "incomplete" => :incomplete
  }

  @canonical_atoms %{
    tool_use: :tool_calls,
    completed: :stop,
    end_turn: :stop,
    max_tokens: :length,
    max_output_tokens: :length,
    stop: :stop,
    tool_calls: :tool_calls,
    length: :length,
    content_filter: :content_filter,
    error: :error,
    cancelled: :cancelled,
    incomplete: :incomplete,
    unknown: :unknown
  }

  @openai_strings %{
    "stop" => :stop,
    "length" => :length,
    "tool_calls" => :tool_calls,
    "content_filter" => :content_filter,
    "max_tokens" => :length,
    "max_output_tokens" => :length
  }

  @openai_chat_stop_default_strings %{
    "stop" => :stop,
    "length" => :length,
    "tool_calls" => :tool_calls
  }

  @anthropic_strings %{
    "stop" => :stop,
    "end_turn" => :stop,
    "stop_sequence" => :stop,
    "max_tokens" => :length,
    "model_context_window_exceeded" => :length,
    "tool_use" => :tool_calls,
    "pause_turn" => :incomplete,
    "refusal" => :content_filter,
    "content_filter" => :content_filter
  }

  @bedrock_converse_strings %{
    "end_turn" => :stop,
    "tool_use" => :tool_calls,
    "max_tokens" => :length,
    "model_context_window_exceeded" => :length,
    "stop_sequence" => :stop,
    "content_filtered" => :content_filter,
    "guardrail_intervened" => :content_filter,
    "malformed_model_output" => :error,
    "malformed_tool_use" => :error
  }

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
  @gemini_strings %{
    "STOP" => "stop",
    "MAX_TOKENS" => "length",
    "SAFETY" => "content_filter",
    "RECITATION" => "content_filter",
    "BLOCKLIST" => "content_filter",
    "PROHIBITED_CONTENT" => "content_filter",
    "SPII" => "content_filter",
    "LANGUAGE" => "content_filter",
    "IMAGE_SAFETY" => "content_filter",
    "IMAGE_PROHIBITED_CONTENT" => "content_filter",
    "IMAGE_RECITATION" => "content_filter",
    "OTHER" => "error"
  }

  @public_stream_strings %{
    "stop" => :stop,
    "length" => :length,
    "cancelled" => :cancelled,
    "incomplete" => :incomplete
  }

  @telemetry_stream_strings %{
    "stop" => :stop,
    "length" => :length,
    "tool_use" => :tool_calls,
    "tool_calls" => :tool_calls,
    "cancelled" => :cancelled,
    "incomplete" => :incomplete
  }

  @telemetry_summary_reasons %{
    :stop => :stop,
    :length => :length,
    :tool_calls => :tool_calls,
    :content_filter => :content_filter,
    :error => :error,
    :cancelled => :cancelled,
    :incomplete => :incomplete,
    :unknown => :unknown,
    "stop" => :stop,
    "length" => :length,
    "tool_calls" => :tool_calls,
    "tool_use" => :tool_calls,
    "content_filter" => :content_filter,
    "cancelled" => :cancelled,
    "incomplete" => :incomplete,
    "error" => :error
  }

  @llama_strings %{
    "stop" => :stop,
    "length" => :length
  }

  @google_interactions_status_strings %{
    "completed" => :stop,
    "requires_action" => :tool_calls,
    "incomplete" => :incomplete,
    "requires_continuation" => :incomplete,
    "budget_exceeded" => :length,
    "cancelled" => :cancelled,
    "failed" => :error,
    "in_progress" => nil,
    "queued" => nil
  }

  @openai_realtime_incomplete_strings %{
    "max_output_tokens" => :length,
    "content_filter" => :content_filter
  }

  @doc """
  Maps a finish or stop reason in the given vocabulary to ReqLLM's value.

  Vocabularies:

    * `:openai_chat` - OpenAI Chat Completions; an unknown string gives
      `:error`, any other value gives `nil`
    * `:openai_chat_stop_default` - OpenAI Chat Completions read with `:stop`
      for every value outside `stop`, `length`, and `tool_calls`
    * `:openai_responses` - OpenAI Responses `incomplete_details.reason`; any
      other value gives `:error`
    * `:openai_responses_background` - OpenAI Background Responses `{status,
      reason}` (or `status`); `"queued"` and `"in_progress"` give `nil`,
      `"failed"` gives `:error`, `"cancelled"` gives `:cancelled`, `"completed"`
      and `"incomplete"` pass through `reason`, and any other status gives
      `:unknown`
    * `:openai_realtime_incomplete` - OpenAI Realtime `status_details.reason`
      for an incomplete response; `"max_output_tokens"` gives `:length`,
      `"content_filter"` gives `:content_filter`, any other value gives
      `:incomplete`
    * `:anthropic_messages` - Anthropic Messages `stop_reason`; an unknown
      string gives `:unknown`, any other value gives `nil`
    * `:bedrock_converse` - Converse `stopReason`; any other value gives
      `:unknown`
    * `:gemini` - Gemini `finishReason`; gives a string, `"error"` for any
      other value
    * `:google_interactions_status` - Google Interactions `status`; `nil`,
      `"in_progress"`, and `"queued"` give `nil`, known terminal statuses map to
      atoms, and any other value gives `:unknown`
    * `:llama` - Llama `stop_reason`; any other value gives `:stop`
    * `:chunk_metadata` - the value a stream chunk carries; `nil` and atoms
      pass through, an unknown string or other value gives `:unknown`
    * `:canonical` - the public value; always one of ReqLLM's atoms, with
      `:unknown` for any unknown input
    * `:public_stream` - the `:finish_reason` in final stream metadata; four
      strings become atoms, any other value passes through
    * `:telemetry_stream` - the stream finish reason on request stop
      telemetry; six strings become atoms, any other value passes through
    * `:telemetry_summary` - the finish reason telemetry reads from a response
      or a stream meta chunk; eight atoms pass, eight strings become atoms, any
      other value gives `nil`
  """
  @spec normalize(vocabulary(), term()) :: atom() | String.t() | nil
  def normalize(:openai_chat, reason) when is_binary(reason),
    do: Map.get(@openai_strings, reason, :error)

  def normalize(:openai_chat, _reason), do: nil

  def normalize(:openai_chat_stop_default, reason),
    do: Map.get(@openai_chat_stop_default_strings, reason, :stop)

  def normalize(:openai_responses, reason), do: Map.get(@openai_strings, reason, :error)

  def normalize(:openai_responses_background, {status, reason})
      when status in ["completed", "incomplete"],
      do: reason

  def normalize(:openai_responses_background, {status, _reason}),
    do: normalize(:openai_responses_background, status)

  def normalize(:openai_responses_background, status)
      when status in ["queued", "in_progress"],
      do: nil

  def normalize(:openai_responses_background, "failed"), do: :error
  def normalize(:openai_responses_background, "cancelled"), do: :cancelled
  def normalize(:openai_responses_background, _status), do: :unknown

  def normalize(:openai_realtime_incomplete, reason),
    do: Map.get(@openai_realtime_incomplete_strings, reason, :incomplete)

  def normalize(:anthropic_messages, reason) when is_binary(reason),
    do: Map.get(@anthropic_strings, reason, :unknown)

  def normalize(:anthropic_messages, _reason), do: nil

  def normalize(:bedrock_converse, reason),
    do: Map.get(@bedrock_converse_strings, reason, :unknown)

  def normalize(:gemini, reason), do: Map.get(@gemini_strings, reason, "error")

  def normalize(:google_interactions_status, nil), do: nil

  def normalize(:google_interactions_status, status),
    do: Map.get(@google_interactions_status_strings, status, :unknown)

  def normalize(:llama, reason), do: Map.get(@llama_strings, reason, :stop)

  def normalize(:chunk_metadata, reason) when is_atom(reason), do: reason

  def normalize(:chunk_metadata, reason) when is_binary(reason),
    do: Map.get(@canonical_strings, reason, :unknown)

  def normalize(:chunk_metadata, _reason), do: :unknown

  def normalize(:canonical, reason) when is_atom(reason),
    do: Map.get(@canonical_atoms, reason, :unknown)

  def normalize(:canonical, reason) when is_binary(reason),
    do: Map.get(@canonical_strings, reason, :unknown)

  def normalize(:canonical, _reason), do: :unknown

  def normalize(:public_stream, reason), do: Map.get(@public_stream_strings, reason, reason)

  def normalize(:telemetry_stream, reason),
    do: Map.get(@telemetry_stream_strings, reason, reason)

  def normalize(:telemetry_summary, reason), do: Map.get(@telemetry_summary_reasons, reason)
end

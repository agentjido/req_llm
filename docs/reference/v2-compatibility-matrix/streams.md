---
title: V2 compatibility matrix for streams and buffered parity
status: current
last-reviewed: 2026-12-10
---

# V2 compatibility matrix for streams and buffered parity

## Purpose

This page lists the stream facts that the V2 reduction work must keep. It
names the test that protects each fact. Use it before and after each
migration unit in roadmap rows V2-08 and V2-09A to V2-09D.

## How the new tests work

The new tests are in `test/contracts/stream_contract_test.exs`. The fixed wire
data is in `test/support/stream_contract_fixtures.ex`.

- A loopback peer on `127.0.0.1` sends fixed provider events or one fixed
  buffered body. No test uses a live provider.
- Each request goes through the real public function, the real provider
  module, Finch, `ReqLLM.StreamServer`, and the real response builder.
- The peer sends one stream body in one transport write. One test controls a
  second write on purpose.
- Each family has one `describe` block per fact group. One migration unit
  maps to one family block.
- Run the tests with `mix test test/contracts/stream_contract_test.exs`.
  The module has the tag `contract: :public_api`.

Test names in the table use the form `describe block / test name`. The
scenarios are text, reasoning, tool call with streamed arguments, and usage
with cache and reasoning token details.

## Matrix

| Protocol family | Scenario | Facts pinned | Protecting test | Status |
| --- | --- | --- | --- | --- |
| OpenAI Chat | text, reasoning, tool call, usage | Exact chunk order. Chunk type, text, tool name and arguments, metadata keys, `finish_reason`, and `terminal?` values. A `finish_reason` chunk, then a usage chunk with `terminal?`, then the `[DONE]` chunk. | `openai_chat chunk sequence / <scenario> emits the pinned StreamChunk sequence` | New |
| OpenAI Chat | text, reasoning, tool call, usage | `tokens/1`, `text/1`, `tool_calls/1`, `extract_tool_calls/1`, `classify/1`, `finish_reason/1`, `usage/1`, `events/1`, `to_response/1`, and `process_stream/2` agree with the chunks. Exact `StreamEvent` type order. | `openai_chat projections / <scenario> projections agree with the chunk sequence` | New |
| OpenAI Chat | text, reasoning, tool call, usage | Streamed and buffered `Response` values are equal except the differences below. Usage key sets are exact. | `openai_chat buffered and streamed parity / <scenario> materialized stream equals the buffered response except pinned differences` | New |
| OpenAI Responses | text, reasoning, tool call, usage | Same fact groups as OpenAI Chat. One terminal chunk from `response.completed`. Its `finish_reason` is `:stop` also for a tool call. | `openai_responses chunk sequence`, `openai_responses projections`, `openai_responses buffered and streamed parity` | New |
| Anthropic Messages | text, reasoning, tool call, usage | Same fact groups. A start metadata chunk comes first. An empty text chunk comes from each text block start. Two usage reports merge. `message_delta` and `message_stop` each give a terminal chunk. | `anthropic chunk sequence`, `anthropic projections`, `anthropic buffered and streamed parity` | New |
| Google Gemini | text, reasoning, tool call, usage | Same fact groups. The terminal chunk has a string `finish_reason` `"stop"`. Tool arguments arrive complete in one chunk. | `google chunk sequence`, `google projections`, `google buffered and streamed parity` | New |
| Bedrock Converse | text, reasoning, tool call, usage | Same fact groups. Binary event-stream frames. The stream has no `terminal?` chunk. The usage chunk comes after the `finish_reason` chunk. | `bedrock_converse chunk sequence`, `bedrock_converse projections`, `bedrock_converse buffered and streamed parity` | New |
| Each family above | text | `finish_reason/1` and `usage/1` are available before the consumer reads the stream. The chunks still arrive after that. | `<family> terminal behavior / metadata is available before consumption and the chunks still arrive afterward` | New |
| Each family above | provider error after partial text | Exact chunks before and at the error. Metadata `finish_reason` and error term. Last `StreamEvent`. The `to_response/1` result. | `<family> terminal behavior / a provider error event surfaces as pinned` | New |
| Each family above | transport closes after partial text | The raw stream raises `ReqLLM.Error.API.Stream` after the partial chunks. The cause is `Finch.TransportError` `:closed`. `to_response/1` returns the error. `events/1` ends with one `:error` event. | `<family> terminal behavior / a transport failure after partial output raises from the raw stream and errors elsewhere` | New |
| Each family above | text | The second read of `stream` exits with `:noproc` after the server stops. Metadata stays available until `close/1`. | `<family> single consumer, cancellation, and cleanup / a second enumeration exits after the completed server stops` | New |
| Each family above | partial stream | Halting enumeration stops the server and the metadata handle. The peer sees the connection close. `usage/1` then exits. | `<family> single consumer, cancellation, and cleanup / halting enumeration cancels the server, metadata handle, and transport` | New |
| Each family above | partial stream | `close/1` before any read releases the server, the metadata handle, and the connection. A second `close/1` returns `:ok`. | `<family> single consumer, cancellation, and cleanup / close/1 before consumption releases the server, metadata handle, and transport` | New |
| OpenAI Chat, Anthropic Messages | text | When a terminal event arrives in a later transport read, the stream drops it. | `terminal events in a later transport read / <family> drops provider events read after the first terminal chunk` | New |
| OpenAI Chat, Anthropic Messages | text, reasoning, tool call | Host projection is equal across buffered, materialized, and event paths. | `test/contracts/host_integration_contract_test.exs` | Pre-existing |
| Generic chunks | all | Event order, terminal event, early halt, single pull per chunk, cancellation event, and error event. | `test/req_llm/stream_event_projection_test.exs` | Pre-existing |
| Generic chunks | all | Token laziness, single consumption in `process_stream/2`, metadata errors, idempotent `close/1`, and finish reason normalization. | `test/req_llm/stream_response_test.exs` | Pre-existing |
| Generic chunks | all | Builder accumulation, usage merge, and tool argument fragments. | `test/req_llm/response/stream_test.exs` | Pre-existing |
| Transport and server | all | Conversion cleanup, callback failure cleanup, and HTTP timeout cleanup. | `test/req_llm/streaming_cleanup_test.exs` | Pre-existing |
| Transport and server | all | Consumer exit cancels, missing terminal gives `:incomplete`, and timeouts, backpressure, and HTTP error status. | `test/req_llm/stream_server/` | Pre-existing |
| OpenAI Chat, Bedrock | text | Content order across byte boundaries and partial binary frames. | `test/req_llm/stream_server/decoding_parity_test.exs` | Pre-existing |

## Known differences between buffered and streamed results

The parity test for each family and scenario asserts each difference
exactly. Other compared fields are equal. The compared fields are id shape,
model, object, error, `stream?`, finish reason, provider metadata, role,
content parts, tool calls, reasoning details, message metadata, canonical
usage, context roles, and the last context message.

1. All families: the streamed usage map has 22 keys. The buffered usage map
   has 10 to 13 keys. The key set is different for each family. Canonical
   token counts are equal, except in item 3. Test: `usage_keys` assertions
   in each parity test.
2. OpenAI Chat: streamed `provider_meta` is empty. Buffered `provider_meta`
   has `"api_type"` and `"object"`. Streamed message metadata has
   `response_id`. Buffered message metadata is empty.
3. OpenAI Chat reasoning: buffered usage has `reasoning_tokens: 2`. Streamed
   usage has `reasoning_tokens: 0`. Streamed `reasoning_details` has one
   entry for each reasoning delta. Buffered `reasoning_details` is `nil`.
4. OpenAI Responses: streamed `provider_meta` has no `"api_type"`.
5. Anthropic Messages: streamed `provider_meta` has only `"stop_reason"`.
   Buffered `provider_meta` also has `"role"`, `"type"`, and
   `"stop_sequence"`. Only streamed message metadata has `response_id`.
6. Anthropic Messages tool call: the streamed message has one empty text
   part. The buffered message has no content part. The context message has
   no content part in both paths.
7. OpenAI Responses, Anthropic Messages, Google Gemini, and Bedrock Converse
   reasoning: streamed content order is text, then thinking. Buffered
   content order is thinking, then text. The Anthropic content snapshot in
   message metadata has the same reversal. OpenAI Chat uses text, then
   thinking in both paths.
8. Google Gemini: the streamed id has the form `resp_` and 16 hex digits.
   The buffered id has the form `google-` and an integer. Both paths ignore
   the provider `responseId`. Generated tool call ids have the form `call_N`
   in the stream and `tool_call_N` in the buffered path.
9. Bedrock Converse: the streamed id has the form `resp_` and 16 hex digits.
   The buffered id is `"unknown"`.

The tests also pin these projection differences in one path:

- OpenAI Responses and Google Gemini tool call: `finish_reason/1`,
  `classify/1`, and the `:finish` event give `:stop`. `to_response/1` and
  the buffered response give `:tool_calls`.
- Provider error terms are different for each family. OpenAI Chat and
  OpenAI Responses give the string message. Anthropic Messages and Bedrock
  Converse give `ReqLLM.Error.API.Request` with `provider_code`. Google
  Gemini ignores the error event. Its stream ends with `:incomplete`, and
  `to_response/1` returns `{:ok, response}`.

## Information the internal reduction contract must carry

One internal reduction value must hold all of these items. Then it can
project without loss to `Response`, `StreamResponse`, `StreamChunk`, and
`StreamEvent`. This list defined the requirements for
`ReqLLM.Provider.Reduction` in the [V2 plan](../../plans/v2-plan.md).

- The arrival order of every output delta across text, thinking, tool
  calls, and metadata.
- The provider block order. The buffered path keeps thinking before text.
  The streamed path puts text first. Both orders must be derivable.
- Each delta boundary. `tokens/1`, `StreamEvent` deltas, and the OpenAI Chat
  streamed `reasoning_details` expose one item for each delta.
- Empty text deltas. Anthropic emits an empty text chunk at each text block
  start. The `events/1` view emits it as a `:text_delta`.
- For each tool call: the provider id or generated id, the name, the type,
  the index, the start marker, each argument fragment in order, the final
  parsed arguments, and the raw and invalid argument flags.
- For each reasoning delta: format, provider, signature, encryption flag,
  provider data, and the Responses item id, output index, and summary index.
  A signature can arrive in a separate delta.
- The position of aggregate metadata chunks: `reasoning_details` and
  `anthropic_content_blocks`.
- The raw ordered provider content blocks for Anthropic replay.
- Response identity: provider response id, response model, and request
  model. Also the rule for a generated id when the provider gives no id.
- Finish reason in three forms: the raw provider value, the value as the
  chunk carries it (an atom or a string), and the normalized value. Also the
  rule that infers `:tool_calls` in `to_response/1` while the metadata keeps
  `:stop`.
- Each terminal marker and its position. Some streams have two terminal
  chunks. Some streams have none. Events in a later transport read after the
  first terminal chunk are dropped.
- Each usage report in order, and the merge rule. Anthropic sends input
  tokens at the start and output tokens at the end.
- Usage details: cached tokens, cache creation tokens, reasoning tokens,
  `usage_reported` flags, and the streamed and buffered usage key sets.
- Provider metadata for each path: stop reason, status, object, API type,
  and raw finish reason.
- Message metadata: `response_id` and the Anthropic content snapshot.
- Errors: the provider error term, the error code, the position after
  partial output, partial usage before the error, transport errors with
  their cause, and the `:error` and `:incomplete` finish reasons.
- Lifecycle state: start data with model id and provider, consumption
  state, cancellation state, and metadata that is available before and
  after consumption.
- HTTP status and response headers in the stream metadata.
- The input context and the appended assistant message.

## Gaps not covered

- Media and content part chunks, citations, sources, and annotations are not
  in these scenarios. `test/req_llm/stream_event_projection_test.exs` covers
  them with hand-built chunks only.
- Parallel tool calls and interleaved argument fragments are not covered per
  family.
- Google Gemini does not stream tool arguments. The protocol sends complete
  arguments. So no Google case has streamed argument fragments.
- Other OpenAI-compatible providers, Google Vertex, Azure, Bedrock Invoke
  families, Bedrock Mantle, WebSocket transports, and in-process transports
  are not covered here.
- `stream_object/4`, structured output validation, warnings, and telemetry
  are not covered here.
- The tests use hand-built provider events, not recorded fixtures. Recorded
  coverage stays in `test/coverage/`.
- Transport read boundaries are fixed: one write for the body. Real networks
  can split the body. Only one test controls a second read.
- Timeout and retry behavior stays in `test/req_llm/stream_server/` and
  `test/req_llm/streaming/`.

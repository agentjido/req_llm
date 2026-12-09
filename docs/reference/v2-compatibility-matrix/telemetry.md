---
title: V2 compatibility matrix - telemetry
status: current
last-reviewed: 2026-12-09
---

# Telemetry

V2 will merge the buffered and the streamed telemetry paths (step V2-13C). V2
will also move the reasoning rules out of `lib/req_llm/telemetry.ex` (step
V2-14A). A telemetry consumer must see no change. This page lists which facts
are pinned by a test.

New tests are in `test/contracts/telemetry_contract_test.exs`. They carry the
tag `contract: :public_api`. Run them with:

```sh
mix test test/contracts/telemetry_contract_test.exs
```

The tests run offline. Buffered requests use a `Req.Test`-style plug function
through `req_http_options`. Streamed requests use a Bandit server on
`127.0.0.1`. The tests attach real `:telemetry` handlers. They select events by
the request id of the request under test. They never assert on durations, ids,
timestamps, or pids. One test compares a pid with `self()` to show which
process emits an event.

"Types" means the type of each value: `:atom`, `:integer`, `:binary`,
`:boolean`, `:map`, `nil`, or a struct module. "New" means the new contract
file. "Pre-existing" means an older test that already pins the fact.

The lifecycle tests use an inline OpenRouter model without pricing. This keeps
cost values out of the tests. The model comes from `ReqLLM.model!/1`.

## Event inventory

| Fact | Protecting test | Origin |
| --- | --- | --- |
| `events/0`, `stable_events/0`, `experimental_events/0` as literal lists (9 events, 4 stable, 5 experimental) | Contract file, group "event inventory" | New |
| Same three lists | `test/req_llm/telemetry/contract_test.exs`, "publishes the complete and stable V1 event inventories" | Pre-existing |
| Every inventory event accepts a real handler | Contract file, group "event inventory" | New |

## Event matrix

Request events carry these base metadata keys: `finish_reason`, `http_status`,
`mode`, `model`, `operation`, `provider`, `reasoning`, `request_id`,
`request_options`, `request_started_system_time`, `request_summary`,
`response_summary`, `server`, `transport`, `usage`. The tables below call them
"base".

| Event | Metadata keys | Measurement keys | Protecting test | Origin |
| --- | --- | --- | --- | --- |
| `[:req_llm, :request, :start]`, buffered | base | `system_time` | Contract file, "buffered lifecycle" | New |
| `[:req_llm, :request, :start]`, streamed | base, `streaming` | `system_time` | Contract file, "streamed lifecycle" | New |
| `[:req_llm, :request, :stop]`, buffered | base | `duration`, `system_time` | Contract file, "buffered lifecycle" | New |
| `[:req_llm, :request, :stop]`, streamed | base, `streaming` | `duration`, `system_time` | Contract file, "streamed lifecycle" | New |
| `[:req_llm, :request, :exception]`, buffered | base, `error` | `duration`, `system_time` | Contract file, "buffered lifecycle" | New |
| `[:req_llm, :request, :exception]`, streamed | base, `error`, `streaming` | `duration`, `system_time` | Contract file, "streamed lifecycle" | New |
| `[:req_llm, :token_usage]`, buffered | `mode`, `model`, `operation`, `provider`, `request_id`, `transport` | `cost`, `pricing`, `tokens` | Contract file, "buffered lifecycle", "token usage event" | New |
| `[:req_llm, :token_usage]`, streamed | same six keys | `cost`, `tokens` | Contract file, "streamed lifecycle" | New |
| `[:req_llm, :token_usage]`, direct `emit_token_usage/3` | `model`, `provider`, plus the given correlation keys; nothing for `nil` usage | the nested usage map, or `tokens` and cost keys for a flat map | Contract file, "token usage event" | New |
| `[:req_llm, :token_usage]`, manual stream context | `mode`, `model`, `operation`, `provider`, `request_id`, `transport` | `tokens`, `cost` | `test/req_llm/telemetry/contract_test.exs` | Pre-existing |
| `[:req_llm, :reasoning, :start]` | `milestone`, `mode`, `model`, `operation`, `provider`, `reasoning`, `request_id`, `transport` | `system_time` | Contract file, both lifecycle groups (reasoning tests) | New |
| `[:req_llm, :reasoning, :update]` | same eight keys | `system_time` | Contract file, both lifecycle groups (reasoning tests) | New |
| `[:req_llm, :reasoning, :stop]` | same eight keys | `duration`, `system_time` | Contract file, both lifecycle groups (reasoning tests) | New |
| Reasoning events, key sets and no raw text | same eight keys | as above | `test/req_llm/telemetry/contract_test.exs`, "reasoning detail events remain metadata-only" | Pre-existing |
| `[:req_llm, :request, :retry]` | base, `retry` | `duration`, `system_time` | `test/req_llm/telemetry/contract_test.exs`, `test/req_llm/stream_server/telemetry_test.exs`, `test/req_llm/telemetry/core_test.exs` | Pre-existing |
| `[:req_llm, :tool_call_args_lost]` | `reason`, `tool_call_id`, `tool_name` | `count` | `test/req_llm/telemetry/contract_test.exs` | Pre-existing |

The contract file checks the types of every metadata and measurement value in
the first eight rows. It also pins literals for `mode`, `transport`,
`operation`, `provider`, `finish_reason`, `http_status`, `request_summary`,
`response_summary`, `request_options`, and `server`.

### Lifecycle order

| Path and outcome | Event order | Protecting test |
| --- | --- | --- |
| Buffered, success | start, token_usage, stop | Contract file, "buffered lifecycle" |
| Buffered, failure | start, exception | Contract file, "buffered lifecycle" |
| Buffered, success with reasoning | start, reasoning start, token_usage, reasoning update, stop, reasoning stop | Contract file, "buffered lifecycle" |
| Streamed, success | start, stop, token_usage | Contract file, "streamed lifecycle" |
| Streamed, failure | start, exception | Contract file, "streamed lifecycle" |
| Streamed, success with reasoning | start, reasoning start, reasoning update, stop, reasoning stop, token_usage | Contract file, "streamed lifecycle" |
| Stream cancel, timeout, builtin tool timing, tool arguments, first-chunk timing | not reordered | `test/req_llm/stream_server/telemetry_test.exs`, `test/req_llm/telemetry/core_test.exs` |

### Usage shape

| Path | `usage` on stop | Token usage `tokens` | Protecting test |
| --- | --- | --- | --- |
| Buffered | map with `cost`, `pricing`, `tokens`; the 21 token keys are inside `tokens` | the 21 token keys, no `pricing` | Contract file, "the successful usage shape nests normalized tokens beside pricing" |
| Streamed | flat map with the 21 token keys and `pricing` | the same flat map, with `pricing` | Contract file, "the successful usage shape is flat and carries pricing inside the token map" |

The 21 token keys are: `add_reasoning_to_cost`, `billing_usage_complete`,
`cache_creation`, `cache_creation_tokens`, `cache_read_tokens`,
`cache_write_tokens`, `cache_write_tokens_by_ttl`, `cached_input`,
`cached_tokens`, `image_usage`, `input`, `input_includes_cached`,
`input_tokens`, `output`, `output_tokens`, `reasoning`, `reasoning_tokens`,
`tool_usage`, `tool_use_input_tokens`, `total_tokens`, `usage_reported`.

## Redaction and payload capture

| Fact | Protecting test | Origin |
| --- | --- | --- |
| Default capture, buffered with reasoning: no `request_payload` or `response_payload` key on any event. The API key, prompt, response text, and reasoning text are not in any event. | Contract file, "redaction and payload capture" | New |
| Same facts for a streamed request | Contract file, "redaction and payload capture" | New |
| `telemetry: [payloads: :raw]`, buffered: start and stop gain `request_payload` and `response_payload`. `response_payload` is `nil` on start. The prompt is in the request payload. The response text is in the response payload. Reasoning text is replaced by a redaction marker. The API key is absent. | Contract file, "redaction and payload capture" | New |
| Same facts for a streamed request | Contract file, "redaction and payload capture" | New |
| Raw capture on a failure, buffered and streamed: exception gains both payload keys. `response_payload` is `nil`. The API key is absent. | Contract file, "redaction and payload capture" | New |
| Buffered failure: the `error` term keeps the encoded request body, which contains the prompt | Contract file, "redaction and payload capture" | New |
| Streamed failure: the prompt is not in any event | Contract file, "redaction and payload capture" | New |
| The global `:telemetry` application setting switches raw capture on and off | Contract file, "redaction and payload capture" | New |
| Global raw capture fallback, per-request raw capture, and sync request summaries | `test/req_llm/telemetry/core_test.exs` | Pre-existing |
| Redaction of thinking blocks, reasoning summaries, data URLs, raw maps | `test/req_llm/telemetry/redaction_test.exs` | Pre-existing |
| Sanitized tools, binary parts, vectors, opaque payloads | `test/req_llm/telemetry/core_test.exs` | Pre-existing |
| Tool argument fragments are never emitted | `test/req_llm/telemetry/contract_test.exs`, `test/req_llm/stream_server/telemetry_test.exs` | Pre-existing |

## Reasoning metadata per provider family

Each row has two checks. The first prepares a real provider request. It runs the
real telemetry step. It reads the `reasoning` map from the emitted start event.
The second builds a telemetry context from the model, the reasoning options, and
a hand-made request body. It reads the same map. Both checks use a full literal
map with 13 keys. A run without a reasoning option must give the disabled map
below.

Disabled map: `supported?: true`, `requested?: false`, `effective?: false`,
`requested_mode: :disabled`, `effective_mode: :disabled`, `channel: :none`,
`reasoning_tokens: 0`, `content_bytes: 0`, `returned_content?: false`, and
`nil` for the effort and budget keys.

For every enabled row below, `requested?` and `effective?` are `true` and both
modes are `:enabled`. The table lists the other keys that differ.

| Provider family | Reasoning option used | Other pinned keys (enabled) | Protecting test |
| --- | --- | --- | --- |
| OpenAI (`openai:gpt-5`) | `reasoning_effort: :high` | `requested_effort: :high`, `effective_effort: :high` | Contract file, "reasoning metadata per provider family" |
| Anthropic (`claude-sonnet-4-5`) | `reasoning_effort: :high` | `requested_effort: :high`, `effective_budget_tokens: 4096` | same |
| Google (`gemini-2.5-pro`) | `reasoning_effort: :medium` | `requested_effort: :medium`, `effective_budget_tokens: 8192` | same |
| Alibaba (`qwen3-max`) | `enable_thinking: true`, `thinking_budget: 4096` | `requested_budget_tokens: 4096`, `effective_budget_tokens: 4096` | same |
| Zenmux (`gpt-5`) | `provider_options: [reasoning: %{enable: true}]` | no other key | same |
| Thinking toggle (`zai:glm-4.6`) | `provider_options: [thinking: %{type: "enabled"}]` | no other key | same |
| Anthropic on Azure | `reasoning_effort: :high` | `requested_effort: :high`, `effective_budget_tokens: 4096` | same |
| OpenAI on Azure (`o1`) | `reasoning_effort: :high` | `requested_effort: :high`, `effective_effort: :high` | same |
| Anthropic on Google Vertex | `reasoning_effort: :medium` | `requested_effort: :medium`, `effective_budget_tokens: 2048` | same |
| Gemini on Google Vertex | `reasoning_effort: :high` | `requested_effort: :high`, `effective_budget_tokens: 16384` | same |
| Anthropic on Amazon Bedrock | `reasoning_effort: :high` | `requested_effort: :high`, `effective_budget_tokens: 4096` | same |
| Model without reasoning capability (OpenAI `gpt-4o`) | `reasoning_effort: :high` plus a reasoning body | `supported?: false`, `effective?: false`, `requested_mode: :enabled` | same |
| Subsets of the same families through prepared requests | as above | Selected keys only | `test/req_llm/telemetry/provider_test.exs` (also xAI, Groq, OpenRouter, Z.AI Coder, Azure DeepSeek, Vertex family metadata) |
| OpenAI, Anthropic, Google by manual context; adaptive thinking; `max` effort; disable signals; Google thinking levels | various | Selected keys only | `test/req_llm/telemetry/core_test.exs` |

## Differences between buffered and streamed telemetry

Each row is pinned as a literal in the contract file, group "differences between
buffered and streamed telemetry". Each row also shows the test that pins it.

| Fact | Buffered | Streamed |
| --- | --- | --- |
| Success event order | start, token_usage, stop | start, stop, token_usage |
| Failure event order | start, exception | start, exception (the same) |
| Emitting process | all events in the calling process | start in the calling process; later events in the stream server process |
| `mode` and `transport` | `:sync`, `:req` | `:stream`, `:finch` |
| `request_options.stream?` | `false` | `true` |
| `streaming` metadata key | absent | present on start, stop, and exception |
| Start `streaming` value | not applicable | `first_chunk_at` and `time_to_first_chunk` are `nil` |
| Stop `response_summary` | no `finish_reason` key | has an extra `finish_reason` key |
| Stop `usage` shape | `%{cost, pricing, tokens}` with nested token map | flat map; no `tokens`, `cost`, or `total_cost` keys; `pricing` inside |
| Token usage measurement keys | `cost`, `pricing`, `tokens` | `cost`, `tokens` |
| Token usage `tokens` map | 21 keys, no `pricing` | 22 keys, with `pricing` |
| `request_options.max_tokens` for a model with an output limit | filled from the limit | absent |
| Exception `error.response_body` | the full decoded error body | the inner error object only |
| Exception `error.cause` | an `API.Response` struct | `nil` |
| Exception `error.request_body` | encoded request body (iodata) | `nil` |
| Exception `error.headers` | a map | a list of tuples |
| Exception `error.retryable` | `nil` | `true` |
| Reasoning event order | token_usage is third | token_usage is last |

These facts are the same for both paths: the event names, the base metadata
keys, the start and stop measurement keys, `request_summary`, `finish_reason`,
`http_status`, the reasoning metadata map, the `request_id` correlation, and
the reasoning milestones (`request_started`, `content_started`, `stop`).

## OpenTelemetry bridge (out of scope)

The bridge is not changed by this task. These existing tests cover it:

- `test/req_llm/telemetry/open_telemetry_test.exs`
- `test/req_llm/open_telemetry/attributes_test.exs`
- `test/req_llm/open_telemetry/content_test.exs`
- `test/req_llm/open_telemetry/core_test.exs`
- `test/req_llm/open_telemetry/metrics_test.exs`
- `test/req_llm/open_telemetry/sem_conv_test.exs`
- `test/req_llm/open_telemetry/storage_test.exs`
- `test/req_llm/open_telemetry/translator_test.exs`

## Other existing telemetry tests

- `test/req_llm/telemetry/core_test.exs`: reasoning normalization, sync
  lifecycle, retries as one lifecycle, `extra_metadata`, `service_tier`,
  first-chunk timing, image response summary.
- `test/req_llm/telemetry/request_options_test.exs`: option extraction.
- `test/req_llm/telemetry/request_source_test.exs`: server extraction.
- `test/req_llm/telemetry/workflow_test.exs`: workflow operations.
- `test/req_llm/stream_server/telemetry_test.exs`: stream server telemetry
  with a fake provider.
- `test/req_llm/step/usage_test.exs`: usage step and token usage emission.

## Gaps not covered

- Cost values. The lifecycle tests use an unpriced model. The pricing keys
  `input_cost`, `output_cost`, `reasoning_cost`, `total_cost`, and the cost
  `line_items` shape are not pinned here. They depend on catalog data.
- Operations other than `:chat`. Object, embedding, rerank, image, speech,
  transcription, OCR, and evaluate summaries are covered only where an older
  test covers them. Evaluate is in `test/req_llm/telemetry/contract_test.exs`.
- Retry events on a real streamed request or a real buffered retry. The old
  tests drive retries with a manual context and with the stream server.
- Stream cancel, timeout, and mid-stream failure through the public
  `stream_text/3` path. The old stream server tests cover them with a fake
  provider.
- Transports `:websocket` and `:in_process`. `test/req_llm/in_process_streaming_test.exs`
  checks only the `:in_process` start event.
- Reasoning usage events (`usage_updated`, `details_available` milestones) on a
  real streamed request. `test/req_llm/stream_server/telemetry_test.exs` covers
  them.
- The request body sniffing for unknown providers (for example Groq, xAI,
  OpenRouter, Z.AI Coder, `zai_coding_plan`, Alibaba CN). `provider_test.exs`
  covers some of them through prepared requests.
- Azure DeepSeek and the Vertex family metadata path are covered only by
  `test/req_llm/telemetry/provider_test.exs`, with selected keys.
- Credential redaction for providers other than OpenRouter. The contract file
  uses one provider with an API key. Other credential types (Vertex tokens,
  Bedrock keys) are not checked in telemetry.
- Time units and values. No test pins durations, timestamps, or ids.
- Application config for the OpenTelemetry bridge.

## Suspected defects

The tests pin today's behavior. These facts look wrong against
`guides/telemetry-contract.md`. They are not fixed here.

- The buffered `[:req_llm, :token_usage]` measurements have an extra `pricing`
  key. The guide lists `tokens`, `cost`, and four optional cost keys. See
  `lib/req_llm/telemetry.ex` function `token_usage_measurements/1`, around line
  2484, and `lib/req_llm/step/usage.ex` around line 79.
- The `usage` value has two shapes. Buffered stop events carry a nested map.
  Streamed stop events carry a flat map. The guide names one "normalized usage
  map". The streamed `tokens` measurement then holds the whole flat usage,
  `pricing` included.
- The token usage event comes before the stop event for buffered requests and
  after it for streamed requests.
- The buffered exception `error` term keeps the encoded request body. The body
  holds the prompt text. Payload capture is off, so a consumer expects no
  message content. See `lib/req_llm/step/error.ex` lines 75, 107, 118, 133.
- The `max_tokens` request option appears for buffered requests only.
- The streamed `response_summary` on stop has a `finish_reason` key that the
  guide does not list.

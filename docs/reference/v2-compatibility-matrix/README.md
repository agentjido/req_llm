---
title: V2 compatibility matrix
status: current
last-reviewed: 2026-12-10
---

# V2 compatibility matrix

## Purpose

Show which test protects each public contract before the V2 internal
migration starts. This matrix is the result of roadmap step V2-01.

A contract test describes what the code does today. It does not describe what
the code must do. A V2 migration step must keep each contract test green
without a change to the test.

## Pages

| Page | Contract area | Test file | Tests |
| --- | --- | --- | --- |
| [Model input and Router](model-input-router.md) | Accepted model forms, errors, warnings, fallbacks, Router input | `test/contracts/model_input_router_contract_test.exs` | 43 |
| [Wrapper platforms](wrapper-platforms.md) | Azure, Vertex, Bedrock, OpenRouter, and custom provider selection | `test/contracts/wrapper_platform_contract_test.exs` | 56 |
| [Value shapes](value-shapes.md) | Public struct keys, defaults, Inspect, JSON, equality, errors | `test/contracts/value_shape_contract_test.exs` | 156 |
| [Streams](streams.md) | Chunk order, projections, terminal behavior, cleanup, buffered and streamed parity | `test/contracts/stream_contract_test.exs` | 92 |
| [Telemetry](telemetry.md) | Events, metadata, measurements, redaction, reasoning metadata | `test/contracts/telemetry_contract_test.exs` | 55 |

The host integration and provider extension contracts are in
[`test/contracts/README.md`](../../../test/contracts/README.md).

Run the V2 contract tests with:

```sh
mix test test/contracts
```

## Source references

The file and line references on these pages come from `origin/main` commit
`56a74261`, before the V2 steps moved code. The contract tests do not depend on
them. The moved code is now here:

| Old location | Current location | Step |
| --- | --- | --- |
| Model resolution in `lib/req_llm.ex` | `model_resolver.ex` | V2-03 |
| `provider/defaults.ex` | `provider/defaults/*` | V2-07 |
| `providers/google.ex` | `providers/google/*` | V2-16A |
| `providers/openai/responses_api.ex` | `providers/openai/responses_api/*` | V2-16B |
| `providers/anthropic.ex` | `providers/anthropic/*` | V2-16C |
| `providers/azure.ex` | `providers/azure/*` | V2-16D |
| `providers/amazon_bedrock.ex` | `providers/amazon_bedrock/*` | V2-16E |
| Tools, token limits, and reasoning in `azure/anthropic.ex`, `google_vertex/anthropic.ex`, and `amazon_bedrock/anthropic.ex` | `providers/anthropic/adapter_helpers.ex`, `providers/anthropic/platform_reasoning.ex` | V2-15A |
| Reasoning rules in `telemetry.ex` | `telemetry/reasoning.ex` | V2-14A |
| Payload and summary builders in `telemetry.ex` | `telemetry/payload.ex`, `telemetry/summary.ex` | V2-13C |
| Usage and cost in `step/usage.ex` and `stream_server.ex` | `usage/pipeline.ex`, `usage/stream_merge.ex` | V2-13A, V2-17 |
| Retry and error rules in `step/retry.ex`, `step/error.ex`, `streaming/retry.ex`, and `streaming/failure.ex` | `retry_policy.ex`, `http_error_mapping.ex` | V2-13B |
| Finish reason tables | `provider/finish_reason.ex` | V2-18, V2-17 |
| Fixture capture in `stream_server.ex` and test support | `fixture_capture.ex` | V2-13D |
| Decode, chunk, and metadata work in `stream_server.ex` | `stream_server/*` | V2-17 |

## Suspected defects

Some tests pin behavior that is a suspected defect. The behavior is observable,
so an internal migration must not change it by accident. A correction is a
separate `fix:` change on `main`. That change updates the contract test.

Tests in three files carry the tag `suspected_defect`. Run them with:

```sh
mix test --only suspected_defect
```

The stream contract tests are table-driven and do not carry the tag. The
[streams page](streams.md) lists the differences they pin.

| Area | Suspected defect | Source |
| --- | --- | --- |
| Model input | `ReqLLM.model/1` raises `KeyError` for an unsupported input. It does not return an error tuple. | `lib/req_llm.ex` |
| Model input | `ReqLLM.model!/1` raises `UndefinedFunctionError` for a malformed string. | `lib/req_llm.ex` |
| Wrapper platforms | Azure and Vertex send `tool_choice` as the string `"auto"` to Anthropic endpoints. | `azure/anthropic.ex`, `google_vertex/anthropic.ex` |
| Wrapper platforms | Bedrock can send a thinking budget larger than `max_tokens`. | `amazon_bedrock.ex` |
| Wrapper platforms | The Bedrock OpenAI decode loses `content_filter`, reasoning tokens, and thinking content. | `amazon_bedrock/openai.ex` |
| Wrapper platforms | Vertex ignores a namespaced `region` and namespaced credentials. | `google_vertex.ex` |
| Wrapper platforms | An Azure Foundry Claude request has two `"model"` keys. | `azure.ex` |
| Telemetry | The exception event of a failed buffered request keeps the encoded request body when payload capture is off. | `step/error.ex` |
| Telemetry | The `usage` shape and the `token_usage` position differ between buffered and streamed requests. | `step/usage.ex`, `stream_server.ex` |
| Streams | Gemini ignores an error event in a stream. | `providers/google.ex` |
| Streams | The finish reason of a streamed tool call differs between projections for Responses and Gemini. | `stream_response.ex` |
| Streams | A streamed response puts text before thinking content. | `provider/defaults/response_builder.ex` |
| Streams | Events after the first terminal chunk survive only in the same transport read. | `stream_server.ex` |
| Values | `Enumerable.slice/1` for `ReqLLM.Context` returns a function of arity 2. | `context.ex` |

Only the model input rows and the telemetry request-body row were checked a
second time by the lead. The other rows come from the Task reports and from
tests that pass.

## Open items

- V2-01F, the migration ledger reconciliation, waits for an owner decision.
- One run of the full suite failed one test in a Task worktree. The test name
  was not recorded. Three later runs on `release/v2` passed.
- Each page has a section "Gaps not covered". The main gaps are operations
  other than chat, WebSocket and in-process transports, parallel tool calls,
  media content, and cloud credential flows.

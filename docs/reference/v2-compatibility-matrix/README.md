---
title: V2 compatibility matrix
status: current
last-reviewed: 2026-12-13
---

# V2 compatibility matrix

## Purpose

Show which test protects each public contract before the V2 internal
migration starts. This matrix is the result of roadmap step V2-01.

A contract test describes what the code does today. It does not describe what
the code must do. A V2 migration step must keep each contract test green
without a change to the test.

## Application upgrade

The [public API invariant](public-api-invariant.md) defines the release
test and lists each exception for a deprecated function.

The [V1 application check](application.md) records the candidate API,
the cross-version comparisons and the remaining migration work.

## Pages

| Page | Contract area | Test file | Tests |
| --- | --- | --- | --- |
| [Model input and Router](model-input-router.md) | Accepted model forms, errors, warnings, fallbacks, Router input | `test/contracts/model_input_router_contract_test.exs` | 43 |
| [Wrapper platforms](wrapper-platforms.md) | Azure, Vertex, Bedrock, OpenRouter, and custom provider selection | `test/contracts/wrapper_platform_contract_test.exs` | 56 |
| [Value shapes](value-shapes.md) | Public struct keys, defaults, Inspect, JSON, equality, errors | `test/contracts/value_shape_contract_test.exs` | 156 |
| [Streams](streams.md) | Chunk order, projections, terminal behavior, cleanup, buffered and streamed parity | `test/contracts/stream_contract_test.exs` | 92 |
| [Telemetry](telemetry.md) | Events, metadata, measurements, redaction, reasoning metadata | `test/contracts/telemetry_contract_test.exs` | 57 |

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
| Model resolution in `lib/req_llm.ex` | `model/resolver.ex` | V2-03 |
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
| Retry and error rules in `step/retry.ex`, `step/error.ex`, `streaming/retry.ex`, and `streaming/failure.ex` | `http/retry_policy.ex`, `http/error_mapping.ex` | V2-13B |
| Finish reason tables (including `telemetry.ex`) | `provider/finish_reason.ex` | V2-18, V2-17, V2-19C |
| `tool_call_args_lost` emit in `chunk_accumulator.ex` | `telemetry.ex` | V2-19C |
| Structured object extraction copies | `provider/object_extraction.ex` | V2-15B, V2-11, V2-19A |
| Fixture capture in `stream_server.ex` and test support | `fixture_capture.ex` | V2-13D |
| Decode, chunk, and metadata work in `stream_server.ex` | `stream_server/*` | V2-17 |

## Suspected defects

Some tests pin behavior that is a suspected pre-existing V1 defect. Because the
behavior is observable, an internal refactor must not change it by accident.
Fixes belong on `main` and update the pinning contract test.

Tests in three files (`model_input_router_contract_test.exs`,
`wrapper_platform_contract_test.exs`, `telemetry_contract_test.exs`) carry
`@tag suspected_defect: true`. Run them with:

```sh
mix test --only suspected_defect
```

The stream contract tests are table-driven and do not carry the tag; see
[streams.md](streams.md). The full consolidated defect list (`H1`–`H13` and
`SD1`–`SD6`) lives in the [V2 plan defect register](../../plans/v2-plan.md#10-defect-register-h1h13-and-matrix-suspected-defects).

## Coverage boundaries

- V2-01F (migration ledger reconciliation) is complete (`2f3c8744`); see the
  [V2 plan](../../plans/v2-plan.md).
- The [H5 fix](../../plans/v2-plan.md#10-defect-register-h1h13-and-matrix-suspected-defects)
  isolates request telemetry for each embedding test. The three cases check
  [content parts](../../../test/req_llm/embedding_test.exs#L311),
  [data URLs](../../../test/req_llm/embedding_test.exs#L340) and
  [mixed-case data URLs](../../../test/req_llm/embedding_test.exs#L402).
- Each matrix page includes a "Gaps not covered" section. The main gaps are
  non-chat operations, WebSocket and in-process transports, parallel tool calls,
  media content parts, and cloud credential flows.

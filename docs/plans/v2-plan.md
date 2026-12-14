---
title: ReqLLM V2 scope and execution plan
status: active
last-reviewed: 2026-12-13
---

# ReqLLM V2 scope and execution plan

## 1. Status at a glance

- **Branch and base:** `release/v2` includes `origin/main` through `580b9dc1` (GPT-6.3 Astra catalog update).
- **Package metadata:** `mix.exs` version `2.0.0`, Elixir `~> 1.15`, `telemetry ~> 1.0`, `llm_db >= 2026.12.1 and < 2028.0.0` (locked `2026.12.1`), `zoi ~> 0.19.0 or ~> 0.20.0`.
- **Current state:** Core consolidation steps (`V2-00` through `V2-19C`), the `roadmap/llmdb-calver-2027` merge (`0f492d4b`), Stage 2 pre-RC fixes (`B1`, `SD1`, `H13`, `H1`–`H3`, `1.33.0`, `SD6` and retired-model coverage quarantine), Wave 2 hardening (`N1`–`N5`, `RequestPlan` consolidation and plan-time `execution`, V2-18 finish-reason and error centralization, V2-13D stream/WebSocket capture and `H13` live billing capture redaction, 0 ExDoc warnings, LLMDB 2027 test compatibility), `B2` fix (`eac38279`), the full offline **G6** gate, and independent full-diff plus compiled parity verification (**APPROVED**, 0 blocking, 0 non-blocking) are complete on `release/v2`. Owner decisions **O1–O6** are resolved for that baseline.
- **2.0.0 candidate** — [Draft PR #1337](https://github.com/agentjido/req_llm/pull/1337) contains the Finch changes. The [application checks](../reference/v2-compatibility-matrix/application.md) cover 399 V1 signatures. The [release check](../reference/v2-compatibility-matrix/public-api-invariant.md) compares the exact provider and transport changes. The earlier offline approval applies only to its original baseline.
- The [local compatibility review](v2-api-compatibility.md) resolves 186 of 383 differences. The [provider migration](v2-provider-migration.md) accounts for the other 197. Keep the Finch dependency check and the 25 deprecated exceptions unchanged.
- The [provider options review](v2-provider-options.md) covers the local work
  after `838d0693`. It measures how often routing and execution resolve the same options.
- The [HTTP core review](v2-http-core.md) measures the local changes after
  `b9a41974`. It covers the shared request builder, buffered execution and retry rules.

## 2. Authority, grants, and product boundary

### Authority order

1. Current ReqLLM code and tests define implemented behavior.
2. [`guides/compatibility.md`](../../guides/compatibility.md) defines protected V1 public, value, streaming, provider, telemetry, and host contracts.
3. This document (`docs/plans/v2-plan.md`) is the single authoritative plan for V2 direction, scope, architecture, execution, status, and release readiness.
4. V2-01F records the ledger at `2f3c8744`. The current [exception list](../../test/contracts/v1_deprecated.txt) names exactly 25 deprecated V1.32.0 signatures and their replacements. The release check verifies these against the tag. A migration warning grants no additional exception.
5. Closed [GitHub issue #830](https://github.com/agentjido/req_llm/issues/830) (closed 2026-10-12) records a superseded V2 breaking scope.
6. [`mikehostetler/reqllm_next`](https://github.com/mikehostetler/reqllm_next) (branch `main`, 2026-04-03) supplies non-authoritative prototype ideas only.

### Resolved owner decisions and grants

| ID | Decision or grant | Resolution |
| --- | --- | --- |
| D1 | Is the 2026-11-15 stable-API V2 direction the authority, and can V2-00 land on `release/v2`? | Yes (2026-12-09). |
| D2 | Ordering between `roadmap/llmdb-calver-2027` and V2-03 (conflicted in `lib/req_llm.ex`). | Initially LLMDB first (2026-12-09); **amended 2026-12-09** so V2-03 landed first (`9f7ab8a3`). `roadmap/llmdb-calver-2027` (`2df63c84`) was merged into `release/v2` in `0f492d4b` and reconciled in `lib/req_llm/model_resolver.ex`, `lib/req_llm/providers/openai_codex.ex`, and `lib/req_llm/billing.ex`. |
| D3 | Are added consolidation steps V2-13 to V2-18 in V2 scope? | Yes (2026-12-09). |
| D4 | Can the lead commit on `v2/*` branches and merge into `release/v2`? | Yes, local only (2026-12-09). Pushes, PRs, tags, and releases require a separate grant. |
| D5 | Can first-party providers add internal declarations when core branches move to providers? | Yes, marked internal (`@doc false` `resolved_*` functions, 2026-12-09). Public callbacks need a separate decision. |
| G2-grant | Proceed through remaining consolidation steps without stopping at intermediate gates G3–G5. | Granted 2026-12-10. Covers V2-06B, V2-14C, and V2-19A–C in addition to V2-05–V2-18. |
| O1–O6 grant | Finish the V2 plan locally per O1–O6 recommendations (version `1.33.0`, LLMDB merge, pre-RC fixes, retired-model coverage quarantine, independent full-diff review). | Granted 2026-12-10, local commits and merges only. No push, PR, tag, publish, or live APIs. See Section 12. |

**Not authorized by this plan:** pushes, GitHub PR/issue changes, tags, Hex publication, releases, live or paid provider API calls, public breaking changes, or edits to `CHANGELOG.md`.

### Product boundary

ReqLLM owns one model interaction: resolve and validate a model, translate options, perform one request or stream, and normalize provider output into responses, tool calls, usage, warnings, and errors. Jido or another application host owns loops, tool execution, approvals, memory, workflow state, delegation, durable execution, and sandboxes. See [`guides/compatibility.md`](../../guides/compatibility.md#reqllm-and-jido-ownership) for the full boundary table.

## 3. Direction and scope

ReqLLM V2 consolidates the library behind the V1 public API. The release target is an upgrade that needs only a dependency change for users of protected contracts. Keep the differences from this target visible until each one has a test and a resolution.

### Compatibility shell

V2 must preserve the following [protected contracts](../../guides/compatibility.md), except for the [listed deprecated signatures](../../test/contracts/v1_deprecated.txt).

- documented facade and operation functions, arities, bang variants, defaults, and return tuples;
- all supported model input forms (`"provider:model"` strings, tuples, full plain maps, `%LLMDB.Model{}`) without requiring catalog membership when routing metadata is sufficient, plus `ReqLLM.Router`;
- all operation families (text, object, embedding, image, speech, transcription, rerank, OCR, video, compaction, evaluation) and all current providers, wrapper platforms (Azure, Google Vertex, Amazon Bedrock, OpenRouter), and custom providers;
- flat and namespaced `provider_options` and current structured-output validation defaults;
- public struct shapes, defaults, equality, `Inspect`, JSON encoding, errors, telemetry contracts, and streaming chunk order, projections (`events/1`, `tokens/1`, etc.), cancellation, and terminal behavior; and
- `ReqLLM.Provider` and `ReqLLM.Provider.Defaults` callbacks, helpers, macro, registration, and option precedence.

The owner permits a new provider interface. Only the [listed provider and transport changes](../../test/contracts/v1_transport.txt)
can differ from the V1 declarations outside the deprecation list. The application API stays protected.
Any further removal requires a separate decision.

### Includes

- Compatibility contract suites and matrices covering model inputs, Router, wrapper platforms, value shapes, streams, and telemetry (`V2-01A`–`V2-01E`), plus reconciliation of `priv/deprecations.json` (`V2-01F`).
- One internal operation descriptor (`ReqLLM.Operation.Descriptor`), one effect-free internal model resolver (`ReqLLM.Model.Resolver`), and Router-aware `RequestPlan` planning across all operation families (`V2-02`–`V2-05J`).
- `ReqLLM.RequestPlan` keeps the hosting provider and wire protocol together throughout execution.
- Smaller internal modules behind `ReqLLM.Provider.Defaults` (`V2-07`) and the five largest first-party provider modules (`V2-16A`–`V2-16E`).
- One internal `ReqLLM.Provider.Reduction` contract for buffered and streamed generation output (`V2-08`, `V2-09A`–`V2-09D`, `V2-19A`), while non-generation operations retain explicit result policies.
- First-party `Context` accessor reads while keeping public chronological list storage (`V2-10`).
- One internal owner for each cross-cutting concern: usage/cost, retry/HTTP errors, telemetry, fixture capture, reasoning rules, provider declarations, shared wrapper helpers/object extraction, finish reasons, and reduced `StreamServer` responsibilities (`V2-13`–`V2-18`, `V2-19C`).
- Removal of verified dead and exact-duplicate internal paths (`V2-11`) and offline release-candidate verification (`V2-12`).

### Excludes

- Any additional incompatible change to a public contract.
- Rejection of flat provider options, strict structured-output validation as default, or canonical events as the default raw stream.
- Replacement of `ReqLLM.Provider`, a Spark DSL or compile-time provider manifest, opaque `Context` storage, or a second runtime.
- Reduced provider, operation, model-input, or wrapper-platform support.
- LLMDB or LLMCatalog changes, new runtime dependencies, or Elixir version increases based only on `reqllm_next`.
- Live or paid provider checks without separate owner authority.

### Completion criteria (reconciled)

The original Nov 15 scope required removing every superseded internal branch before release. On 2026-12-10 the project owner resolved **O1** to define V2 completion as: public contracts preserved, one internal owner per cross-cutting concern, full release-candidate exit checklist (Section 9) green, and any remaining intentional/deferred Class-C items accepted as post-release minor work. Wave 2 subsequently closed all review notes (`N1`–`N5`) and four additional Class-C items (Section 8).

## 4. Current request architecture

The local V2 implementation on 2026-12-11 supersedes the execution design in
the historical step ledger. The release gate stays open.

```text
Public operation
  -> resolve model or Router input and select the provider
  -> RequestPlan (host, transport, wire protocol, decoder, builder)
  -> Runtime
     -> buffered request -> provider decode -> usage and operation result -> telemetry
     -> stream -> host parser -> event decoder -> queue -> response builder on demand
  -> public result
```

### Where to make a change

- Add an operation in [Operation.Descriptor](../../lib/req_llm/operation/descriptor.ex).
  The descriptor records the schema, model capability, evidence category and
  stream support. Check model support in
  [Model.Capabilities](../../lib/req_llm/model/capabilities.ex).
  Pass the result callback to the runtime.
- Select the route in [RequestPlan](../../lib/req_llm/request_plan.ex).
  Keep the hosting provider responsible for authentication, signing, and
  transport framing. A provider can bind a different decoder and builder to
  the wire format. For example, Azure can use OpenAI Responses. Bedrock can
  use native AWS events or a compatible SSE endpoint. Keep provider-specific
  route details out of diagnostic output.
- Use [Provider.Options](../../lib/req_llm/provider/options.ex) for provider
  callbacks. Diagnostics use the same callbacks and warning rules without
  injecting execution defaults or preparing a network request. A diagnostic
  returns option names and redacted warnings.
- Set HTTP options and hooks in [Provider.HTTPRequest](../../lib/req_llm/provider/http_request.ex).
  The HTTP client reuses the prepared first attempt. It starts each retry
  from the base request so that the provider can sign it again. Use
  `HTTP.Request.sensitive_header_names/0` for capture and cross-origin redirects.
- In [Runtime](../../lib/req_llm/runtime.ex), a failed operation callback on a
  successful HTTP response emits a request exception. An HTTP error that the
  operation callback handles keeps the request stop event with an error reason.
- [StreamResponse.Materialization](../../lib/req_llm/stream_response/materialization.ex)
  keeps the selected builder and the output validation settings in the existing
  metadata process. The default builder consumes deltas as they arrive. Protocols
  that require the original sequence still receive a list. The server collects
  the assistant message for metadata, merges adjacent text with the same boundary,
  and omits private reasoning. Memory use still grows with message size.

### Offline checks on 2026-12-11

[Protocol tests](../../test/req_llm/request_plan/protocol_test.exs) cover
OpenAI option translation, Azure Responses metadata and Bedrock endpoint selection.
The [accumulator tests](../../test/req_llm/provider/chunk_accumulator_test.exs)
check the final message and the data that the server retains.

A local BEAM call trace used an in-memory HTTP adapter and 1, 10 and 100 text
events. Each stream ended with a finish reason and a done marker. Each case
returned the expected text length. The counts below measure calls per stream.

| Function | 1 event | 10 events | 100 events |
| --- | ---: | ---: | ---: |
| OpenAI Chat `resolved_request_surface/2` | 1 | 1 | 1 |
| Azure Chat `ModelFamily.get_formatter/2` | 1 | 1 | 1 |
| Bedrock Mantle Chat `Routing.route/5` | 1 | 1 | 1 |
| `HTTP.Client.prepare_static_request/2` on each host | 1 | 1 | 1 |
| `Streaming.Fixtures.canonical_json_from_finch_request/1` on each host | 1 | 1 | 1 |

In a separate test, the consumer drained 4,096 text chunks of 256 bytes each
before the adapter sent the done marker. The queue was empty. The server held
one text segment of 1 MiB for the final message and no separate text buffer.
These checks measure local behavior. They do not measure provider latency.

### Cross-cutting internal owners

| Concern | Internal owner | As-built notes |
| --- | --- | --- |
| Model input | `ReqLLM.Model.Input`, `Model.Resolver` | Input merges tuple defaults. The resolver returns an `LLMDB.Model` and warnings. The facade emits the warnings. |
| Operation metadata | `ReqLLM.Operation.Descriptor` | One descriptor per operation defines option schema, model capability, evidence category and stream support. |
| Model support | `ReqLLM.Model.Capabilities` | The operation checks support after provider selection. Standalone model checks also verify the provider. |
| Request planning | `ReqLLM.RequestPlan`, `RequestPlan.Input` | Direct models, Router results and low-level streams use the same plan structure. |
| Provider selection | `ReqLLM.Provider.Adapter` | Select the registered provider or check the catalog gateway contract. Only built-in providers supply internal declarations. |
| Execution | `ReqLLM.Runtime`, `Operation.Metadata` | The runtime runs the request. Detailed results use metadata from the HTTP response. |
| Generation reduction | `ReqLLM.Provider.Reduction`, `Provider.ChunkAccumulator` | The default stream retains thinking deltas for reasoning details. Buffered output retains the original block order. |
| Usage and cost | `ReqLLM.Usage.Pipeline`, `Usage.StreamMerge` | Single owner for buffered and streamed paths; 8 pre-existing path differences kept as explicit `:buffered` / `:stream` clauses. |
| Retry and HTTP errors | `ReqLLM.HTTP.RetryPolicy`, `ReqLLM.HTTP.ErrorMapping` | Single owner with explicit `:buffered`, `:stream`, `:operation`, and `:codex` clauses, plus centralized `API.Response` error readers across all 10 provider error decoders (`f79dadbc`). |
| Telemetry and reasoning rules | `ReqLLM.Telemetry`, `Telemetry.Payload`, `Telemetry.Summary`, `Telemetry.Reasoning` | `lib/req_llm/telemetry.ex` is the sole `:telemetry.execute/3` caller in `lib/`. Provider reasoning rules moved to 15 providers + 5 wrapper formatters; `declaring_provider/3` uses `Declarations.first_party/3` (`995a697a`). |
| Finish reasons | `ReqLLM.Provider.FinishReason` | Explicit vocabulary clauses across all stream, telemetry, protocol, and status-based finish mappers (including Google Interactions, OpenAI Realtime, and OpenAI Responses background, `f79dadbc`). |
| Structured object extraction | `ReqLLM.Provider.ObjectExtraction` | Shared reader with explicit options (`pick: :first`, `text: :without_tool_calls`, `text: :first_text_part`) across wrappers, defaults, Anthropic, ZAI, and xAI. |
| Wrapper Anthropic helpers | `Providers.Anthropic.AdapterHelpers`, `PlatformReasoning` | Shared tools, token limits, structured output, decode, and reasoning translation for Azure, Vertex, and Bedrock Anthropic. |
| Fixture capture | `ReqLLM.FixtureCapture` | Buffered, streamed and billing capture share the HTTP list of sensitive headers. |
| Stream lifecycle | `ReqLLM.StreamServer` + `stream_server/*` | Owns GenServer queue, back pressure, timeouts, and lifecycle; decode, chunk shaping, object JSON, message, and metadata moved to `stream_server/*`. |

### Module size reductions (`origin/main` `56a74261` -> `release/v2` `eac38279`)

| File | `origin/main` | `release/v2` | Notes |
| --- | --- | --- | --- |
| `lib/req_llm.ex` | 1,929 | 1,375 | Extracted `lib/req_llm/model_resolver.ex` (579 lines after `0f492d4b` LLMDB merge). |
| `lib/req_llm/provider/defaults.ex` | 2,257 | 549 | 7 internal modules under `provider/defaults/` (`H3` moduledoc fixed in `e7573dcc`). |
| `lib/req_llm/providers/google.ex` | 4,369 | 418 | 11 internal modules under `providers/google/`. |
| `lib/req_llm/providers/openai/responses_api.ex` | 3,471 | 175 | 10 internal modules under `providers/openai/responses_api/`. |
| `lib/req_llm/providers/anthropic.ex` | 2,123 | 364 | 10 internal modules under `providers/anthropic/`. |
| `lib/req_llm/providers/azure.ex` | 1,943 | 617 | 8 internal modules under `providers/azure/`. |
| `lib/req_llm/providers/amazon_bedrock.ex` | 1,700 | 501 | 9 internal modules under `providers/amazon_bedrock/`. |
| `lib/req_llm/telemetry.ex` | 2,562 | 1,278 | Extracted `telemetry/{reasoning,payload,summary}.ex`; added `sanitize_telemetry_error/2` (`b7eac61d`). |
| `lib/req_llm/stream_server.ex` | 1,883 | 1,516 | Includes 414 lines of public docs/specs; extracted `stream_server/*` and `usage/stream_merge.ex`. |

## 5. Execution rules, Task gate, and stop conditions

### Consolidation rules

1. Add a compatibility test before moving an internal contract.
2. Expand the existing internal boundary before migrating callers; do not create a second top-level runtime.
3. Migrate one bounded operation or protocol family at a time.
4. Keep the old internal path until equal behavior is proven with contracts and recorded fixtures.
5. Remove the old path only after all callers move, with a clear rollback point per unit.
6. Do not mix an internal architecture refactor with a public behavior change. When duplicated copies differ, preserve the difference as an explicit clause or option and file a separate `fix:` candidate for `main`. *(Note: commit `991ea75d fix(provider)` on `release/v2` is an internal V2 restoration accepting `nil` stream metadata after V2-09A, not a V1 bug fix; classify it accordingly in release notes.)*
7. Use recorded fixtures only; live provider checks require separate owner authority.

### Task gate

Every Task passes all checks in its own worktree before landing on `release/v2`:

1. `mix format --check-formatted`
2. `mix compile --warnings-as-errors`
3. `mix test`
4. `mix test test/coverage/ --include coverage` (adds zero failures beyond the coverage baseline)
5. `mix quality`
6. `git diff release/v2 --stat` stays within the Task write scope.
7. Zero public function, struct field, option, callback, default, or telemetry changes (verified by `test/contracts/`).
8. No comments inside function bodies; no edits to `CHANGELOG.md`.

### Stop conditions

Hold the affected Task and report to the owner when: a check requires a public contract change; a fixture requires a new live recording; the same check fails three times; a Task needs files outside its write scope; `main` changes a file touched by an open Task; or existing grants do not cover the next action. Independent Tasks continue.

## 6. Governance gates (`G0`–`G6`)

| Gate | When | Owner decides | Outcome |
| --- | --- | --- | --- |
| G0 | Before any Task | Resolve D1–D5. | **Accepted 2026-12-09.** D1–D5 resolved (D2 later amended 2026-12-09). |
| G1 | After Wave 1 (`V2-01A`–`V2-01F`) | Compatibility matrix protects migration. | **Accepted 2026-12-09** (V2-01F completed 2026-12-10). `mix test` 6,655 passed; coverage 207/222 baseline. |
| G2 | After `V2-04` | Planning design before operation migrations. | **Accepted 2026-12-10.** Owner instructed to proceed through all steps without stopping at intermediate gates. |
| G3 | After `V2-06` and `V2-07` | Wrapper platform and custom provider compatibility. | **Waived** by 2026-12-10 owner instruction (contracts green; no separate second-Opus verifier verdict recorded). |
| G4 | After each `V2-09` family | Buffered/streamed reduction parity per family. | **Waived** by 2026-12-10 owner instruction (fixtures green; no separate second-Opus verifier verdict recorded). |
| G5 | Before `V2-11` | Approved list of old paths to remove. | **Waived** by 2026-12-10 owner instruction; V2-11 removed only verified dead/exact-duplicate code. |
| G6 | Before release (`V2-12`) | Complete compatibility matrix, O1–O6, and release decision. | **Open.** The earlier offline checks passed at `eac38279`. Resolve the V1.32.0 API differences, verify the current candidate, review release notes and obtain release approval. |

## 7. Step and progress ledger

Commits on `release/v2` are the authority for completion. Every completed step passed `mix quality` and matched the 207/222 coverage replay baseline unless noted. This consolidation reclassifies `V2-14A` and `V2-13D` from Complete (in the prior ledger) to Partial because documented residuals remain (Section 8, items 7 and 8).

| Step | Wave | State | Commit(s) | Summary and gate evidence |
| --- | --- | --- | --- | --- |
| V2-00 | 0 | Complete (2026-12-09) | `a87c4db1` | Landed initial V2 direction, scope, source map, and roadmap docs without conflict (now consolidated into this plan). |
| V2-01A | 1 | Complete (2026-12-09) | `1b588739` | Model input and Router contracts (`test/contracts/model_input_router_contract_test.exs`, 43 tests). |
| V2-01B | 1 | Complete (2026-12-09) | `93c39fe2` | Wrapper platform contracts (`test/contracts/wrapper_platform_contract_test.exs`, 56 tests). |
| V2-01C | 1 | Complete (2026-12-09) | `04947fa8` | Public value-shape contracts (`test/contracts/value_shape_contract_test.exs`, 156 tests). |
| V2-01D | 1 | Complete (2026-12-09) | `a1b21fc4` | Stream and buffered-parity contracts (`test/contracts/stream_contract_test.exs`, 92 tests). Defined lossless reduction requirements (`streams.md`). |
| V2-01E | 1 | Complete (2026-12-09) | `557369a8` | Telemetry contracts (`test/contracts/telemetry_contract_test.exs`, 55 tests). |
| V2-01F | 1 | Complete (2026-12-10) | `2f3c8744` | Reconciled `priv/deprecations.json` (15 deprecations, 4 checks all `unapproved`/`actionable: false`); `mix req_llm.migration_audit` exits 0; updated audit guide and tests. |
| V2-07 | 2 | Complete (2026-12-09) | `dc99f3ed` | Split `provider/defaults.ex` (2,257 -> 550 lines, 7 internal modules) behind unchanged public macro, callbacks, specs, and delegates. |
| V2-02 | 2 | Complete (2026-12-09) | `f0eff601` | Extended `ReqLLM.ModelOperation` with 14 execution operation descriptors; `ModelInput` and `RequestPlan` read it (+20 tests; 6,675 passed). |
| V2-03 | 2 | Complete (2026-12-09) | `9f7ab8a3` | Extracted effect-free `ReqLLM.ModelResolver` (cherry-pick of `4d3bb4d6` per amended D2). `req_llm.ex` 1,929 -> 1,375; warnings returned as data; 6,680 passed. |
| V2-10 | 3 | Partial (2026-12-09) | `51924969` | Moved ~43 struct-asserted `Context` reads to `Context.to_list/1` and internal `Context.tools/1`. Non-struct-asserted / `Map.get(context, :tools, ...)` reads remain (see O5). |
| V2-04 | 3 | Complete (2026-12-09) | `9cb7226a` | Added `RequestPlan.Input.resolve/4` and `RequestPlan.from_input/3`; migrated buffered `generate_text` for direct and Router models (+14 tests; 6,694 passed). |
| V2-05A | 4 | Complete (2026-12-10) | `db8a3ace` | Migrated object, text stream, and object stream planning in `generation.ex` (+11 tests). |
| V2-05B–E | 4 | Complete (2026-12-10) | `974f87ec`, `7e962bfb`, `15690931`, `54078259` | Migrated embedding, rerank, image, speech, and transcription planning (+7 tests). |
| V2-05F–I | 4 | Complete (2026-12-10) | `656e3f0f`, `5d648d1d`, `cfb7eff4`, `3b67e81a` | Migrated OCR, video, compaction, and evaluation planning (+6 tests; 6,718 passed across V2-05A–I). |
| V2-05J | 4 | Complete (2026-12-10) | `03454590` | Migrated `Streaming.start_stream/4` and `StreamServer` start functions to `RequestPlan.from_stream_input/3` (+62 tests; 6,780 passed). |
| V2-06 | 5 | Partial (2026-12-10) | `316cb495` | Added `Provider.ResolvedExecution` resolved once by `Runtime` via `Provider.Adapter.resolve_execution/1` (+38 tests; 6,818 passed). Auth/route stay in Req pipelines; `execution` stays `nil` at plan time (see O4). |
| V2-06B | 5 | Complete (2026-12-10) | `5fefa721` | Added `resolved_wire_protocol/3` to all 40 first-party providers (9 protocols; custom providers default to `:provider`; 6,836 passed). |
| V2-14A | 6 | Partial (2026-12-10) | `318b8ec0` | Moved reasoning rules out of `telemetry.ex` into `Telemetry.Reasoning` + 15 providers + 5 wrapper formatters (all-catalog equality test; 6,845 passed). `provider/reasoning.ex` advisories remain. |
| V2-08 | 6 | Partial (2026-12-10) | `451fc159` | Added `resolved_response_builder/1` on 8 providers, defined `ReqLLM.Provider.Reduction` contract, and added `ReqLLM.Test.ReductionParity` (6,867 passed). Stream late builder selection remains (see O3). |
| V2-15A | 6 | Complete (2026-12-10) | `fbf7c6ee` | Shared `anthropic/adapter_helpers.ex` and `anthropic/platform_reasoning.ex` across Azure, Vertex, and Bedrock Anthropic (859 -> 569 lines; 4,556 equality comparisons). |
| V2-09A | 7 | Complete (2026-12-10) | `4bc9a29a`, `991ea75d` | OpenAI Chat, OpenAI-compatible, and OpenAI Responses builders use `Reduction` (2,191 fixtures equal; `991ea75d` restored `nil` stream metadata handling; 6,888 passed). |
| V2-14B | 8 | Partial (2026-12-10) | `758f4681` | Moved 8 provider branch groups out of core modules via `Provider.Declarations` + guard test (6,906 passed). Remainder finished in V2-14C. |
| V2-09B | 7 | Complete (2026-12-10) | `b41902c1` | `Anthropic.ResponseBuilder` uses `Reduction` across native, Azure, Vertex, and Bedrock Anthropic (334 fixtures equal). |
| V2-09C | 7 | Complete (2026-12-10) | `edb42fa1` | `Google.ResponseBuilder` uses `Reduction` for buffered and streamed Gemini (230 fixtures equal). |
| V2-09D | 7 | Complete (2026-12-10) | `d5d4b0a8` | MiniMax, Reflection, xAI, and new `AmazonBedrock.Converse.ResponseBuilder` use `Reduction` (388 fixtures equal; 6,934 passed). Remaining two paths finished in V2-19A. |
| V2-15B | 8 | Partial (2026-12-10) | `6f79bd52` | Added `ReqLLM.Provider.ObjectExtraction` for Azure, Vertex, and Bedrock OpenAI-format copies; ZAI/xAI/Anthropic folded in V2-19A. Bedrock hand-written OpenAI decode remains (H11). |
| V2-13B | 8 | Complete (2026-12-10) | `04d94ac7` | Added `ReqLLM.RetryPolicy` and `ReqLLM.HTTPErrorMapping` with explicit `:buffered`/`:stream` clauses (~93,000 equality comparisons). |
| V2-13A | 8 | Complete (2026-12-10) | `99e9b829` | Added `ReqLLM.Usage.Pipeline` for buffered and streamed usage/cost with 8 explicit path clauses (~55,000 comparisons; 6,953 passed). |
| V2-16A–E | 8 | Complete (2026-12-10) | `c007e524`, `1be8465e`, `9931ee55`, `c9dfc282`, `19a54290` | Split `google.ex`, `openai/responses_api.ex`, `anthropic.ex`, `azure.ex`, and `amazon_bedrock.ex` into focused internal modules with equal public surfaces (6,953 passed). |
| V2-18 | 8 | Partial (2026-12-10) | `688bbcd3` | Added `ReqLLM.Provider.FinishReason` (11/14 tables moved; telemetry tables and Codex retry later moved in V2-19C) and `:operation` clause on `HTTPErrorMapping`. Status-based mappers and 7 error readers remain. |
| V2-13C | 8 | Complete (2026-12-10) | `58918ae1`, `1c48dd86` | Unified telemetry emission in `ReqLLM.Telemetry` + `telemetry/{payload,summary}.ex` (147 sequences / 437 events snapshot equal; 7,107 passed). Last direct emit moved in V2-19C. |
| V2-14C | 8 | Complete (2026-12-10) | `8d4e2332` | Moved remaining provider facts out of `request_plan.ex`, `model_resolver.ex`, `model_operation.ex`, `video.ex`, `availability.ex`, and `doctor.ex` into 12 `resolved_*` declarations + 5 guarded files (7,121 passed). |
| V2-13D | 8 | Partial (2026-12-10) | `f39a7cea` | Added `ReqLLM.FixtureCapture` for buffered, streamed, and billing capture (~330 byte-equal cases; prod compile green). Billing stream observer in `finch_client.ex` and `web_socket_fixture.ex` remain. |
| V2-17 | 9 | Partial (2026-12-10) | `96eaf976` | Moved decode, usage merge, chunk shaping, object JSON, metadata, and telemetry hooks out of `stream_server.ex` (1,883 -> 1,516 lines vs ~900 target; structure guard test; 821 stream tests 5/5; 7,132 passed). `flush_stream_state` remains. |
| V2-11 | 10 | Partial (2026-12-10) | `0e448432`–`17f3d345` | Removed 5 dead internal functions (32 lines: `StepHistory.slice_latest_turn_steps_with_index/1`, `Usage.Normalize.tool_usage/1`, `Usage.Tool.{count/3,unit_match?/2}`, `GothAdapter.dependency_error/0`, `AWSAuthAdapter.dependency_error/0`), folded 3 exact duplicates into `ObjectExtraction`, updated `AGENTS.md`/`CONTRIBUTING.md`/`guides/adding_a_provider.md` (7,131 passed). |
| V2-19A | 10 | Complete (2026-12-10) | `fe2bc567`, `98ba8f18`, `8cd5ba72` | Moved Bedrock OpenAI-format and Meta Llama to `Reduction` (`AmazonBedrock.OpenAI.ResponseBuilder`, `Meta.Llama.ResponseBuilder`); removed `build_buffered_response/3` from all 3 builders; expressed ZAI/xAI/Anthropic rules via `ObjectExtraction` options. |
| V2-19B | 10 | Partial (2026-12-10) | `64403dc7` | Routed `RequestPlan.build/3` through `Input.resolve/4` and `from_input/4` (201,299 equal comparisons). Stopped before populating `execution` at plan time because 32 internal tests pin `nil` (see O4). |
| V2-19C | 10 | Complete (2026-12-10) | `3c37a53f`, `0d1f490c`, `52b6bd07` | Moved `tool_call_args_lost` emit to `ReqLLM.Telemetry` (with structure guard), moved both `telemetry.ex` finish-reason tables to `FinishReason`, and moved Codex retry to `RetryPolicy.decide(:codex, ...)` (~325,000 comparisons; 7,148 passed across V2-19A–C). |
| Plan consolidation | 11 | Complete (2026-12-10) | `57c5f745` | Consolidated 7 superseded V2 docs into `docs/plans/v2-plan.md`, updated `docs/README.md`, matrix, inbox, `README.md`, and `guides/v2-migration-audit.md`. |
| LLMDB merge | 11 | Complete (2026-12-10) | `0f492d4b` | Merged `roadmap/llmdb-calver-2027` (`2df63c84`, including `H5` fix `f46564a2` and fixture migration `c3f1895f`) with `--no-ff`; reconciled `model_resolver.ex`, `openai_codex.ex`, and `billing.ex`; widened `llm_db` (`>= 2026.11.4 and < 2028.0.0`) and `zoi` (`~> 0.19.0 or ~> 0.20.0`); 7,153 passed. |
| Full-diff review | 11 | Complete (2026-12-10) | `56a74261..514ecf5e` | Independent 4-way Opus review plus automated compiled parity checks (270 -> 350 modules, 0 public exports/callbacks/visibility changed, 0 new function-body comments). Found 1 blocking regression (`B1`) and 5 non-blocking notes (`N1`–`N5`). |
| Pre-RC core fixes | 11 | Complete (2026-12-10) | `995a697a`, `b7eac61d`, `e999401c`, `e7573dcc`, `ede205f8`, `04f0a76c` | Fixed `B1` (`telemetry/reasoning.ex:648`), `SD1` (scrubbed `request_body` on default buffered exception telemetry and updated `sequences.term` + tests), `H13` (billing capture and `Transcript` 14-header redaction), `H1`–`H3` (`:telemetry ~> 1.0`, `mix.exs` doc groups, `defaults.ex:13`), and bumped version to `1.33.0` (`O2`). |
| Pre-RC coverage | 11 | Complete (2026-12-10) | `49e7d655`, `24a15818`, `51f8c33a` | Fixed `SD6` (`TelemetryLiveTest` `fixture_opts/2` pipes and reasoning model lookup; widened Google assertion to accept `:effective_effort`) and quarantined all 15 unrecorded/retired coverage tests offline (`fixtures_mode() != :record`); coverage replay `207 passed, 18 skipped, 0 failed`. |
| Delta review (Stage 2) | 11 | Complete (2026-12-10) | `514ecf5e..51f8c33a` | Independent delta review verdict: **APPROVED WITH MINOR NOTES** (zero blocking findings; verified `B1`, `SD1` + `sequences.term`, `H13`, `H1`–`H3`, `1.33.0`, LLMDB merge, and coverage quarantine); plan updated in `41a82a26`. |
| Wave 2A (Planning and Execution) | 12 | Complete (2026-12-10) | `698294a3`, `203060b7`, `1ac5693b` | Closed `N2` (hardened `Declarations` explicit app load + cached O(1) `:persistent_term` lookup, removed dead `registered/3`), Item 1 + `N4` (single `RequestPlan` constructor path, private helpers, migrated 6 callers), Item 2 (`O4`) + `N1` (plan-time `execution` with lazy `wire_protocol/1` and `response_builder/1`, spoof-proof `Declarations` check), and 3 `R-LLMDB` 2027 test files. |
| Wave 2B (Reduction and Errors) | 12 | Complete (2026-12-10) | `e1db165d`, `f79dadbc`, `53a65df3` | Closed `N3` + `N5` (O(n) `Reduction`, single-pass streamed builders for Google/xAI/Responses/Anthropic, `Enum.to_list/1` Enumerable support), Item 6 (`V2-18` remaining 3 status finish-reason mappers and 10 provider `API.Response` error readers centralized), and fixed 10 ExDoc warnings. |
| Wave 2C (Capture, LLMDB, and Docs) | 12 | Complete (2026-12-10) | `af379419`, `4fb7dc05`, `26fe8741`, `e06365ba` | Closed Item 7 (`V2-13D` `FixtureCapture.stream_observer/4` and `record(:websocket, ...)`), `H13` live billing capture residual (`test/support/billing/capture.ex:21` 14-header redaction), remaining `R-LLMDB` 2027 test pins (router and telemetry embedding), and final 8 ExDoc warnings (**0 ExDoc warnings** total). |
| B2 fix | 12 | Complete (2026-12-10) | `eac38279` | Restored static `ReqLLM.model/1` + `%RequestPlan.Input{}` on all 6 declared-surface callers (`openai.ex`, `anthropic/request.ex`, `diagnostic.ex`) and model-first validation with regression tests in `test/req_llm/request_plan/compatibility_test.exs`. |
| Final review and parity | 12 | Complete (2026-12-10) | `56a74261..eac38279` | Independent Wave 2 + `B2` review and automated compiled parity check (350 modules): **APPROVED** (0 blocking, 0 non-blocking, 0 public export/callback/visibility/typespec/struct changes, 7/7 V1 parity probes exact). |
| V2-12 | 12 | Offline gate green (2026-12-10) | `8e80f5bd`, `514ecf5e`, `51f8c33a`, `eac38279` | Full offline G6 gate passed at `eac38279` (`mix test` 7,176 passed ×2, coverage 207/18 skipped/0 failed, `mix quality` clean, `MIX_ENV=prod` compile green, `mix docs -f html -f markdown` **0 warnings**, `mix hex.build --unpack` 419 files / 0 test files; scratch local `llmdb` 2027 **7,139/0 failed** and coverage **170/0 failed**). Remaining: push grant for draft PR CI and final G6 sign-off. |

## 8. Remaining work and residual inventory (post-Wave 2)

V2-19A–C closed 6 of the original 14 Class-C paths from the V2-11 inventory (`build_buffered_response/3`, Bedrock OpenAI and Meta Llama reduction, ZAI/xAI/Anthropic `ObjectExtraction` rules, `chunk_accumulator.ex` direct telemetry emit, both `telemetry.ex` finish-reason tables, and the Codex retry policy).

Wave 2 (`698294a3`–`eac38279`) closed **all 5 independent-review notes (`N1`–`N5`)** and **4 additional Class-C items**:

- **Closed Item 1 and `N4` (`203060b7`, `eac38279`):** `RequestPlan` now uses a single constructor path (`from_input/4` and `from_stream_input/3`); `from_resolved/5`, `from_stream/4`, and `from_resolved_stream/5` are private; all 6 declared-surface callers (`openai.ex`, `anthropic/request.ex`, `diagnostic.ex`) migrated onto static `ReqLLM.model/1` + `RequestPlan.Input`.
- **Closed Item 2 (`O4`) and `N1` (`203060b7`):** `Adapter.plan_execution/1` populates plan-time `execution` with lazy `wire_protocol/1` and `response_builder/1` and routes wire-protocol lookup through `Declarations` (blocking custom-module spoofing); `Runtime` consumes `plan.execution`.
- **Closed `N2` (`698294a3`):** `Declarations` loads `:req_llm` explicitly, raises on `:undefined`, caches O(1) `:persistent_term` lookups, and removes dead `registered/3`.
- **Closed `N3` and `N5` (`e1db165d`):** `Reduction` is O(n) with single-pass streamed builders for Google (Enumerable-compatible), xAI, Responses, and Anthropic.
- **Closed Item 6 (`f79dadbc`):** V2-18 remaining 3 status finish-reason mappers (Google Interactions, OpenAI Realtime, OpenAI Responses background) and 10 provider `API.Response` error readers centralized into `FinishReason` and `HTTPErrorMapping`.
- **Closed Item 7 (`V2-13D`, `af379419`):** Stream observer (`stream_observer/4`), WebSocket fixture capture (`record(:websocket, ...)`), and live billing capture header redaction (`test/support/billing/capture.ex:21`) centralized into `FixtureCapture`.

### Remaining intentional or deferred internal items (accepted per O1, O3, O5)

| Item | Current location / callers | What closure needs | Disposition |
| --- | --- | --- | --- |
| 1. Late builder selection | `StreamResponse.Materialization` | The plan selects the builder. Cached and manually constructed streams can still use `for_model/1`. | Resolved locally on 2026-12-11 |
| 2. V2-06 auth and routing | `RequestPlan` and provider request preparation | Keep authentication in the provider. Pass the selected protocol to the encoder and decoder. | Updated locally on 2026-12-11 |
| 3. `Reduction.builder_response/2` | `test/support/reduction_parity.ex:100`, `test/req_llm/provider/reduction_test.exs` | Test/parity helper only; remove only if stream path stops needing parity helper. | Deferred post-release (O1) |
| 4. Bedrock hand-written OpenAI decode and thin wrappers | `providers/amazon_bedrock/openai.ex`; thin `ObjectExtraction` wrappers in `defaults/response_decoder.ex`, `anthropic/{structured_output,adapter_helpers}.ex`, `zai/shared.ex` | Bedrock decode differs from shared OpenAI decode (H11); align behavior on `main` first. | Deferred / `main` (H11) |
| 5. V2-17 `flush_stream_state` in `StreamServer` | `lib/req_llm/stream_server.ex` (1,516 lines, including 414 lines of public docs/specs) | Keep strict ordering of protocol flush, enqueue, and provider flush. | Deferred post-release (O1) |
| 6. V2-14A reasoning advisories and V2-10 Context map reads | `lib/req_llm/provider/reasoning.ex`; non-struct-asserted `Map.get(context, :tools, ...)` reads | Separate internal refactor; keep plain-map `Context` compatibility (O5). | Deferred post-release (O1, O5) |

### Intentionally retained public or reachable surfaces (Class D)

- `@doc false` delegation heads kept by V2-16 on `Anthropic`, `OpenAI.ResponsesAPI` (including `StreamBody`), `Google.InteractionsAPI`, and `Azure` to preserve exported function parity.
- `StreamServer.start_http/6` and `start_in_process/5` low-level entry points.
- `ResponseBuilder.for_model/1`, `Provider.Defaults`, and all `ReqLLM.Provider` callbacks.
- `model_helpers.ex` reading `LLMDB.model(:anthropic, id)` for the public `anthropic_*` helpers.
- Internal accessors include `Operation.Descriptor.all/0`, `Operation.Descriptor.category/1` and `RequestPlan.wire_protocols/0`.

## 9. Release-candidate evidence and exit checklist (Gate G6)

### Collected verification evidence

Toolchain for `eac38279` offline gate: `Elixir 1.20.5` / `Erlang/OTP 29 [erts-17.1.1]`, locked `llm_db 2026.11.6`.

| Check | Result | Commit verified | Status for G6 |
| --- | --- | --- | --- |
| `mix format --check-formatted` | Passed | `eac38279` | Green |
| `mix compile --warnings-as-errors` | Passed | `eac38279` | Green |
| `mix test` | 7,176 passed, 68 excluded, 0 failed in 2 of 2 runs (136.1s, 134.3s) | `eac38279` | Green |
| `mix test test/coverage/ --include coverage` | 207 passed, 18 skipped, 0 failed (15 quarantined offline plus 3 pre-existing skipped; not live-verified) | `eac38279` | Green (quarantined) |
| `mix quality` | Format, `compile --warnings-as-errors`, `credo --strict` (15,054 mods/funs, 0 issues), `dialyzer` (0 errors); `.dialyzer_ignore.exs` unchanged | `eac38279` | Green |
| `MIX_ENV=prod mix compile --warnings-as-errors` | Passed | `eac38279` | Green |
| `mix docs -f html -f markdown` | Passed with **0 warnings** | `eac38279` | Green |
| `mix hex.build --unpack` | Passed: `req_llm 1.33.0`, 419 files, 0 test files, not published (deps: `telemetry ~> 1.0`, `llm_db >= 2026.11.4 and < 2028.0.0`, `zoi ~> 0.19.0 or ~> 0.20.0`) | `eac38279` | Green |
| Automated compiled parity (`56a74261` -> `eac38279`) | 350 compiled modules: 0 public export, callback, visibility, typespec, or struct changes | `eac38279` | Green |
| Independent code review | Full diff `56a74261..514ecf5e` (`B1` fixed), Stage 2 delta, and Wave 2 + `B2` (`41a82a26..eac38279`): **APPROVED** (0 blocking, 0 non-blocking) | `eac38279` | Green |
| Live provider APIs | Not run; no fixture recorded | N/A | Out of scope without live grant |
| GitHub CI (`.github/workflows/ci.yml`) | Not run (`release/v2` is local) | N/A | **Required** via draft PR (`ci.yml` does not run on branch push) |

### Scratch local LLMDB 2027 integration evidence

Ran in an isolated scratch clone against local `llmdb` 2027 (`05cbb82`, `zoi 0.20.0`) without modifying `release/v2` `mix.lock` (local integration evidence only; does not prove a published package version):

- `LLMDB_CHECKOUT=... mix test`: **7,139 passed, 64 excluded, 0 failed** (98.8s).
- `LLMDB_CHECKOUT=... mix test test/coverage/ --include coverage`: **170 passed, 14 skipped, 0 failed** (0.6s).

### Coverage replay quarantine breakdown (15 quarantined plus 3 pre-existing skipped = 18 skipped)

Zero coverage failures on `eac38279` come from quarantining unrecorded/retired tests offline when `ReqLLM.Test.Env.fixtures_mode() != :record`, not from recording new fixtures against live APIs. Release notes must describe these 15 tests as quarantined.

| Test module | Quarantined | Root cause | Current offline status (`eac38279`) |
| --- | --- | --- | --- |
| `ReqLLM.Coverage.OpenAI.LogprobsTest` | 2 | Missing fixtures for retired `openai/gpt_3_5_turbo` | Quarantined (`@moduletag skip:` when not recording, `24a15818`) |
| `ReqLLM.Coverage.Google.EmbeddingTest` | 3 | Missing fixtures for retired `google/text_embedding_004` | Quarantined via `ProviderTest.Embedding` `skip:` option (`24a15818`) |
| `ReqLLM.Coverage.Azure.StreamingStructuredOutputTest` | 6 | Missing fixtures (`gpt_4o`, retired `claude_3_5_sonnet_20241022`) | Quarantined (`@moduletag skip:` when not recording, `24a15818`) |
| `ReqLLM.Coverage.Google.ComprehensiveTest` | 1 | Missing fixture for retired `google/gemini_2_0_flash` `:context_append` | Only `:context_append` quarantined (`@tag skip:`, `24a15818`); other 8 tests still run and pass |
| `ReqLLM.Coverage.TelemetryLiveTest` | 3 | Offline test-code bugs (`SD6`) and no recorded `*-telemetry-{sync,stream}` fixtures | Code bugs fixed offline (`49e7d655`, including widened Google `:effective_effort` assertion) and quarantined (`@moduletag skip:`); remains unverified until a live recording run |

### Observable changes that are not public contract

- Exception stacktraces and `FunctionClauseError` text name the new internal modules.
- Logger `mfa` metadata on moved log calls names the internal modules.
- Some Req pipeline steps are remote captures of internal modules.
- `ReqLLM.FixtureCapture` (in `lib/`) resolves `ReqLLM.Test.VCR` and `ReqLLM.Test.ChunkCollector` at run time (matching the pre-V2 pattern already used by `streaming.ex`, `streaming/finch_client.ex`, `streaming/web_socket_client.ex`, and `mix/tasks/req_llm.billing.ex`; `MIX_ENV=prod` compile passes).

### G6 release-candidate exit checklist

- [x] Owner resolves open decisions **O1–O6** (resolved 2026-12-10; see Section 12).
- [x] `roadmap/llmdb-calver-2027` (`2df63c84`, including `H5` fix `f46564a2` and fixture migration `c3f1895f`) merged into `release/v2` (`0f492d4b`) and reconciled in `lib/req_llm/model_resolver.ex`, `lib/req_llm/providers/openai_codex.ex`, and `lib/req_llm/billing.ex`.
- [x] Stage 2 fixes (`B1`, `SD1`, `H13`, `H1`–`H3`, `SD6`, and retired-model coverage quarantine) and Wave 2 hardening (`N1`–`N5`, `RequestPlan` consolidation, `O4`, V2-18/V2-13D closures, `H13` live billing capture redaction, 0 ExDoc warnings, LLMDB 2027 test fixes, and `B2`) landed on `release/v2` (`eac38279`).
- [x] Full offline gate passes on `eac38279` (`Elixir 1.20.5` / `Erlang/OTP 29 [erts-17.1.1]`): `mix test` (7,176 passed ×2), `mix quality`, `MIX_ENV=prod mix compile --warnings-as-errors`, `mix docs -f html -f markdown` (**0 warnings**), `mix hex.build --unpack` (419 files, 0 test files), coverage replay (207 passed, 18 skipped, 0 failed), and isolated local `llmdb` 2027 integration run (7,139 passed / 0 failed; coverage 170 passed / 0 failed).
- [x] Independent full-diff, Stage 2 delta, Wave 2 + `B2` review, and automated compiled parity verification (`56a74261..eac38279`, 350 modules) completed: **APPROVED** (0 blocking, 0 non-blocking).
- [x] Set the package version to `2.0.0` in `mix.exs` as specified in **O2**.
- [x] Open [draft PR #1337](https://github.com/agentjido/req_llm/pull/1337).
- [ ] Pass `bash scripts/compat/run.sh api` against the V1.32.0 tag and verify the [behavior comparisons](../../scripts/compat/README.md).
- [ ] Pass `.github/workflows/ci.yml` on the final candidate.
- [ ] Owner reviews release notes (documenting preserved public contracts, internal architecture changes, quarantined coverage tests, residual risks, and classifying `991ea75d` as an internal V2 restoration rather than a V1 bug fix) and records final **G6** sign-off.

## 10. Defect register (`H1`–`H13` and matrix suspected defects)

These items are pre-existing V1 behaviors or housekeeping defects discovered during V2 work. Internal refactors must not silently change observable behavior; fixes belong on `main` and update the pinning contract tests. Run tagged contract pins with `mix test --only suspected_defect`.

**Verification provenance:** For the compatibility-matrix suspected-defect rows, only the model-input rows (in `H13`) and the buffered telemetry request-body row (`SD1`) were checked a second time by the lead. The other matrix rows come from Task reports and passing contract tests.

| ID | Area | Summary | Status | Destination | Protecting test / source |
| --- | --- | --- | --- | --- | --- |
| B1 | Telemetry (V2 regression) | `declaring_provider/3` used `Declarations.registered/3`, losing first-party reasoning contracts when a custom module registered under a first-party provider id. | **Fixed** (`995a697a`) | `release/v2` | `lib/req_llm/telemetry/reasoning.ex:648`, `test/req_llm/telemetry_reasoning_equality_test.exs` |
| B2 | RequestPlan (Wave 2 regression) | Direct-model declared-surface callers (`openai.ex`, `anthropic/request.ex`, `diagnostic.ex`) routed through Router-aware `RequestPlan.Input.resolve/4`, changing `operation: :unknown` errors and invoking `Router.resolve/2` on low-level callbacks. | **Fixed** (`eac38279`) | `release/v2` | `lib/req_llm/providers/openai.ex`, `lib/req_llm/providers/anthropic/request.ex`, `lib/req_llm/request_plan/diagnostic.ex`, `test/req_llm/request_plan/compatibility_test.exs` |
| H1 | Packaging | Declare `{:telemetry, "~> 1.0"}` explicitly in `mix.exs`. | **Fixed** (`e7573dcc`) | `release/v2` | `mix.exs` |
| H2 | Docs | Remove missing modules (`ReqLLM.Model.Metadata`, `ReqLLM.Metadata`, `ReqLLM.Capability`) from `mix.exs` doc groups. | **Fixed** (`e7573dcc`) | `release/v2` | `mix.exs` |
| H3 | Docs | Remove non-existent `ReqLLM.Provider.DSL` references in `AGENTS.md` (`17f3d345`) and `lib/req_llm/provider/defaults.ex:13` (`e7573dcc`). | **Fixed** (`17f3d345`, `e7573dcc`) | `release/v2` | `AGENTS.md`, `lib/req_llm/provider/defaults.ex` |
| H4 | Streaming | Only 20 of 36 files defining `attach_stream` call `Options.process`; investigate buffered vs streamed option parity. | Open | `main` | `lib/req_llm/providers/*` |
| H5 | Tests | Flaky `test/req_llm/embedding_test.exs:471` received async telemetry events from other tests. | **Fixed** (`f46564a2` via `0f492d4b`) | `release/v2` | `test/req_llm/embedding_test.exs:471` |
| H6 | Streaming | `Streaming.start_stream/4` accepts any `:operation` atom, crashing `StreamServer` with `KeyError :text_bytes` outside `:chat`/`:object`/`:image`. | Open | `main` | `telemetry.ex` / `streaming.ex` |
| H7 | Wrapper routing | `ResponseBuilder.for_model/1` disagrees with wire protocol on Azure Responses flat `"wire_protocol"`, Azure/Bedrock Anthropic, Bedrock InvokeModel/Converse, Vertex OpenAI-compat/Mistral, and Google Interactions. | Open | `main` | `wrapper_platform_contract_test.exs` |
| H8 | Wrapper Anthropic | Azure/Vertex `reasoning_effort: "none"` crashes (`nil + 201`), send raw `tool_choice: "auto"` instead of `%{"type" => "auto"}`; Vertex retains reasoning opts on non-reasoning models; Bedrock `:low` sends thinking budget > `max_tokens`. | Open | `main` | `wrapper_platform_contract_test.exs` (`@tag suspected_defect`) |
| H9 | Retry and errors | Buffered retries 408/429/500/502/503/504/529 vs streamed 429 only; streamed `Retry-After` mishandles HTTP dates and negatives; only streamed errors set `provider_code`/`kind`/`retryable`; `Step.Error` logs `"OpenAI error response"` for all providers. | Open | `main` | `retry_policy.ex`, `http_error_mapping.ex` |
| H10 | Usage | Buffered reads pricing from body while streamed reads `provider_meta` (misses Anthropic `service_tier`); buffered keeps builder `input_tokens`; stream ending before late usage chunk emits stop with `usage: nil`. | Open | `main` | `usage/pipeline.ex`, `stream_contract_test.exs` |
| H11 | Object and decode | Azure sends `json_schema` `response_format` but object extraction ignores JSON text (`nil`); ZAI takes first tool call of any name; Bedrock OpenAI decode maps `content_filter` to `:stop` and drops reasoning tokens/thinking text. | Open | `main` | `wrapper_platform_contract_test.exs` (`@tag suspected_defect`) |
| H12 | Codex and telemetry | **Confirmed** in V2-19C: Codex retry always waits 1000 ms (reads `options[:retry_count]` instead of `private[:req_retry_count]`). Buffered vs streamed telemetry differ in `usage` shape, `token_usage` order/`pricing` key, `response_summary.finish_reason`, `request_options.max_tokens`, and `finalize_message_metadata`. | Confirmed / Open | `main` | `telemetry_contract_test.exs` (`@tag suspected_defect`), `openai_codex.ex` |
| H13 | Privacy and edge cases | **All privacy redaction fixed:** billing capture (`e999401c`), `Transcript` 14-header redaction (`e999401c`), and live `test/support/billing/capture.ex:21` `buffered_started` raw-header redaction (`af379419`). **Non-privacy edge cases open for `main`:** failed (>=400)/cancelled streams never saved as fixtures; `ReqLLM.model/1` raises `KeyError` and `model!/1` raises `UndefinedFunctionError` on malformed inputs; `Availability` raises when `:azure` config is a map. | **Privacy fixed; non-privacy open** (`e999401c`, `af379419`) | `release/v2` + `main` | `fixture_capture.ex`, `test/support/{transcript,billing/capture}.ex`, `model_input_router_contract_test.exs` (`@tag suspected_defect`) |
| SD1 | Privacy (telemetry) | Buffered exception telemetry scrubbed `request_body` to `nil` when payload capture is off (`sanitize_telemetry_error/2`), while preserving raw mode and returned error structs. | **Fixed** (`b7eac61d`, `04f0a76c`) | `release/v2` | `telemetry.ex`, `telemetry_contract_test.exs`, `telemetry_path_equality_test.exs` |
| SD2 | Wrapper Azure | Azure Foundry Claude emits two `"model"` JSON keys (atom model id + string deployment). | Open | `main` | `wrapper_platform_contract_test.exs` (`@tag suspected_defect`) |
| SD3 | Wrapper Vertex | Vertex ignores `google_vertex:` namespace for `region` and credentials (flat/top-level work). | Open | `main` | `wrapper_platform_contract_test.exs` (`@tag suspected_defect`) |
| SD4 | Streams | Gemini ignores stream error events (`:incomplete` + `{:ok, response}`); Responses/Gemini tool-call `finish_reason` differs across projections; streamed response orders text before thinking; events after first terminal chunk survive only in same transport read. | Open | `main` | `stream_contract_test.exs` (table-driven; see `streams.md`) |
| SD5 | Value shapes | `Enumerable.slice/1` for `ReqLLM.Context` returns a 2-arity function (warns on `Enum.slice/3` and `Enum.at/2`). | Open | `main` | `value_shape_contract_test.exs` |
| SD6 | Coverage tests | `TelemetryLiveTest` `fixture_opts/2` pipes and reasoning model lookup fixed offline (`49e7d655`, Google assertion widened to accept `:effective_effort`), but skipped when `fixtures_mode() != :record` so unverified until a live recording run. | **Fixed offline, skipped in replay** (`49e7d655`) | `release/v2` | `test/coverage/telemetry_live_test.exs` |

*Minor provider oddities preserved verbatim during V2-16 splits (candidates for later `main` cleanup):* `google.ex` runs `reject_object_tools_before_gemini_3` twice on `:object`, documents `google_api_version` default `"v1"` while code uses `"v1beta"`, and `tool_result_call_id/1` has no catch-all; `anthropic.ex` sets `:req_llm_model` twice in `attach`, `prepare_request(:object)` raises `MatchError` on a bad model, and `default_max_tokens` ignores the model.

## 11. Risk register

| ID | Risk | Severity | Control / mitigation |
| --- | --- | --- | --- |
| R-Version | Version requirements that accept only ReqLLM 1.x exclude `2.0.0`. | Accepted in O2 | State the major version change and the preserved API in the release notes. |
| R-LLMDB | `mix.exs` permits `llm_db >= 2026.12.1 and < 2028.0.0`. The lockfile selects `2026.12.1`. | Low | Local scratch integration against `llmdb` 2027 (`05cbb82`) passed **7,139 / 0 failed** and coverage **170 / 0 failed** after Wave 2 test-pin fixes (`1ac5693b`, `4fb7dc05`); local evidence only — re-verify once published `llmdb` 2027 releases, and re-merge `origin/main` if `main` advances past `56a74261`. |
| R-CI | Branch pushes alone do not start CI on `release/v2`. | High | Check the exact PR head and its CI results before G6. |
| R-Verification | Intermediate gates G3–G5 were waived by owner instruction. | Mitigated | Independent full-diff (`56a74261..514ecf5e`), Stage 2 delta, Wave 2 + `B2` (`41a82a26..eac38279`), and automated compiled parity verification (350 modules) completed: **APPROVED** (0 blocking, 0 non-blocking). |
| R-Contract-Coverage | V2-01 contract suites focus on `:chat`. Non-chat operations (embedding, image, speech, transcription, rerank, OCR, video, compaction, evaluation), WebSocket/in-process transports, parallel tools, media parts, and cloud credential flows rely on smaller unit suites and coverage replay. | Medium | Track as explicit residual risk in release notes; expand contracts in post-release work. |
| R-Privacy | Default buffered telemetry (`SD1`), billing capture/transcripts (`H13`), and live `test/support/billing/capture.ex:21` raw-header writes are fixed (`b7eac61d`, `e999401c`, `af379419`). | Mitigated | Protected by contract tests (`telemetry_contract_test.exs`) and 14-header redaction tests (`fixture_capture_equality_test.exs`). |
| R-Fixture-Blindspots | Equality proofs cover only recorded fixtures; behaviors without fixtures (such as Vertex OpenAI-compatible and native Llama streaming) and the 15 quarantined coverage tests (including `SD6` `TelemetryLiveTest`) lack live verification. | Medium | Document explicitly in release notes; expand or re-record fixtures only when live recording is authorized. |
| R-Extension-Parity | Third-party providers may call `ReqLLM.Provider` / `Provider.Defaults` helpers or depend on callback details. | Medium | Public delegates preserved; survey known provider authors before any internal callback removal; `test/contracts/provider_extension_contract_test.exs` and `wrapper_platform_contract_test.exs` guard all steps. |
| R-Dual-Paths | Leaving 5 deferred internal items (plus 1 closed won't-do) can drift if not tracked cleanly. | Low | Bounded inventory in Section 8 (all `N1`–`N5` and 4 prior Class-C items closed in Wave 2); **O1** resolved to handle any remaining internal cleanups in focused post-release PRs. |

## 12. Owner decisions (`O1`–`O6` — resolved 2026-12-10)

The project owner resolved **O1–O6** on 2026-12-10 for the consolidation baseline. The current candidate still needs the release checks and final **G6** approval.

| ID | Decision | Resolution (2026-12-10) | Consequence |
| --- | --- | --- | --- |
| O1 | **V2 "Done" definition:** Accept remaining Class-C internal paths and partial steps as post-release minor work, or make them release-blocking? | **Accepted as post-release minor work** (Wave 2 subsequently closed 4 additional Class-C items and all `N1`–`N5`). | Ships the verified architecture cleanly without blocking on intentional/deferred internal items; zero public contract impact. |
| O2 | **Release version:** Ship as a `1.x` minor (`1.33.0`) or `2.0.0`? | **Set the candidate to `2.0.0`** by owner direction. The earlier offline gate on `eac38279` used `1.33.0`. | Keep the compatibility scope. Applications with a 1.x-only dependency requirement must update it to select `2.0.0`. |
| O3 | **V2-08 late ResponseBuilder selection:** May `MetadataHandle.await/2` add the resolved builder to its returned metadata map? | **No — closed as won't-do.** | Preserves the public map shape required by `guides/compatibility.md`; late `ResponseBuilder.for_model/1` is proven to select the identical builder. |
| O4 | **V2-19B plan-time `execution`:** May the 32 internal tests asserting `execution == nil` at plan time (and `request_plan.ex:158` doc) be updated? | **Initially deferred; completed in Wave 2A (`203060b7`).** | `RequestPlan` populates plan-time `execution` via `Adapter.plan_execution/1` with lazy wire protocol and response builder; internal tests updated cleanly. |
| O5 | **V2-10 plain-map `Context` input:** Keep compatibility for non-struct-asserted `Context` map reads (`Map.get(context, :tools, ...)`) left in `51924969`, or tighten later? | **Preserve current compatibility for V2.** | Avoids accidental breakage for callers passing plain maps as context; revisit post-release only with explicit contract tests. |
| O6 | **Pre-RC fixes, LLMDB merge, coverage quarantine, and independent review:** Which items land before G6? | **Completed locally on `release/v2` (`eac38279`):** merged `roadmap/llmdb-calver-2027` (including `H5`), completed Stage 2 fixes (`B1`, `SD1`, `H13`, `H1`–`H3`, `SD6`, 15 quarantined coverage tests), Wave 2 hardening (`N1`–`N5`, `RequestPlan` consolidation, `O4`, V2-18/V2-13D closures, `H13` live capture redaction, 0 ExDoc warnings, LLMDB 2027 test fixes), `B2`, and independent full-diff + compiled parity verification (**APPROVED**). | Closes all blocking, non-blocking, privacy, packaging, and ExDoc defects before G6; draft PR CI awaits push grant. |

## 13. Deferred scope and post-V2 candidates

These items are explicitly excluded from V2 and require a separate owner decision and scope:

- Other public changes from historical issue #830 (canonical events as raw stream, provider behavior replacement, rejecting flat `provider_options`, strict structured-output default).
- A new public provider extension contract, compile-time provider manifest, or Spark DSL (see [provider extension decision](../../guides/provider-extension-decision.md)).
- Opaque `Context` storage changes or provider/operation support reductions.
- Hiding internal modules from documentation.
- Moving the OpenTelemetry bridge, Kino widgets, or maintainer tools into separate packages.
- Serving thin providers solely from LLMDB data and removing their modules, or moving provider metadata patches from ReqLLM to LLMDB.
- Removing any further deprecated functions.

Additive post-V2 ecosystem integration ideas from ReqLLM consumers, Jido V3, and Tune remain unscheduled inbox candidates in [V2 ecosystem hardening ideas](../inbox/2026-11-15-v2-ecosystem-hardening-ideas.md).

## 14. Design sources and historical provenance

### Closed GitHub issue #830

[Issue #830](https://github.com/agentjido/req_llm/issues/830) (closed 2026-10-12) proposed five breaking V2 changes (removing bang streaming functions, canonical events as default raw stream, replacing `ReqLLM.Provider`, requiring namespaced provider options, strict structured-output default) and opaque `Context` storage, while rejecting a rewrite, `reqllm_next` port, tuple/map input removal, object helper removal, and an Elixir bump. The current release rule permits only the listed deprecated removals.

### `reqllm_next` prototype disposition

Reviewed source: [`mikehostetler/reqllm_next`](https://github.com/mikehostetler/reqllm_next) (experiment, branch `main`, 2026-04-03). No code was copied; prototype tests were not treated as proof.

| Prototype idea | Disposition | ReqLLM V2 application |
| --- | --- | --- |
| `ModelProfile -> ExecutionMode -> ExecutionPlan` | Adapt | The operation descriptor defines capabilities. The request plan holds the execution choices. |
| Deterministic execution stack | Adopt | Select host, provider module, wire protocol, transport, and response builder before execution. |
| Provider/protocol family slices | Adopt in small parts | Split large providers and moved measured differences into provider-owned modules; did not port directory tree. |
| Canonical output items | Adapt internally | `ReqLLM.Provider.Reduction` removes duplicate logic while projecting losslessly to `Response`, `StreamResponse`, `StreamChunk`, and `StreamEvent`. |
| Fixture replay and scenario checks | Adopt | Contract suites (`test/contracts/`) + recorded fixtures; live checks only when separately authorized. |
| Compiled extension manifest and Spark DSL | Defer | Reconsider only if [provider extension decision](../../guides/provider-extension-decision.md) criteria are met. |
| String and `%LLMDB.Model{}` inputs only | Reject | Preserved V1 tuple and plain-map model specs, normalized internally. |
| Defer Azure, Vertex, and Bedrock | Reject | Preserved full wrapper-platform support with contract coverage. |
| Spec Led / Beadwork workflow | Do not import | Kept V2 architecture work separate from workflow changes. |
| Elixir `~> 1.19` target | Do not import | Toolchain remains driven by ReqLLM ecosystem (`~> 1.15`). |

### Referenced documents

- [Compatibility policy](../../guides/compatibility.md)
- [V2 compatibility matrix](../reference/v2-compatibility-matrix/README.md) (6 contract reference pages linked by `test/contracts/`)
- The V1 migration audit is historical. See the V2-01F entry in the step ledger.
- [Provider extension decision](../../guides/provider-extension-decision.md)
- [V2 ecosystem hardening ideas](../inbox/2026-11-15-v2-ecosystem-hardening-ideas.md)

## 15. Branch model, roles, and resume procedure

### Branch and worktree model

```text
origin/main
  └─ release/v2                  integration branch (do not rebase)
       ├─ v2/<step>-<slug>       focused Task branch in its own worktree
       └─ ...
```

- `release/v2` starts at `origin/main` (`56a74261`) and is never rebased. Accepted Tasks land via focused commits, merges, or fast-forwards (single or small logical commit series per Task).
- Merge `origin/main` into `release/v2` before gates, before RC readiness, and before any Task touching files changed on `main`.
- Run at most three concurrent writer Tasks, and only when `git merge-tree` confirms non-overlapping write scopes.
- **Task-worktree setup and bootstrap:** In a new isolated Task worktree, run `git merge --ff-only release/v2` and `git branch -m v2/<step>-<slug>` (the rename can print a harmless config-lock error in sandboxed sessions). Then copy `deps/` and `_build/` from the primary checkout with `cp -Rc` while `mix.lock` matches; otherwise run `mix deps.get`. Do not set `LLMDB_CHECKOUT` unless a Task explicitly requires it.

### Roles

| Role | Responsibility |
| --- | --- |
| Project owner | Scope, grants, reserved decisions (O1–O6), gate acceptance, version, and release. |
| Lead / integrator | Task briefs, worktrees, diff inspection, gate verification, merges to `release/v2`, and keeping this plan current. |
| Design assignee | Steps introducing a new internal boundary or protocol reduction. |
| Bounded assignee | Pattern-following migrations, code moves, and contract tests from a matrix. |
| Independent verifier | Independent verdict at risk gates or pre-G6 full-diff review, given only the diff and criteria. |

### Resume procedure

1. Read this plan (`docs/plans/v2-plan.md`).
2. Run `git worktree list` and `git log --oneline origin/main..release/v2`.
3. Confirm ledger entries match commits on `release/v2` (commits are the authority).
4. Check Section 9 (G6 exit checklist) and Section 12 (resolved owner decisions O1–O6).
5. Run the Task gate on `release/v2` before starting any new work or preparing the release PR.

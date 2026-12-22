# ReqLLM 1.x request planning comparison

The 31 replay cases made **7,536 fewer production function calls before transport** in total, a 16.2% reduction. Most of the reduction came from OpenAI and Anthropic. Some other paths gained a few calls for shared helpers. The 70 architecture cases and their fixture reads stayed the same. No observed 1.x behavior difference remains in the checks below.

## Revisions and inputs

| Revision | Purpose |
|---|---|
| [7819e79](https://github.com/agentjido/req_llm/commit/7819e793838fd887669415c146481b2f3e2b38b2) | Published [M1.01 reference](main-7819e79.md). That report recorded 6,439 passing tests, 70 architecture cases, 127 JSON opens across 71 fixture files and 71,689 production code lines. |
| [eeceb735](https://github.com/agentjido/req_llm/commit/eeceb735d3c80f66f3fa2efb6186e63461093b3a) | Measured control before the planning changes. The only earlier changes to production code and the lock were [WebSocket cleanup](https://github.com/agentjido/req_llm/pull/1416) and the [Plug update](https://github.com/agentjido/req_llm/pull/1417). The newer tests, tracing safeguards and lifecycle checks were present on both sides. |
| [8942fcab](https://github.com/agentjido/req_llm/commit/8942fcabd16e6f581d7c592ea534be721ce95f3d) | Measured result after the planning changes. The first three result runs preceded the test isolation changes. The fourth used this exact source tree. |

All other results below are new measurements. The code under test and the replay harness were identical across the runs for each side. Both used the same dependencies, recordings and [31 case definitions](../README.md#inputs). The benchmark checked the same label, public function, model, provider, mode and fixture for each pair.

- The SHA-256 of `mix.lock` was `0ca16bce859dad114cd8862546b5f7683a2d0fff40cddbe521a4054be7eb94e7`.
- The frozen counter hash was `3aa0c65b78a417c9695aa65e48ab16d51355569a9a747492c38ee1e756d3467a`. It matches M1.01. [The counter manifest](../counters.exs) also counts the replacement functions.
- The benchmark used fixture replay with no external network access. The full test runs also used replay mode. The follow-up checks below cover calls that have no fixture. The recordings did not change.

### Relation to the first baseline

The historical check ran `compare.exs` against the published [original counts](main-7819e79.json), [ranges](main-7819e79-ranges.json) and [stream lifecycle data](main-7819e79-lifecycle.json). All three files have the same 31 inputs. In every case the control reproduced each named count and the production call total before transport. The earlier total was also 46,619.

The [published measurements](main-7819e79.md#later-measurements-at-7819e79) used a different lockfile, Elixir patch version and capture window. The old harness stopped counting 50 ms after the call. In the fourth control run, all 31 whole-request ranges overlapped the published ranges. For the 44 combinations of stream case and trigger, all 44 ranges outside delivery overlapped the old data. Inside delivery, 42 overlapped. The historical run also released every server, producer and handle. The timing and cost changes below use the new paired runs, which checked that each counted request had finished.

### Repeat the comparison

The fourth [control run](main-eeceb735.json) and [result run](main-8942fcab.json) contain the captured counts, lifecycle results and timings. The per-case tables below summarize all four pairs. Use the [offline setup](../README.md#run-it) on each revision with the locked dependencies. The measurements used fixture and billing replay with credential fallback disabled. Run these commands from the project root.

```sh
.agents/verify --seed 0
bench/planning/reference_metrics.sh
bench/planning/arch_fixture_reads.sh 7319
bench/planning/run.sh 20
```

The measurements used a container with only loopback in place of a nested network namespace. The container ran the same replay harness with its DNS logger. To compare the saved pair on the revision containing this report, run the following command.

```sh
MIX_ENV=dev mix run --no-start bench/planning/compare.exs \
  bench/planning/baselines/main-eeceb735.json \
  bench/planning/baselines/main-8942fcab.json
```

## Verification

The verification command ran `.agents/verify --seed 0` on both revisions with Elixir 1.20.5 and OTP 29.1.2. The contract rows are selections from the full suite.

| Check | Control | Result |
|---|---:|---:|
| Architecture cases passed | 70 | 70 |
| Expected rejections included above | 3 | 3 |
| Missing recordings | 0 | 0 |
| Public API tests passed | 1,134 | 1,134 |
| Provider extension tests passed | 48 | 80 |
| Host contract tests passed | 2 | 2 |
| Full suite passed | 6,716 | 6,842 |
| Excluded by the suite | 68 | 68 |
| Failures | 0 | 0 |
| Quality, compile with warnings as errors, required Plumbline checks | Pass | Pass |
| Test coverage | 83.01% | 83.14% |
| Documentation coverage | 76.2% | 76.6% |
| Spec coverage | 77.4% | 77.9% |

The sorted architecture case lists matched byte for byte. Each Linux run of `bench/planning/arch_fixture_reads.sh 7319` recorded the same 127 JSON opens with the same counts per path across 68 model recordings and three rejection files.

The 126 extra tests cover operation mapping, model inputs, option precedence, provider callbacks, routing, stream startup and the call tracer. The original contract selectors and fixtures stayed in place.

An additional full run of the control with seed 7319 had one failure. The image test changed the global receive timeout to 240 seconds while the Azure test checked the 120-second default. The image tests now run synchronously. The context tests that change the redaction setting also run synchronously and restore the original value. All 189 focused tests passed 25 consecutive runs. The revised full suite passed with both seeds.

An earlier local run caught a NEAR warning in a concurrent Moonshot test. Moonshot, UberLLM and Bedrock embedding tests now run synchronously when they check for absent warnings. A comparison across 235 tests also found four shared environment settings that were left changed. All four were restored after the fixes. The combined 368 focused tests passed 25 consecutive runs with the original assertions. Both revisions reported file length and documentation advisories. Test coverage stayed below the 90% advisory threshold. No quality threshold changed.

The documented API inventory matched across 1,712 entries. The comparison used module, kind, name, arity and deprecation markers from the compiled documentation for visible ReqLLM functions, macros, callbacks and types. The API and host tests also ran against the provider extension contract.

### Additional local comparisons

These probes prepared inputs offline with a placeholder key. They did not contact a service. The counts include matching rejections.

| Inputs | Observed result |
|---|---|
| 544 buffered calls across OpenAI and Anthropic, including direct provider calls and raw model structs | 538 prepared requests and six errors matched. |
| 768 raw models and operations with legacy IDs, explicit families, provider model IDs and alternate protocol metadata | 480 prepared requests and 288 errors matched. |
| 492 Finch and OpenAI WebSocket setups | 394 configurations and 98 errors matched. |
| 684 Anthropic translation and OpenAI pre-validation cases | Values, warnings and validation results matched. |

The buffered comparison included the URL, method, headers, request options, step names, encoded body, private data and telemetry. It omitted generated request IDs. For a generated structured output function it compared the module and the result on an empty map. The initial comparison exposed 16 direct OpenAI calls with a missing provider model ID. The public callback now retains the original enrichment step. The [regression tests](../../../test/req_llm/providers/openai_planned_object_request_test.exs) cover that boundary.

### Optional replay gaps

A separate check selected 15 integration tests in replay mode on both revisions. The same seven tests passed. They covered OpenAI and Anthropic tool IDs, a two-turn Google conversation and Google embeddings. The same eight tests failed at fixture lookup on both revisions. Those eight are outside the 70 architecture cases and the default offline selection.

- [OpenAI log probabilities](../../../test/coverage/openai/logprobs_test.exs) needs two GPT-3.5 Turbo recordings. The [fixture refresh](https://github.com/agentjido/req_llm/commit/39860dfe1cec69167bb3e5d13331f84b890837cc) removed the older files.
- [Azure structured streaming](../../../test/coverage/azure/streaming_structured_output_test.exs) needs four GPT-4o and two Claude 3.5 Sonnet recordings for mode selection, tool calls and truncation.

To repeat that selection, use fixture replay and run the following command.

```sh
mix test --seed 0 --only integration \
  test/coverage/cross_provider/tool_call_id_compat_integration_test.exs \
  test/coverage/google/comprehensive_test.exs test/coverage/google/embedding_test.exs \
  test/coverage/openai/logprobs_test.exs test/coverage/azure/streaming_structured_output_test.exs
```

A separate run combined the first three files with [OpenAI provider tests](../../../test/req_llm/providers/openai_test.exs) and Azure [structured output](../../../test/req_llm/providers/azure/structured_output_test.exs), [provider streaming](../../../test/req_llm/providers/azure/provider_streaming_test.exs) and [stream decoding](../../../test/req_llm/providers/azure/streaming_test.exs) tests. With `--include integration`, the same 206 tests passed on both revisions. These checks include the local log probability and mode selection rules. The eight provider replays still lack evidence. No recording was added or changed.

### Follow-up checks outside the measured revisions

The macOS runs printed 11 Erlang child process errors during streaming tests on each revision. In replay mode a request without a fixture name can still let Finch start a request. A separate run of 53 tests in a network-disabled container recorded request starts for external hostnames. All observed connection starts in that run were local. It used placeholder keys. The DNS recorder received only its control query.

The [test isolation change](https://github.com/agentjido/req_llm/pull/1421) checks the request builder directly for header and body validation. Where a task must run, a supervised loopback server supplies the response. The repeat of those 53 tests recorded 14 requests and 12 connection starts, all on loopback. A full run with a Finch listener then identified two more request starts for an external hostname. The Req stub in the generation tests did not intercept Finch. Those tests now read the full text and object streams from a loopback server. All 47 generation tests passed with four local requests and four local connection starts. All 108 focused tests passed 25 consecutive runs.

The full suite passed without the child process errors. An unloaded test module had also caused a warning during coverage collection on the measured result. Creating it in a temporary directory for that test removed the warning.

The extra Finch listener in a full test run exposed an independent [OpenTelemetry issue](https://github.com/agentjido/req_llm/pull/1422). A wildcard handler ID could prevent registration or remove another listener. The fix gives pattern-shaped IDs a private registry key and keeps the application ID for callbacks and span storage. This behavior change is outside the planning comparison. Three extra regression tests cover listener isolation, map IDs and registration keys.

With both fixes, the full network-disabled run passed 6,845 tests with 68 exclusions. The listener recorded only loopback hosts and the two reserved names used by the [local proxy tests](../../../test/req_llm/streaming/proxy_test.exs). The DNS recorder saw only its control query. The list of 1,712 public API entries was unchanged.

A separate local check of the eight missing scenarios supplied simulated replies through a loopback server in place of fixture lookup. It kept the scenario assertions and compared the request method, path, query and JSON body. Six requests passed on both measured revisions. The Azure GPT-4o cases used the Responses route and a structured output tool, including the case named for JSON schema. Only the strict option set the tool's strict flag.

On both measured revisions the two Azure Claude cases failed before transport. When no extra model fields were present, cleanup of the reasoning options added `additional_model_request_fields: nil`. The second validation during stream setup required a map. The [hosted Claude fix](https://github.com/agentjido/req_llm/pull/1423) leaves absent fields out. The [option tests](../../../test/req_llm/providers/claude_platform_reasoning_test.exs) and [Azure stream test](../../../test/req_llm/providers/azure/structured_output_test.exs) check this behavior. With that fix all eight simulated cases passed. The other six requests stayed the same. This check does not establish what the live services would return.

The full offline suite on the hosted Claude change passed 6,847 tests with 68 exclusions. The 2,488 additional comparisons and 1,712 API entries still matched the control. One further run of the planning harness on this source tree recorded **39,075** production calls before transport. The Azure Claude text stream went from 824 to 818 calls. The object stream went from 1,912 to 1,910. Cleanup can now skip work when request fields are absent. The other 29 totals, all named counts before transport and all 127 fixture reads matched the measured result. The tables below keep these later changes separate from the planning refactor.

## What changed

The comparison covers [M1](https://github.com/agentjido/req_llm/issues/1365) on the 1.x line. The planner carries the selected model, provider module, operation, ordered options, API surface and transport. The runtime prepares and sends the request. Providers still select credentials, build headers and payloads, change the request and decode responses.

| Area | Decision and compatibility check |
|---|---|
| [Model and Router](../../../test/req_llm/model_resolution_test.exs) | `ModelResolution` accepts strings, tuples, maps and structs. It resolves a Router after the prompt is available. The Router tests check per-call isolation. The model tests cover off-catalog routes and missing metadata. |
| [Operations](../../../test/req_llm/operation_matrix_test.exs) | `OperationDefinition` maps 14 execution atoms to categories, schema families and dispatch rules. The operation matrix covers eligibility, unsupported inputs, gateway fallback and scenario IDs. The text category includes chat, objects and compaction. The video category includes four execution operations. |
| [Options](../../../test/req_llm/provider/options/precedence_characterization_test.exs) | `Provider.Options.Precedence` merges caller values over defaults and normalizes provider keys and the stream alias. The precedence and repeat tests cover collisions, warnings, strict policy, headers and custom Req options. |
| [Buffered chat and objects](../../../test/req_llm/providers/openai_planned_object_request_test.exs) | For `:chat` and `:object`, OpenAI Chat, OpenAI Responses and Anthropic Messages confirm the selected surface after enrichment. The provider tests compare requests and direct 1.x callbacks. They include both structured output modes, custom providers, model changes, tools and failures. Google and external modules keep their callbacks. |
| [Streamed chat and objects](../../../test/req_llm/request_plan/execution_reuse_test.exs) | The runtime keeps the selected transport. Object preparation can supply a new context and options. The compiled schema reaches the provider. Local tests cover Finch, WebSockets, in-process providers, Azure and Bedrock, cancellation, timeout, terminal errors and HTTP fallback. |
| [Embeddings and rerank](../../../test/req_llm/request_plan/provider_reuse_test.exs) | Single and batch inputs share preparation for `:embedding` and keep separate dimension checks. The `:rerank` operation keeps the selected provider across batches. Tests cover multimodal input, invalid input, dimensions, usage, ordering, scores and gateway dispatch. |
| [Evaluation](../../../test/req_llm/evaluation_execution_test.exs) | The `:evaluate` operation first checks state, questions, options and protocol. It adds answer validation to the prepared request. Its deadline still starts after preparation. Tests cover question counts, output validation and unsupported operations. |
| [Media](../../../test/req_llm/ocr_execution_test.exs) | The `:image` operation retains buffered and streaming paths. The `:speech` operation keeps the output format. The `:transcription` operation resolves the audio before dispatch and supports the gateway. The `:ocr` operation reuses the selected provider. Replay and local tests cover multipart fields, content, headers, malformed input and provider errors. |
| [Video](../../../test/req_llm/video_test.exs) | The planner distinguishes `:video`, `:video_query`, `:video_upload` and `:video_retrieve`. Uploads share the submission deadline. Waiting prepares the query once and starts a fresh request budget for each poll. The tests cover ordered uploads, failures, timeouts and terminal states without a second submission. |
| [Compaction](../../../test/req_llm/compaction_execution_test.exs) | The `:compact` operation passes the original context and continuation options to the provider. Replay checks the returned context, usage and continuation data. |
| [Diagnostics](../../../test/req_llm/plan_side_effects_test.exs) | `ReqLLM.plan/3` shares route and precedence rules for supported OpenAI and Anthropic chat and object inputs. The parity and side-effect tests check explicit and inferred metadata, redaction, warnings, catalog-only models and disabled operations. They detect credential, fixture and transport access. |

### Decisions that stay separate

The diagnostic reports a route template. It cannot know a later provider URL change, gateway fallback or WebSocket fallback. Provider defaults, tuple warnings and error redaction can differ between the diagnostic and an executing callback. The tests in [plan_execution_parity_test.exs](../../../test/req_llm/plan_execution_parity_test.exs) record those existing limits. A runtime constructor can carry a custom stream operation. Public diagnostics accept only chat and objects.

The [contributor guide](../../../CONTRIBUTING.md#request-planning) identifies the owner of each rule. The public provider macros, optional callbacks and deprecated APIs remain available. External providers can replace a built-in module without receiving its internal plan.

## Repeated work

The rows refer to the [M1.02 inventory](https://github.com/agentjido/req_llm/issues/1367). The [model](../../../test/req_llm/model_repeat_characterization_test.exs), [option](../../../test/req_llm/provider/options/repeat_characterization_test.exs) and [deadline](../../../test/req_llm/operation_deadline_boundaries_test.exs) tests check the remaining boundaries.

| Item | Result and reason for remaining calls |
|---|---|
| R1 | Anthropic checks adaptive thinking once per translation and reuses it for effort, sampling and warnings. Independent callbacks and hosting providers can consult the current catalog. There is no cross-call cache. |
| R2 | Confirmation reuses a stable explicit or inferred surface and its warning. A changed protocol or API model ID requires a new decision. OpenAI checks a shared Responses requirement once. Direct translation and stream decoding still accept a model without a plan and retain their own validation. |
| R3 | Planned object preparation shares the enriched model. OpenAI reuses it at attachment when the family is present. A direct callback, an external model or a Router result can lack an ID, family or pricing metadata. Direct callbacks and diagnostic model enrichment keep these checks. |
| R4 | A missing environment key callback no longer causes a second registry read. The key helper checks the current registration on each invocation. Plan confirmation checks for a replacement module. The provider still controls authentication. |
| R5 | Embedding, rerank, OCR and video retain the provider selected during validation. Traced test providers check one lookup. Video polls reuse the prepared query. |
| R6 | Object streams update the original plan with prepared options. The provider can change the schema, context and tool options, so stream translation still runs on that input. A retry can reuse the prepared request. |
| R7 | Bedrock reads credential options through the same precedence rules. It then processes the request after removal of the top-level credentials. Separate inputs and warning policies require both steps. |
| R8 | The stream deadline supplies the timeout value to the stream server. The whole-call timeout is read once per stream. |

## Request cost

Four invocations per tree used Linux, Elixir 1.20.4, OTP 29, six schedulers, two warmups and 20 timed runs per case on the same host. Each invocation ran in its own network-disabled container with loopback only. The DNS recorder saw its control query and no other queries. Each counted pass drained previous work and waited for the captured processes to exit.

Each row sums one observation per case. Before transport, all four invocations and both passes per invocation agreed on every case and group. The last two columns split whole-request counts from the last agreeing pass into members of the original counter list and their registered replacements.

| Group | Before transport, control | Before transport, result | Whole, control | Whole, result (original + replacements) |
|---|---:|---:|---:|---:|
| Model resolution | 468 | 377 | 476 | 312 + 73 |
| Provider selection | 194 | 185 | 230 | 221 + 0 |
| Option translation | 333 | 339 | 333 | 264 + 75 |
| Route selection | 133 | 114 | 203 | 170 + 14 |
| Deadline | 69 | 58 | 93 | 82 + 0 |
| Preparation | 96 | 113 | 96 | 64 + 49 |
| All named calls | 1,293 | 1,186 | 1,431 | 1,113 + 211 |
| All production calls before transport | 46,619 | 39,083 | See ranges below | See ranges below |

### Why counts changed

- **Models.** Calls to `LLMDB.Enrich.enrich_model` and `LLMDB.Model.new` each fell by 32. Calls to `LLMDB.model` fell by 31. Tuple default processing with warnings fell from 45 to 31. The harness counts 73 calls to the extracted resolver, including calls through the public entry point. That entry point fell from 105 calls to 50.
- **Providers.** Registration reads fell from 95 to 92. Rerank has four fewer selection calls and each embedding case has two fewer. The shared generation path now calls the three-argument adapter directly. Buffered generation avoids an arity wrapper. Each stream adds an adapter call around the same dispatch.
- **Options.** The new flat option helpers replace 53 raising calls and 22 non-raising calls. Six calls still pass through the public wrapper. The measured provider callbacks remained at 32 translations and 22 pre-validations.
- **Routes.** Four object streams reuse the first plan. Fourteen internal confirmations replace 14 builds. OpenAI surface calls fell by nine and Responses model checks fell by six. Confirmation still checks the prepared options, registry and model identity.
- **Deadlines.** Each of the 11 streams saves one timeout read.
- **Preparation.** The adapter now checks 24 preparation calls and 11 Finch attachments for a planned path. Fifteen preparations and six attachments still delegate to the original adapter functions. Four object calls avoid the nested public chat preparation. This accounts for the 17 extra named calls.

Counting all production functions includes small adapter and resolver functions. The reduction is concentrated in the OpenAI and Anthropic paths. The per-case table retains increases, including the small increases for Google, embeddings and reranking. These are local function calls. The measurements say nothing about provider fees or network latency.

### Timing and calls by case

The changes to provider preparation and attachment moved internal timing boundaries. The comparison therefore uses only the two spans permitted by [the benchmark](../README.md#timing). Time before transport includes traced preparation and stream setup. End-to-end time uses untraced fixture replay, including decoding and consumption. Each case shows the median of its four run medians, rounded to the nearest microsecond. Differences in tracing, system load and scheduling limit the precision. The two columns are independent measurements.

Across the 31 cases, the median time before transport went from 1,714 to 1,249 µs. The median end-to-end time went from 1,706 to 1,440 µs. The range of the four invocation medians was 1,511–2,198 µs before transport for the control and 1,188–1,327 µs for the result. End-to-end medians ranged from 1,660 to 1,876 µs for the control and 1,399 to 1,525 µs for the result.

Fourteen cases made fewer calls before transport. Seventeen made between 7 and 18 more. The largest reduction was 1,525 calls for Anthropic object streaming.

Arrows run from control to result. Signed values are the changes in named calls before transport. Production calls include all measured functions from ReqLLM and LLMDB before transport.

| Case | Production calls | Model | Provider | Options | Route | Deadline | Prep | Pre-transport µs | End-to-end µs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `openai_responses_basic` | 1115 → 654 | -9 | -1 | 0 | -1 | 0 | 0 | 3043 → 1249 | 1558 → 1440 |
| `openai_responses_streaming` | 938 → 782 | -3 | +1 | 0 | -1 | -1 | 0 | 3092 → 2266 | 2406 → 1996 |
| `openai_responses_tool_multi` | 1139 → 672 | -9 | -1 | 0 | -1 | 0 | 0 | 2814 → 1669 | 2330 → 1581 |
| `openai_responses_object_basic` | 1401 → 729 | -12 | -1 | +1 | -1 | 0 | -1 | 3080 → 1779 | 2466 → 1606 |
| `openai_responses_object_streaming` | 2521 → 1497 | -15 | +1 | +1 | -4 | -1 | -1 | 6482 → 5595 | 4337 → 1986 |
| `openai_chat_basic` | 1008 → 634 | -9 | -1 | 0 | -5 | 0 | 0 | 1800 → 1376 | 1499 → 1021 |
| `openai_chat_streaming` | 875 → 742 | -3 | +1 | 0 | -3 | -1 | 0 | 1714 → 2682 | 1883 → 1570 |
| `anthropic_messages_basic` | 1317 → 726 | -10 | -1 | 0 | 0 | 0 | 0 | 1736 → 786 | 1706 → 708 |
| `anthropic_messages_streaming` | 1439 → 983 | -7 | +1 | 0 | 0 | -1 | 0 | 2012 → 1770 | 2702 → 2098 |
| `anthropic_messages_tool_multi` | 1323 → 726 | -10 | -1 | 0 | 0 | 0 | 0 | 1543 → 946 | 1582 → 1434 |
| `anthropic_messages_object_basic` | 1630 → 838 | -13 | -1 | +1 | 0 | 0 | -1 | 2366 → 1136 | 1386 → 1430 |
| `anthropic_messages_object_streaming` | 3218 → 1693 | -20 | +1 | +1 | -1 | -1 | -1 | 3516 → 2956 | 4254 → 3074 |
| `google_basic` | 1264 → 1276 | +2 | -1 | 0 | 0 | 0 | +1 | 1158 → 876 | 1350 → 1046 |
| `google_streaming` | 1362 → 1374 | 0 | +1 | 0 | 0 | -1 | +1 | 1500 → 1156 | 1724 → 1130 |
| `google_tool_multi` | 1264 → 1276 | +2 | -1 | 0 | 0 | 0 | +1 | 1292 → 1016 | 1506 → 870 |
| `google_object_basic` | 1395 → 1407 | +2 | -1 | 0 | 0 | 0 | +1 | 1279 → 820 | 1430 → 894 |
| `google_object_streaming` | 2568 → 2586 | +2 | +1 | 0 | -1 | -1 | +2 | 2996 → 2037 | 2148 → 1812 |
| `azure_anthropic_streaming` | 1037 → 824 | -3 | +1 | 0 | 0 | -1 | +1 | 1869 → 2136 | 2530 → 2211 |
| `azure_anthropic_object_streaming` | 2196 → 1912 | -1 | +1 | +1 | -1 | -1 | +2 | 2464 → 3202 | 2058 → 1629 |
| `bedrock_cohere_basic` | 881 → 896 | +2 | -1 | 0 | 0 | 0 | +1 | 778 → 960 | 779 → 920 |
| `bedrock_cohere_streaming` | 756 → 771 | 0 | +1 | 0 | 0 | -1 | +1 | 1434 → 1474 | 1328 → 1396 |
| `llmapi_basic` | 632 → 644 | +2 | -1 | 0 | 0 | 0 | +1 | 1044 → 920 | 754 → 794 |
| `llmapi_streaming` | 484 → 497 | 0 | +1 | 0 | 0 | -1 | +1 | 930 → 1030 | 923 → 962 |
| `embed_single` | 6022 → 6037 | +3 | -2 | 0 | 0 | 0 | +1 | 1904 → 2176 | 2541 → 2036 |
| `embed_batch` | 6039 → 6054 | +3 | -2 | 0 | 0 | 0 | +1 | 2221 → 1890 | 2880 → 2781 |
| `evaluate_openai` | 681 → 689 | +3 | 0 | 0 | 0 | 0 | +1 | 1258 → 1442 | 1246 → 1534 |
| `evaluate_google` | 474 → 482 | +2 | 0 | +1 | 0 | 0 | +1 | 588 → 657 | 718 → 551 |
| `transcribe_openrouter` | 269 → 276 | +2 | 0 | 0 | 0 | 0 | +1 | 560 → 426 | 1732 → 1852 |
| `speak_elevenlabs` | 285 → 293 | +2 | 0 | 0 | 0 | 0 | +1 | 342 → 382 | 1058 → 822 |
| `image_xai` | 576 → 593 | +3 | 0 | 0 | 0 | 0 | +1 | 726 → 869 | 2467 → 2010 |
| `rerank_cohere` | 510 → 520 | +3 | -4 | 0 | 0 | 0 | +1 | 417 → 671 | 332 → 503 |

### Timing follow-up

Three buffered cases had end-to-end medians more than 10% above the control in the first comparison. The first follow-up repeated these cases on the same host. It used six pairs with 20 warm-ups and 60 timed samples per case per revision. The control ran first in odd pairs. The result ran first in even pairs. The counts before transport and for each whole request matched the original observations in all 12 invocations. These extra runs are separate from the main tables. To repeat one run in each checkout, use the following command.

```sh
PLAN_WARMUP=20 PLAN_CASES=bedrock_cohere_basic,evaluate_openai,rerank_cohere bench/planning/run.sh 60
```

The timing columns show the median of the six end-to-end medians and the range of those medians, in microseconds.

| Case | Control | Result | Pairs with a higher result median |
|---|---:|---:|---:|
| `bedrock_cohere_basic` | 431.5 (384–770) | 524.5 (343–688) | 5 of 6 |
| `evaluate_openai` | 910.5 (783–1202) | 1127.5 (937–1682) | 5 of 6 |
| `rerank_cohere` | 533 (446–590) | 453.5 (279–569) | 2 of 6 |

A second check used only untraced replay after argument capture. It used the same three inputs and two revisions in 12 alternating pairs. Each case ran 40 warm-ups and 500 timed calls per invocation. The 36,000 calls returned success. The last column reports caller process reductions, a BEAM measure of scheduled work. It excludes work in other processes. The table shows the median of the 12 run medians, rounded to whole units.

| Case | End-to-end, µs | Pairs with a higher result median | Caller reductions |
|---|---:|---:|---:|
| `bedrock_cohere_basic` | 414 → 391 | 1 of 12 | 114,396 → 99,294 |
| `evaluate_openai` | 884 → 889 | 5 of 12 | 234,135 → 234,131 |
| `rerank_cohere` | 226 → 230 | 6 of 12 | 43,202 → 42,706 |

This last check used a local copy of the harness. It called the existing `capture_args/1` and `run/3` helpers. For each buffered call, it timed `run/3` with `:timer.tc/1` and read `Process.info(self(), :reductions)` before and after the timer. It ran no trace passes between warm-up and measurement.

The longer check did not reproduce the large increases from the shorter samples. Its end-to-end median fell by about 6% for Bedrock Cohere. It rose by about 0.5% for OpenAI evaluation and 2% for Cohere rerank. The caller used fewer reductions for Bedrock Cohere and rerank. OpenAI evaluation changed by less than 0.1% on this measure. These observations give no stable estimate of a change in elapsed time for an individual production request.

### Stream release

Each of the 11 streamed cases ran 20 timing checks and three counted checks per trigger in each of four invocations. That gives 1,012 checks per trigger on each revision. All servers, producers and metadata handles closed. When the owner returned normally, the metadata handle stayed available until explicit close in all 1,012 checks per revision. The handle time for this trigger includes the close call.

The median columns summarize the 44 case and invocation medians per trigger. The longest columns show the maximum observation. Each cell runs from control to result. The replay producer can finish before the consumer stops.

| Trigger | Median transport release, µs | Median handle release, µs | Longest transport release, µs | Longest handle release, µs |
|---|---:|---:|---:|---:|
| `cancel` | 34.0 → 28.0 | 34.0 → 28.5 | 369 → 130 | 370 → 130 |
| `early_exit` | 47.0 → 34.5 | 47.0 → 34.5 | 274 → 483 | 274 → 483 |
| `owner_kill` | 28.5 → 21.0 | 28.5 → 21.5 | 175 → 127 | 176 → 129 |
| `owner_return` | 22.0 → 17.0 | 35.0 → 27.0 | 639 → 103 | 693 → 178 |

### Whole-request ranges

The table includes all counted passes from the eight benchmark invocations. Delivery counts calls into `ReqLLM.StreamServer`. Other calls include response assembly and metadata work. Ranges for individual columns need not reach their extremes in the same pass.

The fourth control invocation showed a one-call difference outside delivery in OpenAI Responses and Anthropic text. Both had stable named counts. The comparison tool flagged variation in Azure Anthropic text in two result invocations. The whole-request model count needed three and four passes to reach two consecutive matches. The other-call totals also varied in Anthropic text and Azure Anthropic objects, with the same named counts. All passes completed. None of the variation affected the counts before transport.

A separate diagnostic trace recorded per-function counts over 50 passes per case for the three affected cases on both revisions. These extra passes are outside the table.

- For Azure Anthropic text, the control ran `StreamServer.finalize_stream/1` one, two or three times. Two finalizations accounted for 208 fewer other calls than three, and one accounted for 494 fewer. The result trace also showed one and three finalizations with the same difference of 494. The extra work includes another pass over content and construction of the model for the wrapper.
- For Anthropic text, one control pass finalized once instead of twice and made 160 fewer other calls. This matches the size of the difference in the result benchmark.
- The trace also showed a one-call difference when [the metadata handle](../../../lib/req_llm/stream_response/metadata_handle.ex) had a waiting consumer to notify. The Azure object benchmark also had a one-call difference with stable named counts. None of the 50 additional passes per revision for that case reproduced it.

These observations agree with the [earlier record of scheduling effects](../README.md#completeness-is-not-repeatability). The stream finalization and metadata delivery code did not change in M1. Read the whole-request ranges as observations for these passes only.

| Case | All calls | Stream delivery | Other calls |
|---|---:|---:|---:|
| `openai_responses_basic` | 5256 → 4795 | 0 → 0 | 5256 → 4795 |
| `openai_responses_streaming` | 5692–5724 → 5562–5569 | 592–623 → 617–624 | 5100–5101 → 4945 |
| `openai_responses_tool_multi` | 5538 → 5071 | 0 → 0 | 5538 → 5071 |
| `openai_responses_object_basic` | 5753 → 5081 | 0 → 0 | 5753 → 5081 |
| `openai_responses_object_streaming` | 7829 → 6805 | 739 → 738 | 7090 → 6067 |
| `openai_chat_basic` | 3297 → 2923 | 0 → 0 | 3297 → 2923 |
| `openai_chat_streaming` | 5558–5561 → 5393–5430 | 940–943 → 907–944 | 4618 → 4486 |
| `anthropic_messages_basic` | 3397 → 2806 | 0 → 0 | 3397 → 2806 |
| `anthropic_messages_streaming` | 11532–11581 → 10905–11126 | 3379–3427 → 3367–3428 | 8153–8154 → 7538–7698 |
| `anthropic_messages_tool_multi` | 3631 → 3034 | 0 → 0 | 3631 → 3034 |
| `anthropic_messages_object_basic` | 3812 → 3020 | 0 → 0 | 3812 → 3020 |
| `anthropic_messages_object_streaming` | 11330–11348 → 9810–9823 | 2426–2444 → 2430–2443 | 8904 → 7380 |
| `google_basic` | 3208 → 3220 | 0 → 0 | 3208 → 3220 |
| `google_streaming` | 6564 → 6576 | 336 → 335 | 6228 → 6241 |
| `google_tool_multi` | 3342 → 3354 | 0 → 0 | 3342 → 3354 |
| `google_object_basic` | 3358 → 3370 | 0 → 0 | 3358 → 3370 |
| `google_object_streaming` | 6377 → 6395 | 311 → 310 | 6066 → 6085 |
| `azure_anthropic_streaming` | 13587–13592 → 12769–13380 | 3921–3926 → 3809–3925 | 9666 → 8960–9455 |
| `azure_anthropic_object_streaming` | 7406–7424 → 7140–7141 | 627–645 → 644 | 6779 → 6496–6497 |
| `bedrock_cohere_basic` | 1477 → 1492 | 0 → 0 | 1477 → 1492 |
| `bedrock_cohere_streaming` | 3353 → 3368 | 871 → 870 | 2482 → 2498 |
| `llmapi_basic` | 2011 → 2023 | 0 → 0 | 2011 → 2023 |
| `llmapi_streaming` | 3362 → 3375 | 608 → 607 | 2754 → 2768 |
| `embed_single` | 8787 → 8803 | 0 → 0 | 8787 → 8803 |
| `embed_batch` | 8813 → 8829 | 0 → 0 | 8813 → 8829 |
| `evaluate_openai` | 3675 → 3683 | 0 → 0 | 3675 → 3683 |
| `evaluate_google` | 1944 → 1952 | 0 → 0 | 1944 → 1952 |
| `transcribe_openrouter` | 407 → 414 | 0 → 0 | 407 → 414 |
| `speak_elevenlabs` | 392 → 400 | 0 → 0 | 392 → 400 |
| `image_xai` | 4101 → 4118 | 0 → 0 | 4101 → 4118 |
| `rerank_cohere` | 1183 → 1193 | 0 → 0 | 1183 → 1193 |

## Production size and dependency graph

Both revisions ran `bench/planning/reference_metrics.sh` with Elixir 1.20.5 and OTP 29 in the development environment. The totals cover all tracked production modules under `lib/` at the two measured revisions. They exclude later work on test isolation, OpenTelemetry, hosted Claude options and documentation. The script's narrower planning selection omits some new modules, including the operation definitions and model resolver.

| Measure | Control | Result |
|---|---:|---:|
| Files | 276 | 280 |
| Modules | 312 | 316 |
| Lines | 102,094 | 102,503 |
| Code lines | 71,696 | 71,898 |
| Definition lines | 9,758 | 9,813 |
| Compile edges | 100 | 104 |
| Export edges | 295 | 295 |
| Runtime edges | 1,165 | 1,158 |
| Total edges | 1,560 | 1,557 |
| Compile-connected edges | 51 | 51 |
| Compile-connected cycles | 0 | 0 |
| Cycles across all edges | 4 | 4 |

The four added files contain the model resolver, operation definitions, schema selection and option precedence. The common paths and retained 1.x callback entry points added a net **202 code lines** (0.28%). The largest cycle across all edge types grew from 112 to 115 files. It includes export edges. The compile-connected graph remains acyclic.

### New modules

The fixed planning selection in `reference_metrics.sh` went from 2,470 to 2,543 code lines. It includes the last row below. The table uses the same line count rule for all four added files. The development graph shows which modules depend on them.

| Module under `ReqLLM` | Lines | Code lines | Definitions | Use |
|---|---:|---:|---:|---|
| [ModelResolution](../../../lib/req_llm/model_resolution.ex) | 628 | 478 | 65 | The public API, generation and the planner resolve inputs at runtime. |
| [OperationDefinition](../../../lib/req_llm/operation_definition.ex) | 156 | 113 | 7 | Four modules read the table at compile time. Input and option processing also look up rules at runtime. |
| [OperationDefinition.Schemas](../../../lib/req_llm/operation_definition/schemas.ex) | 21 | 14 | 10 | Input and option processing fetch the selected operation schema at runtime. |
| [Provider.Options.Precedence](../../../lib/req_llm/provider/options/precedence.ex) | 137 | 85 | 9 | Callers merge defaults and normalize provider options at runtime. |

All four new compile edges point to `OperationDefinition`. The module attributes in `ModelInput`, `ModelOperation`, `Provider.Adapter` and `RequestPlan` read the tuple option list, categories, dispatch list and operation list respectively. No compile edge was removed. The four files contain 690 code lines. The other production files lost a net 488 code lines.

Plumbline reported 17 files over its 1,500-line advisory limit on the control and 16 on the result. Moving model resolution out of `lib/req_llm.ex` brought that file below the limit. No new file crossed the limit. Among the files still above it, Bedrock lost eight lines, Anthropic gained 17 and StreamServer gained nine.

## Scope and closure

The [frozen sample](../README.md#inputs) does not measure every operation. In particular it gives no timing result for video, OCR, compaction, image streaming, WebSocket or in-process streams. The offline tests cover those paths separately. Fixture replay cannot measure remote request timing or all possible interleavings during transfer.

### Supporting changes

Some pull requests merged into a parent branch before the parent reached `main`. The table includes the individual changes and the integration work.

| Issue | Area | Pull requests |
|---|---|---|
| [#1368](https://github.com/agentjido/req_llm/issues/1368) | Model resolution | [#1394](https://github.com/agentjido/req_llm/pull/1394) |
| [#1369](https://github.com/agentjido/req_llm/issues/1369) | Operation definitions and eligibility | [#1386](https://github.com/agentjido/req_llm/pull/1386) |
| [#1370](https://github.com/agentjido/req_llm/issues/1370) | Option precedence and translation | [#1397](https://github.com/agentjido/req_llm/pull/1397), [#1405](https://github.com/agentjido/req_llm/pull/1405), [#1394](https://github.com/agentjido/req_llm/pull/1394), [#1420](https://github.com/agentjido/req_llm/pull/1420) |
| [#1371](https://github.com/agentjido/req_llm/issues/1371) | Plan construction and provider selection | [#1396](https://github.com/agentjido/req_llm/pull/1396), [#1398](https://github.com/agentjido/req_llm/pull/1398), [#1418](https://github.com/agentjido/req_llm/pull/1418), [#1420](https://github.com/agentjido/req_llm/pull/1420) |
| [#1372](https://github.com/agentjido/req_llm/issues/1372) | Buffered chat and objects | [#1396](https://github.com/agentjido/req_llm/pull/1396), [#1398](https://github.com/agentjido/req_llm/pull/1398), [#1401](https://github.com/agentjido/req_llm/pull/1401), [#1402](https://github.com/agentjido/req_llm/pull/1402), [#1420](https://github.com/agentjido/req_llm/pull/1420) |
| [#1373](https://github.com/agentjido/req_llm/issues/1373) | Streamed chat and objects | [#1400](https://github.com/agentjido/req_llm/pull/1400), [#1403](https://github.com/agentjido/req_llm/pull/1403), [#1398](https://github.com/agentjido/req_llm/pull/1398), [#1420](https://github.com/agentjido/req_llm/pull/1420) |
| [#1374](https://github.com/agentjido/req_llm/issues/1374) | Embeddings, rerank and evaluation | [#1418](https://github.com/agentjido/req_llm/pull/1418) |
| [#1375](https://github.com/agentjido/req_llm/issues/1375) | Images, speech, transcription and OCR | [#1418](https://github.com/agentjido/req_llm/pull/1418) |
| [#1376](https://github.com/agentjido/req_llm/issues/1376) | Video and compaction | [#1418](https://github.com/agentjido/req_llm/pull/1418) |
| [#1377](https://github.com/agentjido/req_llm/issues/1377) | Public diagnostics | [#1420](https://github.com/agentjido/req_llm/pull/1420) |
| [#1378](https://github.com/agentjido/req_llm/issues/1378) | Private paths, contributor guidance and compatibility | [#1394](https://github.com/agentjido/req_llm/pull/1394), [#1396](https://github.com/agentjido/req_llm/pull/1396), [#1398](https://github.com/agentjido/req_llm/pull/1398), [#1418](https://github.com/agentjido/req_llm/pull/1418), [#1420](https://github.com/agentjido/req_llm/pull/1420) |
| [#1379](https://github.com/agentjido/req_llm/issues/1379) | Test isolation and final verification | [#1419](https://github.com/agentjido/req_llm/pull/1419), [#1420](https://github.com/agentjido/req_llm/pull/1420), [#1421](https://github.com/agentjido/req_llm/pull/1421), [#1422](https://github.com/agentjido/req_llm/pull/1422) |

These checks support closure of [M1.14](https://github.com/agentjido/req_llm/issues/1379) and the [planning milestone](https://github.com/agentjido/req_llm/issues/1365). The existing stream scheduling variation and the advisory coverage gap remain visible above.

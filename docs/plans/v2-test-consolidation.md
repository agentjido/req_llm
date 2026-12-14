---
title: ReqLLM V2 test consolidation
status: complete
last-reviewed: 2026-12-13
---

# ReqLLM V2 test consolidation

Protect the behavior of the [V2 client](v2-plan.md) while reducing the work to
read, change and diagnose its tests. This plan covers tests, test support,
offline verification and test documentation in `release/v2`. It does not
change the product, public contracts or release plan.

**Completed 105 of 125 rounds.** The seed 0 run went from 41.0 seconds
to 19.7 seconds. The suite has 29 more passing cases and 1,725 fewer
lines of test and support code. It covers 206 more library lines and
retains every previous hit. See the [closing review](#closing-review--2026-12-12)
for the case comparison, limits and decision to stop.

## Decisions and limits

- Plan 100 rounds. Reserve 25 more for specific risks. Stop at 125 rounds
  in total. The numbers identify work. They are not a quota for changes,
  deletions, commits or passing tests.
- Start with the working checkout, including the pending V2 changes. Save a
  source inventory before the first edit. Keep the existing work separate.
  If the product changes, compare both test versions on the same product
  before accepting a new baseline.
- Use one small change and one direct check per round. Use existing helpers
  first. Share inputs and setup. Derive expected results independently of
  the code under test. Keep named cases for each meaningful difference.
- Record the old case, retained check and reason for each removal or merge.
  Verify a replacement against an incorrect result in an isolated copy
  when a change could weaken an assertion. Never change a product rule to
  make a test pass. Keep [suspected defects](../reference/v2-compatibility-matrix/README.md)
  until the maintainer accepts a separate behavior change.
- Run focused tests after each edit. Review the diff every two or three
  rounds. Check the whole offline suite at each review of ten rounds and
  before accepting a batch that changes shared support or removes coverage.
  A failed check holds the affected change. Restore the missing check or
  undo only that change. Do not spend reserve rounds to excuse a regression.
- Use replay and local servers only. Do not record fixtures, call providers,
  publish, commit, push or change pull requests under this plan.

## Reassessment

At each multiple of ten completed rounds, before using reserve work and at
the end, record the changes, evidence, remaining risks and next decision in
the [progress log](#progress-log). Review cases, contract tags, excluded
and skipped tests, replay selections, lines hit per file, test size, recurring
warnings and time. Compare timings on the same machine and seed.

1. **Continue** when the checks pass and the next group has a specific benefit.
2. **Change order** when a defect, risk or new evidence changes the priority.
   Record the reason and the new order. Count work once.
3. **Hold** a change when a covered line, case, failure condition or selection
   disappears without an explanation. Compare the exact inputs. Rerun with
   another seed before classifying timing variation.
4. **Stop** when the protected behavior is intact and no further work has a
   clear benefit. At round 100, select only reserve items with direct evidence.
   Review again at 110 and 120 if needed. At 125 stop and report residual work.

For any stop, apply the closing checks in 98–100 and report the evidence,
open issues and unused rounds. A skipped, deferred or unnecessary task earns
no completion credit. The maintainer decides changes of scope or behavior.

## Work sequence

Start with 01–05. Use their evidence for all later work. Complete or
reassess each group before the next one. Each row identifies the change and
the result to protect. Paths under `test/req_llm/` are relative to that directory.

### 01–10 · Establish protection and correct Azure tests

| ID | Work | Direct check |
| --- | --- | --- |
| 01 | Save checkout identity and ordinary run. | Include pending files, lock version, seed, results and elapsed time. |
| 02 | Capture ExUnit case identities and tags. | Compare all selected and excluded cases independently of line moves. |
| 03 | Compare library coverage and make the dependency test work under instrumentation. | Check original BEAM imports and atoms in both runs. Report individual lost lines. |
| 04 | Measure replay and repeat coverage on unchanged code. | Identify overlap, skips, empty selections and variable lines. |
| 05 | Correct the test selection guide. | Match the default runner and the explicit replay command. |
| 06 | Replace Azure OpenAI mode calculations in tests. | Inspect actual requests for auto, explicit modes, capabilities and caller tools. |
| 07 | Replace Claude capability literals and unconditional checks. | Check serialized tools and rejection of unsupported formats on Azure. |
| 08 | Separate Azure credential and route checks. | Verify the deployment path and presence and absence of the correct headers. |
| 09 | Stabilize generated response case names. | Preserve all accessor inputs, including maps, across VM runs. |
| 10 | Add the output and tool loop cases to the public contract inventory. | Exercise all five cases and compare the first group with the baseline. |

### 11–20 · Isolate shared setup

| ID | Work | Direct check |
| --- | --- | --- |
| 11 | Use the environment helper in WebSocket tests. | Restore both absent and existing fixture modes. |
| 12 | Consolidate API key overrides in key and auth tests. | Restore empty, missing and explicit values after failures. |
| 13 | Use the application config helper in client option tests. | Preserve the distinction between nil and an absent key. |
| 14 | Consolidate temporary provider registration. | Remove only the registration created by the test. |
| 15 | Reuse catalog fixtures across evaluation tests. | Check available and missing offers against isolated models. |
| 16 | Consolidate OAuth test token construction. | Keep explicit account, expiry and invalid token cases. |
| 17 | Share common HTTP request setup. | Inspect method, path, payload, response and errors independently. |
| 18 | Simplify stub ownership and cleanup. | Concurrent requests cannot consume another test's response. |
| 19 | Separate local transport tests from adapter tests. | Keep a real local connection for wire headers, framing and close behavior. |
| 20 | Check restoration with different test orders. | No leaked provider, process, handler, environment value or config setting. |

### 21–30 · Preserve provider replay

| ID | Work | Direct check |
| --- | --- | --- |
| 21 | Trace model selection through ModelMatrix. | Explain files with no generated tests under the baseline filter. |
| 22 | Check scenario catalog expansion. | Compare provider, model, operation and scenario tuples with multiplicity. |
| 23 | Consolidate Inference usage and token limit scenarios. | Retain three model cases and their fixture paths. |
| 24 | Review common Inference text and streaming setup. | Check per-model output and terminal metadata. |
| 25 | Reduce repeated provider macro setup. | Preserve names, tags, timeouts and selection filters. |
| 26 | Check replay fixture lookup. | Detect missing files, collisions and alternate paths locally. |
| 27 | Simplify transcript builders. | Preserve request matching and sensitive field removal. |
| 28 | Separate billing placeholders from replay evidence. | An unconfigured live run gives no provider or billing evidence. |
| 29 | Reconcile every skipped replay case. | Retain the reason and the condition to restore the case. |
| 30 | Compare replay with normal execution. | Account for every changed selection and unchanged fixture hash. |

### 31–40 · Stream contracts and response assembly

| ID | Work | Direct check |
| --- | --- | --- |
| 31 | Share the stream response constructor in three materialization suites. | Preserve context, model, metadata and builder selection. |
| 32 | Share fixed stream and buffered inputs. | Keep the five protocol families and four scenarios in StreamContractFixtures. |
| 33 | Review duplicate comparison functions. | Preserve independent expected values, including signed thinking. |
| 34 | Separate decoder and reducer comparisons. | A missing, reordered or repeated chunk fails at the correct layer. |
| 35 | Simplify terminal-event assertions. | Preserve Google incomplete output and other provider errors without unreachable clauses. |
| 36 | Isolate metadata handle lifecycle cases. | Verify waiting, repeated reads, errors and close. |
| 37 | Separate incremental response assembly. | Keep default reduction and ordered full-sequence builders distinct. |
| 38 | Refine text and reasoning accumulation. | Keep private reasoning out of message metadata. |
| 39 | Consolidate tool delta assembly cases. | Preserve call order, fragmented arguments and identifiers. |
| 40 | Check public response projections. | Compare raw chunks, events, final values and failures separately. |

### 41–50 · Concurrency and transport

| ID | Work | Direct check |
| --- | --- | --- |
| 41 | Measure telemetry completion waits. | Record time per scenario and event source. |
| 42 | Replace waits where the sender can signal completion. | Detect duplicate and late terminal events before accepting a faster test. |
| 43 | Synchronize StreamServer waiting callers. | Verify ordering and back pressure without guessing start times. |
| 44 | Simplify cancellation tests. | Verify caller exit, resource release and error delivery. |
| 45 | Consolidate timeout inputs. | Check one total deadline across preparation, batches and retry waits. |
| 46 | Separate buffered and stream retry policy cases. | Check status rules and the first observed output. |
| 47 | Refine Finch attempt checks. | Check nested hooks, request preparation and cross-host header removal. |
| 48 | Control WebSocket connection failure locally. | Observe the error notification and return value. |
| 49 | Test HTTP/2 duplex startup and data flow locally. | Check opening, data and connection failure. |
| 50 | Test HTTP/2 duplex termination. | Check repeated end of input, close and owner cleanup. |

### 51–60 · Request planning and public types

| ID | Work | Direct check |
| --- | --- | --- |
| 51 | Group model resolver inputs. | Keep strings, tuples, structs, plain maps and invalid inputs. |
| 52 | Consolidate inline model fixtures. | Explicit specifications work without a catalog entry. |
| 53 | Simplify operation descriptor cases. | Retain every supported operation and mode, plus invalid operations. |
| 54 | Separate Router and direct planning cases. | Check resolved input, retained options and error values. |
| 55 | Share protocol selection examples. | Preserve Azure metadata forms, Bedrock profiles and OpenAI API selection. |
| 56 | Check host and builder overrides. | Keep paths with and without a plan, including third-party providers. |
| 57 | Simplify context and message factories. | Preserve chronological order and mixed content. |
| 58 | Consolidate tool continuation setup. | Match calls, results, errors and IDs across multiple turns. |
| 59 | Separate schema compilation and serialization cases. | Keep nested requirements, property order, metadata and cache behavior. |
| 60 | Refine final output validation. | Keep strict rejection, repair and the intermediate tool-call exception. |

### 61–70 · Provider defaults and Google Interactions

| ID | Work | Direct check |
| --- | --- | --- |
| 61 | Separate default request encoding examples. | Compare embeddings, context and tool-result payloads. |
| 62 | Organize fallback buffered decoding. | Verify success, unsupported inputs, errors and finish reasons. |
| 63 | Organize default streamed decoding. | Check reasoning details, log probabilities and usage. |
| 64 | Simplify Google Interactions stream setup. | Feed the decoder real frame sequences and inspect emitted chunks. |
| 65 | Isolate Google step and delta ordering. | Retain empty starts, stop-only text and correctly placed annotations. |
| 66 | Consolidate Google reasoning and signature cases. | Verify signature ownership and missing or empty summaries. |
| 67 | Organize Google media and grounding cases. | Keep media deduplication and cumulative tool usage. |
| 68 | Isolate Google completion and flush cases. | Check cancellation, truncation, resume and non-map error fields. |
| 69 | Simplify Google Interactions request fixtures. | Keep tools, files, output settings and invalid combinations. |
| 70 | Compare Google encoding and lifecycle gaps. | Add direct checks for reachable untested requests and fallback behavior. |

### 71–80 · Amazon Bedrock and OpenAI

| ID | Work | Direct check |
| --- | --- | --- |
| 71 | Separate Bedrock Converse message formatting. | Verify roles, tool results and guard content. |
| 72 | Consolidate Bedrock reasoning examples. | Preserve signed reasoning through a full turn. |
| 73 | Group Bedrock object and tool cases. | Verify schema, tool choice and response parsing. |
| 74 | Isolate Bedrock documents and caching. | Keep document, video, cache points and provider fields. |
| 75 | Simplify Bedrock parsing and stream examples. | Preserve incremental results, completion and errors. |
| 76 | Separate OpenAI Chat and Responses routing. | Verify endpoint, payload and model-specific options. |
| 77 | Organize OpenAI tool and structured output examples. | Verify caller choice, strictness and schema coexistence. |
| 78 | Check callers of the Responses stream-body delegate. | Exercise its supported cases for IDs, tool order, usage and incomplete output. |
| 79 | Refine OpenAI file request tests. | Check upload, lookup and failure mapping with local responses. |
| 80 | Consolidate OpenAI streaming fixtures. | Preserve distinctions between SSE, WebSocket and buffered results. |

### 81–90 · Other providers and operations

| ID | Work | Direct check |
| --- | --- | --- |
| 81 | Simplify OpenRouter option examples. | Keep plugin, PDF, safety, usage and absent-option behavior. |
| 82 | Review compatible providers for repeated setup. | Preserve provider-specific overrides and rejected options. |
| 83 | Consolidate image generation cases. | Check binary, URL, partial image and failure results. |
| 84 | Isolate video generation states. | Check polling, cancellation, deadlines and completion. |
| 85 | Simplify speech and transcription inputs. | Keep binary responses, plain text whitespace and parse failures after HTTP 200. |
| 86 | Refine embedding batch examples. | Keep input order, empty input and dimension handling. |
| 87 | Simplify rerank and OCR examples. | Check order, batch deadlines, document types and errors. |
| 88 | Consolidate evaluation fixtures. | Check model availability, filters, result order and invalid answers. |
| 89 | Simplify usage and pricing inputs. | Keep cached tokens, separate meters, missing values and total costs. |
| 90 | Refine billing replay checks. | Verify normalized usage and recording restrictions with local data. |

### 91–100 · Maintenance and acceptance

| ID | Work | Direct check |
| --- | --- | --- |
| 91 | Review the generation Mix task. | Check argument errors and output in an isolated offline process. |
| 92 | Consolidate model support and compatibility command setup. | Check selection, missing evidence and command exit status. |
| 93 | Check outstanding duplicates in private helpers. | Keep local helpers when sharing would couple unrelated checks. |
| 94 | Review remaining repeated test bodies. | Require a retained assertion and scenario for every deletion. |
| 95 | Check unreferenced fixtures and helpers. | Trace generated tests, integration and optional selections before removal. |
| 96 | Review contract selection against the V2 matrix. | Account for API, extension, provider boundary, host and suspected defect tags. |
| 97 | Repeat targeted fault checks. | Prove that lost tools, dropped events and wrong routes are detected. |
| 98 | Repeat full offline runs with fixed and different seeds. | Reconcile cases, line sets, warnings, skips and timing variation. |
| 99 | Run format and project quality checks. | Isolate existing failures with baseline evidence. Verify all edited links. |
| 100 | Compare results and decide on closure or reserve work. | Publish a local summary with case mappings, cost, gaps and remaining risks. |

### 101–125 · Conditional work

Use only an item whose trigger is present. Record the evidence and decision
before starting. Reuse the same checks and repeat the closing comparison
after the last selected item.

| ID | Trigger | Action and evidence |
| --- | --- | --- |
| 101 | Generated cases still change identity. | Stabilize the affected label and compare inventories across VMs. |
| 102 | A provider emits no cases unexpectedly. | Add a selection test for that provider with local metadata. |
| 103 | An operation has a replay gap. | Exercise the missing scenario with an existing recording or local example. |
| 104 | A skipped case has a valid local reproduction. | Restore it offline and verify its previous failure. |
| 105 | Model selection changes with test order. | Isolate catalog state and repeat the failing seed. |
| 106 | A suite leaks an environment value. | Add a restoration case for that value, including abnormal exit. |
| 107 | Tests compete for an HTTP stub. | Isolate ownership and verify parallel calls. |
| 108 | Telemetry still receives late messages. | Check the responsible process and terminal event count. |
| 109 | Timeout checks still vary. | Separate elapsed time from policy decisions and repeat the failing case. |
| 110 | A stream process survives close. | Monitor its exit and verify pending callers receive a result. |
| 111 | Google media coverage still has a gap. | Cover a mixed-media boundary with fixed input. |
| 112 | A Google Vertex credential branch remains untested. | Exercise fake credentials and local token refresh failure. |
| 113 | Azure routing differs between execution paths. | Compare planned and directly prepared requests. |
| 114 | A Bedrock endpoint has no negative case. | Check invalid configuration before any request. |
| 115 | A Responses event remains uncovered. | Add a replayable event and verify final projection. |
| 116 | ZAI shared options still lack boundary checks. | Inspect provider-specific encoded options. |
| 117 | An extension depends on a fallback path. | Check the fallback with a minimal custom provider. |
| 118 | OpenTelemetry mapping loses fields. | Test the affected event and its field types. |
| 119 | Alias or namespace conflicts remain untested. | Verify precedence and invalid combinations. |
| 120 | A billing meter is absent from the comparison. | Add local pricing and usage examples for it. |
| 121 | A large suite still combines unrelated behavior. | Separate one responsibility and compare selected case names. |
| 122 | A shared helper hides a condition. | Move the expected value to the case and demonstrate a useful failure. |
| 123 | Repeat runs expose a slow synchronous test. | Isolate the cause and measure the change with the same inputs. |
| 124 | The contract matrix has a missing or stale reference. | Repair the link and run the exact protected case. |
| 125 | A residual risk has insufficient evidence. | Reproduce it offline and document the result or the unresolved limit. |

## Offline checks

Use the locked dependencies. Run from the repository root with a new output
directory for each comparison. Keep reports in ignored local storage.

```sh
unset REQ_LLM_MODELS REQ_LLM_SAMPLE REQ_LLM_OPERATION REQ_LLM_EXCLUDE
unset REQ_LLM_INCLUDE_RESPONSES LLMDB_CHECKOUT
export MIX_ENV=test LIVE=false REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay
out=tmp/test-consolidation/checkpoint-010
mkdir -p "$out"
capture_inventory() {
  name=$1
  shift
  TEST_INVENTORY="$out/$name.tsv" elixir -r maintainer/test_inventory.exs -S mix "$@" \
    --formatter ExUnit.CLIFormatter --formatter ReqLLM.TestInventory
}
capture_inventory ordinary test --seed 0 &&
capture_inventory replay test test/coverage --include coverage --seed 0 &&
capture_inventory coverage coveralls.json --seed 0 &&
cp cover/cov.json "$out/coverage.json"
```

Check every exit status. Use a second seed for order-sensitive work. Use the
[case inventory](../../maintainer/test_inventory.exs) to compare both the
normal and replay selections against the initial run and the preceding
checkpoint. Inspect changed rows, including the expected ones. A different
test name requires a case mapping. Compare the line sets with the
[coverage check](../../maintainer/compare_coverage.exs). A total percentage
can hide lost paths.

```sh
base=tmp/test-consolidation/base
diff -u "$base/ordinary.tsv" "$out/ordinary.tsv"
diff -u "$base/replay.tsv" "$out/replay.tsv"
diff -u "$out/ordinary.tsv" "$out/coverage.tsv"
mix run --no-start maintainer/compare_coverage.exs "$base/coverage.json" "$out/coverage.json"
```

Use the [test guide](../../test/AGENTS.md) for filters and the
[contract inventory](../../test/contracts/README.md) for focused runs.
Report coverage of `lib/` separately from support code. Check at least one
negative example when a replacement could hide a failure. Keep the original
fixture files intact.

## Progress log

### Starting evidence · 2026-12-12

The working tree at `058ad5ba` had 78 tracked changes and four new files.
It included the new protocol test. The source inventory covers 4,053 files.
The local baseline is in `tmp/test-consolidation/base/`. Its source manifest
SHA-256 is `9b5af0a703e2b32f29731065c82dc091a7f2a8038aee0bf978f916d0aae60605`.

- Elixir 1.20.5, OTP 29, LLMDB 2026.11.6, seed 0.
- 480 test files, 141,120 lines of tests and 12,029 lines of support code.
- 6,780 passed, 68 excluded in 41.0 seconds. Of 6,848 cases, 1,378 had
  public API tags, 85 extension tags, 38 provider boundary tags, two host
  tags and 14 suspected defect tags. Tags can overlap.
- Two coverage runs hit the same 21,993 of 26,284 library lines. Each ran
  6,778 passing cases and 68 excluded cases. Both dependency checks ran
  separately before the test could inspect original BEAM data under cover.
  The combined inventories matched the normal run.
- Replay passed 207 and skipped 18. The normal run included 206 of those
  passes. The other one was a live billing placeholder. Of 86 replay
  files, 62 produced cases for the selected models. Keep the other 24.

### Review 10 · 2026-12-12

**01–05.** The new inventory and coverage tools record cases and compare
individual library lines. The [dependency contract](../../test/contracts/no_req_dependency_contract_test.exs)
reads the original compiled object, including imports and atoms. It now runs
with the rest of the instrumented suite. Removing one hit from a copy of
the coverage report caused the comparison to fail on `lib/req_llm.ex:164`.
The test guides now describe the observed selection.

One run missed two timing-dependent paths. The [WebSocket test](../../test/req_llm/streaming/web_socket_tls_test.exs)
now reads the error after the failed connection. A [Google decoder test](../../test/req_llm/providers/google/interactions_api/streaming_decoder_test.exs)
checks that a longer completion snapshot restores a missing step without
repeating text. An isolated coverage run hit both lines.

**06–10.** The case inventory changed in four files. The [Azure tests](../../test/req_llm/providers/azure/structured_output_test.exs)
follow the [documented tool modes](../../guides/azure.md#openai_structured_output_mode).

| Previous cases | Retained behavior and new evidence |
| --- | --- |
| Five Azure OpenAI test calculations | Five requests cover auto with and without a caller tool, auto and JSON mode on GPT-4.1 and explicit strict mode. |
| Three Claude capability literals and one test-only tool decision | Two real object requests check the Sonnet and Opus tool schema, choice and absence of native output. |
| One unconditional Claude option assertion | Two requests compare JSON mode and strict mode with the default body. |
| One formatter case with a misleading title | Retain the messages check and verify that the formatter omits an unrequested response format. |
| Five output and tool cases | All five now run under the [public API contract](../../test/contracts/README.md). |
| No direct case for a longer Google snapshot | One new case verifies the missing-step behavior. |
| Provider schema composition depended on test order | A new case checks valid and invalid values with a provider that has no cached schema. |

The authentication suite retains the catalog-model header checks. The
routing suite now also checks the deployment path with a Chat model.
Accessor names use stable map order. In an isolated test copy, removing
OpenAI tools and injecting a Claude response format into the pending JSON
caused the three expected case failures.

**Review findings.** A second seed exposed two lines that depended on cached
state and task completion. The [options case](../../test/req_llm/provider/options_test.exs)
checks an uncached schema. The [WebSocket client case](../../test/req_llm/streaming/web_socket_client_test.exs)
waits for the task result and checks the same failure at the stream server.
Both paths ran in a focused coverage check. The [connection timeout test](../../test/req_llm/openai_websocket_test.exs)
formerly used identical 30 ms limits. It now checks the caller timeout
first and waits separately for the connection timeout. These checks address
part of round 48. Review the remaining need there before making more changes.

| Measure | Baseline | Review 10 |
| --- | ---: | ---: |
| Passing offline cases | 6,780 | 6,781 |
| Excluded cases | 68 | 68 |
| Cases tagged public API | 1,378 | 1,383 |
| Replay passed / skipped | 207 / 18 | 207 / 18 |
| Library lines hit with seed 0 | 21,993 | 21,994 |
| Test lines | 141,120 | 141,045 |

Both coverage runs (seeds 0 and 173) preserved all 21,993 baseline hits and
added Azure caller-tool handling. Seed 173 also reached Google fallback
cancellation. Count this extra hit as variable. The inventory matched across
all three full runs. The replay inventory was identical to the baseline.
The extension, boundary, host and suspected-defect counts did not change.
The 273 focused tests, five public output-tool cases, format and diff checks
passed. The new verification scripts add 82 lines outside the test suite.

**Timing.** The ordinary runs varied from 41.0 to 58.2 seconds. The first
version of the dependency check took 3.56 seconds in a comparison run.
Reading the application build directory directly reduced this to 0.43
seconds in the final full run. The final offline run took 54.8 seconds.
The 11 edited test files took 0.97 seconds of cumulative case time, compared
with 0.88 seconds in the later baseline run. The suite has no demonstrated
speed improvement. Compare repeat timings again at review 20.

**Open finding.** One timing run failed the [later transport read contract](../../test/contracts/stream_contract_test.exs#L224)
for Anthropic. Both the initial and revised suites passed 101 focused runs
of the two cases. In a temporary copy, pause the consumer for 50 ms just
after it sends `{:peer_continue, peer.ref}`. Keep the original assertion.
Both OpenAI Chat and Anthropic then returned one extra terminal metadata
chunk on both versions. This violates the [documented stream behavior](../reference/v2-compatibility-matrix/streams.md#L52).
The original check remains active. The local reproduction and outputs are
in `tmp/test-consolidation/r10/slow_reader.exs` and
`tmp/test-consolidation/checkpoint-010/*-reader.log`. No product code changed.

**Decision at 10.** Continue with rounds 11–20. Six test files still use
local environment restoration functions. Start with the WebSocket client
and run the restoration suite with multiple seeds. Retain the late-event
case unchanged. Review its ordering in round 35. A change to the client
or the expected behavior requires a separate maintainer decision.

### Review 20 · 2026-12-12

**11–14.** The WebSocket, API key, client and credential tests now share
[environment](../../test/support/env.ex) and [configuration](../../test/support/application_config.ex)
cleanup. The helpers save each value before the first change. They preserve
an empty string, an explicit nil, false and a missing key. Five test modules
now restore the previous provider for each temporary registration.

**15–16.** The evaluation tests share one catalog filter. They check the
available offers and reject both filtered offers before HTTP. The Azure
tests keep the local discovery and rejection cases. The locked version of
LLMDB uses the legacy filter. The installed-model branch remains unverified.
Three suites share [synthetic OAuth tokens](../../test/support/oauth_fixture.ex).
The account, refresh, expiry and invalid input cases remain separate.

**17–19.** The [HTTP harness](../../test/req_llm/http/http_test_harness_test.exs)
checks the method, full URL and body. Each of eight workers registers its
own response under the same name before any worker sends a request. The
owner cleanup test uses its caller to consume one response and leaves one
pending. It checks both ETS tables after the owner exits. The 18 harness
tests passed 21 consecutive runs.

The only case change since review 10 splits the [client](../../test/req_llm/http/client_test.exs)
case `stream/4 retries pre-first-chunk transport errors and halts after data
via adapter` into two cases under `adapter seam`. One checks two attempts
and the complete status, headers and data sequence. The other checks one
attempt and the closed transport error after partial data. The local Bandit
tests still exercise the wire protocol. Three isolated changes gave three
expected failures. They substituted the same worker response for all eight
requests, returned wrong stream data and reported an extra attempt.

**20.** The 317 focused cases passed with seeds 0 and 173. Both runs
restored the environment, both application configurations, provider map,
evaluation offers, HTTP tables, test processes and ReqLLM telemetry handlers.
An intentional failure in a separate VM also verified cleanup of a supervised
worker, temporary registration, HTTP stub, handler, settings and OAuth
directory. The probes and logs are in `tmp/test-consolidation/r20/`.

| Measure | Start | Review 10 | Review 20 |
| --- | ---: | ---: | ---: |
| Offline passed / excluded | 6,780 / 68 | 6,781 / 68 | 6,782 / 68 |
| Replay passed / skipped | 207 / 18 | 207 / 18 | 207 / 18 |
| Library lines hit with seed 0 | 21,993 | 21,994 | 21,996 |
| Test lines | 141,120 | 141,045 | 140,843 |
| Support lines | 12,029 | 12,029 | 12,083 |

The ordinary run took 43.8 seconds. The two coverage runs took 46.3 and
47.2 seconds. Both retained every baseline hit and the added Azure line.
Seed 173 hit 21,994 of 26,284 library lines. Treat the other two hits on
seed 0 as variable. They cover an expired HTTP deadline and Google metadata
cancellation. Check the deadline with fixed input in round 45. The ordinary
time remains within the range at review 10.

All three inventories matched. The public, extension, boundary, host and
suspected defect counts remain 1,383, 85, 38, 2 and 14. The replay inventory
matches the original, including skipped cases. The 12 recurring warnings
remain. One focused run also logged an HTTP timestamp cache warning during
application restart. Format and diff checks passed.

**Decision at 20.** Continue with 21–30. Identify why 24 replay files
produce no cases with the current selection. Check the three Inference
models before sharing their repeated requests. Keep all 25 reserve rounds.

### Review 30 · 2026-12-12

**21–22.** All 86 replay files loaded. The [matrix](../../test/support/model_matrix.ex)
selects models for each operation from the [test configuration](../../config/test.exs).
The locked catalog did not resolve `anthropic:claude-3-5-haiku-20241022`.
The updated Haiku example in the [test guide](../../test/AGENTS.md) ran 11 cases.
The default text selection has four models. The embedding selection has four.
The image selection has three.

The 24 files with zero cases all had an empty selection for their provider
and operation. Keep the 20 comprehensive text files, the Vertex Gemini
labels file, the Vertex and OpenRouter embedding files and the xAI image
file. A different filter can select them.

The 225 cases gave 168 distinct combinations of provider, model, operation
and scenario with the original tag types. Sixteen combinations occur more
than once. Compare the sorted rows with repeats. The scenario catalog supplied
the operation for 170 cases. Three local scenarios (`vision` twice and
`tool_streaming` once) have no catalog entry. Another 52 cases have no
scenario tag. Keep the missing values and compare the file, module and test
name too. All 39 matrix and catalog checks passed.

**23–25.** The [Inference tests](../../test/coverage/inference/) retain
the 22 original cases. They share requests for usage, token limits, text
and streaming. Each suite supplies its model, task prefix, settings and
expected output. Each basic stream must finish with `:stop`. The
[shared setup](../../test/support/provider_test/matrix_case.ex) selects
models for embedding, image, rerank, speech and transcription. Names, tags,
timeouts, fixture lists and case counts matched in the default selection.
With six explicit models and one exclusion, the five old and new macros
produced identical results. The replay suite selected 165 cases in each run.

**26–27.** The [lookup tests](../../test/req_llm/test/fixtures_test.exs)
check the configured sample directories for collisions. They verify that
a missing fixture under a different root raises an error, even when the
repository has the file. The [VCR tests](../../test/req_llm/test/vcr_test.exs)
share 12 identical requests and use a separate directory for each test.
The [transcript tests](../../test/req_llm/test/transcript_test.exs)
also check the decoded request body and the removal of all three header
values. The 17 lookup and 59 transcript and capture checks passed.

A separate copy failed all 12 expected checks. The incorrect results were
a wrong finish reason, total or token limit for each model, a directory
collision, a leaked key and a leaked value in the encoded body.

**28–29.** The [billing placeholder](../../test/coverage/billing/live_test.exs)
used to return `:ok` without executing a billing case. It now has an explicit
skip reason. The normal suite still excludes it. The 191 offline billing
checks passed. No live providers or billing runs were used.

| Skipped replay cases | Count | Condition for a meaningful check |
| --- | ---: | --- |
| [Azure structured output](../../test/coverage/azure/streaming_structured_output_test.exs) | 6 | Supply matching recordings and resolve the retired Claude model. |
| [Cross-provider tool IDs](../../test/coverage/cross_provider/tool_call_id_compat_integration_test.exs) | 3 | The live test requires a selected Anthropic model and a valid OpenAI model. |
| [Google context append](../../test/coverage/google/comprehensive_test.exs) | 1 | This case requires live recording or a verified local conversation. |
| [Google embedding](../../test/coverage/google/embedding_test.exs) | 3 | Resolve the retired embedding model and provide its missing examples. |
| [OpenAI log probabilities](../../test/coverage/openai/logprobs_test.exs) | 2 | Resolve the retired model and provide the missing examples. |
| [Live telemetry](../../test/coverage/telemetry_live_test.exs) | 3 | These cases require live streams. No recordings exist for them. |
| [Billing](../../test/coverage/billing/live_test.exs) | 1 | A selected live run must supply the billing cases. |

**30.** The replay inventory has one status change from pass to skip.
All 206 other passing cases also passed in the normal suite. Both versions
read the same 242 fixture files 312 times. Inference used 27 files in
34 reads. All 3,018 files under `test/support/fixtures/` retained their
original hashes. The compiled case lists, file reads, skip reasons, isolated
failures and first coverage reports are in `tmp/test-consolidation/r30/`.

The first two runs retained the original coverage but missed one or both
variable paths from review 20. Move the expired deadline check forward
from round 45. It supplies a past deadline and fails if the request reaches
the adapter. A second test stops the primary Google metadata handle before
the consumer starts. It checks cancellation and close. Running only these
two cases hit both lines. Round 45 still covers shared timeout inputs and
the budget across operations.

| Measure | Start | Review 20 | Review 30 |
| --- | ---: | ---: | ---: |
| Offline passed / excluded | 6,780 / 68 | 6,782 / 68 | 6,786 / 68 |
| Replay passed / skipped | 207 / 18 | 207 / 18 | 206 / 19 |
| Library lines hit with seed 0 | 21,993 | 21,996 | 22,001 |
| Test lines | 141,120 | 140,843 | 140,726 |
| Support lines | 12,029 | 12,083 | 12,100 |

The ordinary run took 55.0 seconds. Coverage runs with seeds 0 and 173 took
48.1 and 45.6 seconds. Both hit the same 22,001 of 26,284 library lines.
They retained every baseline and review 20 hit. The four extra cases
since review 20 cover the alternate root, directory collisions, the expired
deadline and cancellation. The case lists matched across all three runs.
The protected tag counts and 12 recurring warnings did not change. Format,
diff and strict Credo checks passed for the 41 source files in rounds 11–30.

**Decision at 30.** Continue with 31–40. Three provider suites build the same
stream response. Share the constructor while keeping the protocol checks
separate. The late-event finding at review 10 remains open. Review it and
the six unreachable clauses in round 35. All 25 reserve rounds remain.

### Review 40 · 2026-12-12

**31–33.** Three provider suites now share a [stream constructor and response
comparison](../../test/support/stream_response_helpers.ex). The original
29 cases passed. The [wire fixtures](../../test/support/stream_contract_fixtures.ex)
serve both streamed and buffered inputs on loopback. The independent
[expected differences](../../test/support/stream_expectations.ex) replace
two copies. All 20 combinations of five protocol families and four scenarios
matched the previous events, encoded bytes, buffered bodies and both sets
of expected differences. The Anthropic checks also require both thinking
signatures in order.

**34–35.** The [provider tests](../../test/req_llm/provider/reduction_parity_test.exs)
compare decoded chunks and metadata with the full reduction before the
builder runs. The [stream contract](../../test/contracts/stream_contract_test.exs)
checks the fixed sequence separately. Google returns incomplete text after
the specified error. The other four families return errors. Both the last
event and the final response must agree with the expected result.

The two later-read cases passed 101 consecutive runs. The peer now confirms
that it attempted the second write. The original order and count assertions
remain. A 50 ms delay after the consumer releases the peer still exposes
one extra terminal chunk on OpenAI Chat and Anthropic. This is the open
finding from review 10. No client behavior changed.

**36–37.** [Metadata tests](../../test/req_llm/stream_response_test.exs)
wait for the collector to start, monitor its exit and check repeated reads,
a reader timeout, collector failure and concurrent stops. A supplied handle
no longer starts an unused second collector. The test that reads text while
metadata is pending now reads both from the same stream. All 118 stream
response and event tests passed five runs. The [builder tests](../../test/req_llm/provider/reduction_test.exs)
check that the default path counts all nine chunks and retains only the
thinking chunk. A selected provider builder must receive the entire sequence
once, with the original context, model and metadata.

**38–40.** The [accumulator tests](../../test/req_llm/provider/chunk_accumulator_test.exs)
keep the existing 4,096-chunk test intact. A second case checks that private
reasoning, signatures and log probabilities stay out of the message.
Tool tests share fragment inputs and check call order, IDs and decoded
arguments. The [event tests](../../test/req_llm/stream_event_projection_test.exs)
also verify pull order and a single upstream close. Raw chunks, projections,
materialized responses and failure results have separate checks.

The 331 focused cases passed with seeds 0 and 173. In temporary copies,
all 12 incorrect inputs or results failed the intended assertions. These
covered three sequence changes at each of the decoder and reducer, a changed
signature, reversed builder input, a wrong tool ID, leaked reasoning and two
incorrect terminal results. The two additional failures were the slow-reader
reproductions. See `tmp/test-consolidation/r40/` for the comparisons and logs.

| Measure | Start | Review 30 | Review 40 |
| --- | ---: | ---: | ---: |
| Offline passed / excluded | 6,780 / 68 | 6,786 / 68 | 6,791 / 68 |
| Replay passed / skipped | 207 / 18 | 206 / 19 | 206 / 19 |
| Library lines hit with seed 0 | 21,993 | 22,001 | 22,005 |
| Test lines | 141,120 | 140,726 | 140,239 |
| Support lines | 12,029 | 12,100 | 12,311 |

The ordinary run took 52.7 seconds. Coverage runs took 52.0 seconds with
seed 0 and 54.6 seconds with seed 173. Both retained every baseline and
review 30 hit out of 26,284 lines. Both added four lines in the metadata
failure path. Only seed 173 hit line 99 of the Google fallback coordinator
for a total of 22,006. Keep this variable hit separate.

All three runs retained each review 30 case and added five. Protected cases
include 1,385 public, 85 extension, 38 provider boundary, two host and 14
suspected defect cases. Replay took 1.3 seconds and matched all 225 review
30 results. All 3,018 fixture hashes match the baseline. The six unreachable
clause warnings are gone. Five model warnings and one argument type warning
remain. Formatting and strict Credo checks passed for all 13 changed test
and support files. The diff check passed.

**Decision at 40.** Continue with 41–50. Two telemetry collectors wait
10 ms for silence. Measure the waits by event source before changing them.
Check the order of blocked calls and cancellation in the stream server.
Keep the later-read finding open. All 25 reserve rounds remain.

### Interim check 44 · 2026-12-12

**Case count and cost.** Keep a separate case for each distinct input,
failure or contract that needs its own diagnosis. Combine checks when the
setup, action and failure are the same. Keep the stronger assertion and test
it with an incorrect result. A loop that hides the failing input saves no
work. Use case count, time and maintenance cost as separate measures.

A seed 0 timing run measured 6,791 passing cases before the three removals.
Of these, 4,994 took less than 1 ms each. Their combined case time was
1.41 seconds. Only 70 took at least 100 ms each. Case times can overlap.
They exclude loading and some cleanup.

| Selection | Cases | Combined case time |
| --- | ---: | ---: |
| [Provider contracts](../../test/req_llm/providers/contract_test.exs) | 161 | 44 ms |
| [Public value shapes](../../test/contracts/value_shape_contract_test.exs) | 156 | 37 ms |
| [Public telemetry](../../test/contracts/telemetry_contract_test.exs) | 57 | 9.22 s |

**41–42.** The two internal collectors received 46 events from the caller
before collection started. Their 13 waits took 138 ms. The public collector
received 144 events for 45 requests. Of these, 102 came from callers and
42 from other processes. All events arrived by the end of the call or stream
in the measured run. Waiting 200 ms after each request took 9.03 seconds.

The tests now check the returned result and the event sequence. Stream
failures must raise a stream error. A [second handler](../../test/support/telemetry_events.ex)
compares all event names by request ID with those collected at completion.
It stays active across cases and keeps the original final wait once per
module. The stream server still uses explicit receives. Six isolated faults
failed as expected. They included duplicate, missing and incorrect terminal
events, a late stop, a late exception and late usage.

In the same seed 0 comparison, the same 98 tests took 10.2 seconds before
and 1.3 seconds after, including 0.8 seconds of loading in each run. All 98
passed 11 consecutive runs with seed 173. The full suite varies between
runs. Use the focused comparison for the effect of the wait change.

**43–44.** The [stream server helpers](../../test/support/stream_server_helpers.ex)
check the number and type of waiting callers, queued chunks, recorded bytes
and pending HTTP calls. Two blocked readers receive text in registration
order. The metadata reader stays blocked until completion. Cancellation
releases both producers and the waiting reader. The tests check consumer,
task and server exit reasons. Moving the minimal provider out of a test
removed the module redefinition warning on repeats.

**Removal record.** The scan compared the parsed bodies of 5,911 test
definitions without source locations. It found four groups with identical
bodies. The [xAI cases](../../test/req_llm/providers/xai_test.exs) use
different output modes. Two groups of Inference cases use different models
and recordings. Keep those groups. The last group repeats the same default
decoder input. Move this part of round 63 forward. The other decoder inputs
and metadata rules still need review at 63.

| Removed case | Retained case and check |
| --- | --- |
| Core `handles HTTP task attachment and monitoring` | [Error handling](../../test/req_llm/stream_server/error_handling_test.exs#L23) kills the same task, checks the exact error, confirms the server stays alive and checks normal exit after cancellation. |
| `does not emit reasoning_details meta when key is missing` | [Default decoding](../../test/req_llm/provider/defaults_test.exs#L975) uses the same GPT-4 model and Hello delta. Exact equality requires one content chunk with default metadata. |
| `does not emit logprobs meta chunk when logprobs key is absent` | The same equality rejects a second chunk and any extra metadata. The explicit empty list and other log probability cases remain. |

All 256 focused cases passed five consecutive runs. Six more changes to
temporary copies failed the intended checks. These added unexpected reasoning
or log probability chunks, substituted an incorrect task error or reader
result, reversed the reader order or duplicated a queued item.

**Coverage check.** The first two coverage runs at 44 hit the same 22,005
lines as review 40 with seed 0. Neither hit the variable path at line 99
of the Google fallback coordinator. The [existing concurrency test](../../test/req_llm/providers/google/interactions_api/fallback_coordinator_test.exs#L119)
now requests the result again after both callers finish. It requires the
same stream without a second starter. This check passed 11 consecutive runs.

The final ordinary run passed 6,788 cases in 36.0 seconds and excluded 68.
Replay passed 206 and skipped 19 in 0.5 seconds. All protected cases, replay
selections and six recurring warnings match review 40. The two coverage
runs took 37.6 and 43.2 seconds. Both hit all 21,993 baseline lines plus 13,
including the repeated fallback. Seed 0 alone hit line 134 of the metadata
handle when its collector exited. Treat this additional hit as variable.
The two runs had the same case inventory as the ordinary run.

Tests now have 140,022 lines and support has 12,418. Together they have
110 fewer lines than review 40 and 709 fewer than the baseline. All 14
changed source files passed format and strict Credo checks. The diff and
source inventory checks passed. A separate public stream check injected
a second stop 150 ms late. The observer caught it. The handler list returned
to its original state and the observer stopped even after this failure.
Local evidence is in `tmp/test-consolidation/r50/` and `checkpoint-044/`
under `tmp/test-consolidation/`.

**Decision at 44.** Continue with the total deadline and retry rules in
45–46. The next regular review remains at 50. Keep checking for repeated
work and distinct failures. Do not set a test count target. At 88, check
the cost of loading the catalog. Two evaluation cases each took more than
two seconds in the timing run. All 25 reserve rounds remain. The later-read
finding from review 10 is still open.

### Review 50 · 2026-12-12

**45–46.** The [timeout tests](../../test/req_llm/timeout_budget_test.exs)
count all attempts across tasks. One test suspends the caller until the
worker exits. It checks the timeout and a single attempt. The batch test
checks each preparation and dispatch in order. The second preparation must
use the time left from the first batch. The [retry tests](../../test/req_llm/streaming/retry_test.exs)
now use one adapter and compare the callback sequence with the expected
events. They also check the final result. Custom status codes apply to
buffered requests. A stream can retry a transport error before data arrives.
It must preserve partial output if the transport then fails.

**47–48.** Four [Finch cases](../../test/req_llm/streaming/finch_client_test.exs)
previously checked values that the tests supplied. They now inspect the
URL, JSON, headers and credentials in requests that providers prepare.
The caller supplies the cache header. Two new [HTTP cases](../../test/req_llm/http/client_test.exs)
use a local server. They check hook order and count for each attempt and
check that a redirect to a new host removes credentials. The local WebSocket
server rejects the upgrade. The task must return the same 403 error that
the stream server receives. The [event collector](../../test/support/event_stream_server.ex)
waits for the task result and normal exit.

**49–50.** Five new [HTTP/2 cases](../../test/req_llm/streaming/http2_duplex_session_test.exs)
check data in both directions before the request ends, a 150,000-byte body,
repeated end of input, peer disconnect, TLS failure and shutdown of the linked
owner. They check terminal events and socket cleanup. The shutdown check
covers a linked owner that exits with `:shutdown`. The tests use a temporary
[local certificate](../../test/support/loopback_tls.ex) in the test VM.
They check that the original trust list returns at exit. All five passed
16 consecutive runs. The metadata test also covers a collector that exits.
Both seeds now hit line 134 of the metadata handle.

| Measure | Start | Review 40 | Review 50 |
| --- | ---: | ---: | ---: |
| Offline passed / excluded | 6,780 / 68 | 6,791 / 68 | 6,796 / 68 |
| Replay passed / skipped | 207 / 18 | 206 / 19 | 206 / 19 |
| Library lines hit with seed 0 | 21,993 | 22,005 | 22,066 |
| Test lines | 141,120 | 140,239 | 140,082 |
| Support lines | 12,029 | 12,311 | 12,483 |

The ordinary run took 32.7 seconds. Replay took 0.5 seconds and kept all
225 selections. The change from the start is the live billing placeholder
recorded at review 30. Coverage runs took 32.9 and 33.6 seconds. Seeds 0
and 173 hit the same 22,066 of 26,284 library lines. Each kept every
baseline hit. Since check 44, the tests reached 57 more lines in HTTP/2,
one in Finch and one in retry policy. The three full runs had the same
case inventory. They kept all cases from check 44 and added eight. The
protected counts remain 1,385 public, 85 extension, 38 provider boundary,
two host and 14 suspected defect cases. The six warnings remain.

All 250 focused tests passed with both seeds. Fourteen faults in temporary
copies failed the intended checks. These included an extra attempt, wrong
batch order, premature callbacks, incorrect response data, a repeated hook,
a credential leak, incorrect request fields, a different upgrade error and
incorrect duplex data in each direction. Formatting and strict Credo passed
on all 16 source files changed since check 44. The diff and source inventory
checks passed. See `tmp/test-consolidation/r50/` and
`tmp/test-consolidation/checkpoint-050/` for local evidence.

**Decision at 50.** Continue with 51–60. The resolver test uses the resolver
to select a valid input. This can hide a failure for one model. Select an
input independently. Check the repeated inline model setup and operation
lists next. Keep separate failures for different input forms. Test and
support code together have 584 fewer lines than at the start. Keep the
measured time savings from 41–42 and use the rule from check 44 for
removals. The later-read finding from review 10 remains open. All 25
reserve rounds remain.

### Review 60 · 2026-12-12

**51–52.** The [resolver test](../../test/req_llm/model/resolver_test.exs)
now starts with a fixed, active model from the local catalog. It checks the
string, tuple, map, catalog struct and resolved struct inputs. A failure
identifies the input form. The public cases share the warning configuration
helper and check model enrichment and retained routing fields. The
[inline request test](../../test/req_llm/request_plan_test.exs) checks that
the model is absent from the catalog. Both plans must succeed, agree and
keep the specified route and options. Equality alone could accept two errors.

**Removal record.** Both removed cases were in the `model/1 top-level API`
group in [ReqLLMTest](../../test/req_llm_test.exs). Each accepted any error.
The retained cases have the same public API tag. Both inputs still run.
The separate `provider/1` case and the bang cases remain.

| Removed case | Retained case and check |
| --- | --- |
| `returns error for invalid provider` | [Unknown provider](../../test/contracts/model_input_router_contract_test.exs#L60) already required `:unknown_provider` for the same `invalid_provider:some-model` string. |
| `returns error for malformed spec` | [Malformed strings](../../test/contracts/model_input_router_contract_test.exs#L53) now also requires `:invalid_format` for `invalid-format`. |

**53–56.** One independent [descriptor table](../../test/req_llm/operation/descriptor_test.exs)
defines the expected order and schemas for all 14 operations, including
video query, upload and retrieval. The [Router cases](../../test/req_llm/request_plan_router_test.exs)
check the exact request, options, error and number of callbacks. Invalid
prompts and routing contexts must stop before the callback. The protocol
tests kept the Azure metadata forms and Bedrock profiles. The plan checks
now specify the expected protocol, API and builder independently. Direct
and declared plans must both succeed for the valid inputs.

The [host tests](../../test/contracts/host_integration_contract_test.exs)
check buffered results, events and materialized streams against the same
explicit values. The [builder tests](../../test/req_llm/provider/response_builder_selection_test.exs)
check a registered replacement and a third-party provider with and without
a plan. Registration restores the original provider after each test.

**57–60.** Context tests check full messages in order, including two user
messages in different positions. The message schema takes a struct. An
initial check used a plain map and failed. The corrected check passes the
struct for each role. [Tool continuation](../../test/req_llm/context_tool_continuation_test.exs)
checks the previous messages after a second exchange, result order and the
IDs in errors. The schema test named `reverses field order for required fields`
now says `preserves the declared order of required fields`. It still checks
`c, a, b`. A new case checks Zoi compilation with a required field and its
description. Cache tests reject the other schema's value on a hash
collision. [Output validation](../../test/req_llm/output_validation_test.exs)
checks each repair attempt. In [both tool loops](../../test/req_llm/output_tools_test.exs)
repair skips the tool call and runs once on the invalid final answer.

| Measure | Start | Review 50 | Review 60 |
| --- | ---: | ---: | ---: |
| Offline passed / excluded | 6,780 / 68 | 6,796 / 68 | 6,795 / 68 |
| Replay passed / skipped | 207 / 18 | 206 / 19 | 206 / 19 |
| Library lines hit with seed 0 | 21,993 | 22,066 | 22,066 |
| Test lines | 141,120 | 140,082 | 139,956 |
| Support lines | 12,029 | 12,483 | 12,483 |

All 971 focused tests passed with both seeds. The ordinary run took 37.9
seconds and replay took 0.5 seconds. Replay kept all 225 selections. The
two merges account for the change from 1,385 to 1,383 public cases.
All 85 extension, 38 provider boundary, two host and 14 suspected defect
cases match review 50. The six warnings remain.

Coverage took 36.9 seconds with seed 0 and 34.5 seconds with seed 173.
Both runs matched the ordinary case inventory and kept every baseline
and review 50 hit out of 26,284 library lines. Seed 173 alone reached
22,069 lines. The three extra lines concern cancellation after a fallback
starts. They are [line 806](../../lib/req_llm/providers/google/interactions_api.ex#L806)
and coordinator lines [65](../../lib/req_llm/providers/google/interactions_api/fallback_coordinator.ex#L65)
and [154](../../lib/req_llm/providers/google/interactions_api/fallback_coordinator.ex#L154).
Treat them as variable until a direct check confirms this path.

All 20 faults in temporary copies failed the intended checks. These included
the wrong reason for each merged error, lost model metadata, a duplicate
route, an incorrect builder, swapped user messages, missing tool history,
incorrect schema order, a cache collision and early or repeated repair.
The 18 edited test files passed format and strict Credo. The diff and source
checks passed. Evidence is in `tmp/test-consolidation/r60/` and
`tmp/test-consolidation/checkpoint-060/`.

**Case cost.** A separate seed 0 timing run took 36.6 seconds and matched
the ordinary inventory. Of 6,795 passes, 5,439 took less than 1 ms each.
Their combined case time was 1.48 seconds. The 24 cases that took at least
100 ms each used 11.80 seconds combined. Case times can overlap and exclude
loading and some cleanup. The 57 public telemetry cases used 0.14 seconds
combined. The three slowest cases concerned catalog offers, Azure evaluation
and the catalog gateway. Together they used 5.34 seconds. Review those
inputs at 88. Keep distinct failures even when many cases run quickly.

**Decision at 60.** Continue with 61–70. The default provider tests have
five similar model setups. The Google stream tests contain 15 reductions
over event sequences. Separate the common setup from each expected event
sequence. Include the fallback cancellation path at 70. The later-read
finding from review 10 remains open. All 25 reserve rounds remain.

### Review 70 · 2026-12-12

**61–63.** The [default provider tests](../../test/req_llm/provider/defaults_test.exs)
share the single-message encoder and five setups for the model and context.
The checks cover the complete embedding request, the order of messages,
the tool ID, arguments and result, and the metadata option. Buffered and
streamed usage must agree. Tests check the exact order of text, reasoning
and log probabilities, including cases with empty or missing details.

**Case record.** The former `decodes responses correctly` test ran three
examples in a loop. Each now has its own name and failure report. All
three use the original inputs. The first checks text, token usage and the
stop reason. The second checks the tool ID, name, arguments and finish
reason. The third checks the model, ID and usage when the body omits
them. Two new cases cover a 429 response with a retry delay and schema
output with valid JSON, invalid JSON or only an image. No other case name
from review 60 was removed.

**64–68.** The [Google stream tests](../../test/req_llm/providers/google/interactions_api/streaming_decoder_test.exs)
share the model, event sequence decoder and 86 step definitions. They keep
the separate path with a nil model. They check output order, empty and
repeated summaries, signature ownership, image bytes and annotations.
Search and code execution counts must match at each step and at completion.
An incomplete tool call must emit no tool. The checks for resume, flush,
cancellation and errors retain the original event forms.

A local comparison ran the 31 decoder cases from review 60 and the revised
cases separately. All 178 calls, including nine flushes, matched in order
within each case. The comparison checked the function, arguments, returned
chunks and state. It ignored only generated exception stack traces, which
also differed in two runs of the original cases.

**69–70.** The [request tests](../../test/req_llm/providers/google/interactions_api/request_encoding_test.exs)
use one helper for a single user message. A failed signature check caught
an incorrect change to the history of a conversation. The original
multi-message inputs are intact. Each invalid tool option must raise the
expected parameter error. Two new cases cover file and data URLs, media
types, resolution, stop sequences, tool selection and conflicting reasoning
options.

The new [fallback case](../../test/req_llm/providers/google/interactions_api/fallback_coordinator_test.exs#L114)
uses local HTTP. It checks the first request and the retry after a 404.
It waits for the fallback metadata, cancels before reading the stream,
checks process cleanup and repeats cancellation and close. All 11 cases
in the file passed 11 consecutive runs with seed 173. Focused coverage
reached all three cancellation lines identified at review 60.

| Measure | Start | Review 60 | Review 70 |
| --- | ---: | ---: | ---: |
| Offline passed / excluded | 6,780 / 68 | 6,795 / 68 | 6,802 / 68 |
| Replay passed / skipped | 207 / 18 | 206 / 19 | 206 / 19 |
| Library lines hit with seed 0 | 21,993 | 22,066 | 22,092 |
| Test lines | 141,120 | 139,956 | 139,261 |
| Support lines | 12,029 | 12,483 | 12,483 |

All 198 focused cases passed with seeds 0 and 173. The ordinary run took
32.4 seconds. Replay took 0.5 seconds and kept all 225 selections. The
live billing placeholder remains skipped. All 1,383 public API, 85 extension,
38 provider boundary, two host and 14 suspected defect cases match review
60. The 68 exclusions and six warnings remain.

The full coverage runs took 32.6 and 34.5 seconds. Both matched the ordinary
inventory and hit the same 22,092 of 26,284 library lines. This includes
every baseline line and every line from both seeds at review 60. Of the
26 additional lines since seed 0 at review 60, five are in default decoding,
20 in Google Interactions and one in [stream cancellation](../../lib/req_llm/stream_server.ex#L233).
The last line handles a normal exit while a cancellation call is pending.
The focused fallback run did not hit it. Check this timing condition at 80
before treating it as a stable gain.

All 25 faults in isolated copies failed the intended checks. These included
lost tool metadata, an incorrect retry delay, reversed events, incorrect
signature ownership, changed image bytes, wrong query counts, an extra
tool call after truncation and a missing cancellation. Format and strict
Credo passed for all four edited test files. The diff, file and link checks
passed. Local evidence is in `tmp/test-consolidation/r70/` and
`tmp/test-consolidation/checkpoint-070/`.

**Case cost.** A separate seed 0 run took 34.6 seconds and matched the
ordinary inventory. The fastest 1,000 cases used 61 ms combined. The
5,595 cases below 1 ms used 1.45 seconds combined. The slowest ten used
8.46 seconds. These times overlap and exclude loading and some cleanup.
The four edited files contain 695 fewer lines and seven more cases.
The three slowest cases concern catalog lookup, execution and Azure
evaluation. Review their setup at 88. Keep separate failure reports when
they help locate a defect.

**Decision at 70.** Continue with 71–80. The [Bedrock Converse file](../../test/req_llm/providers/amazon_bedrock/converse_test.exs)
has 24 calls with the same test model, context variable and empty options.
Check which examples can share setup without hiding differences in message
roles, reasoning and guard content. Compare OpenAI routes and stream forms
separately. The slow-reader defect from review 10 remains open. All 25
reserve rounds remain.

### Review 80 · 2026-12-12

**71–72.** The [Converse tests](../../test/req_llm/providers/amazon_bedrock/converse_test.exs)
share message and tool inputs. They check the role, tool name, arguments,
ID, reply and order. Guarded text and images must remain in the user
message. The reasoning tests check each text fragment and its signed
detail. They now send a parsed answer through the encoder and check
the signed text, redacted block and answer in order.

**73–75.** The [Bedrock object tests](../../test/req_llm/providers/amazon_bedrock/structured_output_test.exs)
share buffered and streaming request preparation. They check the selected
route, required fields, order, caller tools and schema. Document tests
check bytes and S3 references. Cache tests check the exact position of a
checkpoint between two tool results. The same six finish reasons now run
through the buffered and streaming parsers. The binary decoder checks
every split between bytes in the example event. It distinguishes invalid
Base64 from invalid JSON.

The 91 Converse cases kept all 137 original calls in order, with the same
inputs, results and errors. The comparison used callback arity and omitted
generated exception stacks. The seven extra calls check reasoning replay
and the six streaming finish reasons.

**76–77.** The [OpenAI request tests](../../test/req_llm/providers/openai_test.exs)
check the endpoint, method, model, message form, streaming flag and token
limits. The tool cases separate a missing choice, an explicit function,
a string and an atom. The [schema tests](../../test/req_llm/providers/openai_structured_output_test.exs)
check both private options and the HTTP body. The encoder consumes the
internal `propertyOrdering` value when it orders the properties. The
encoded schema must omit that value.

**Correction during verification.** The first comparison found a fourth
missing test. An edit put the Chat token limit check under the compaction
case name and lost the rejection check. The library line comparison did
not expose this loss. I restored the original [compaction case](../../test/req_llm/providers/openai_test.exs#L244)
and kept the [token limit](../../test/req_llm/providers/openai_test.exs#L258)
separate. Both now pass and detect independent faults. The results below
are from the corrected files. The earlier results are in
`tmp/test-consolidation/r80/pre-fix/`.

The two OpenAI modules retained all 100 request and encoding calls.
The comparison checked the arguments and the returned method, URL and
body for requests, or the returned value for other calls. It normalized
the temporary OAuth file path, process IDs, references, callback identities
and generated exception stacks. All 129 cases passed on each copy.

**78–79.** A source search found the [stream body function](../../lib/req_llm/providers/openai/responses_api/stream_body.ex)
and its delegate. It found no other direct caller in this repository.
Three [direct tests](../../test/req_llm/providers/openai/responses_api/streaming_test.exs)
cover ID retention and generation, separate reasoning and text, tool
order, arguments, metadata, usage and incomplete output. These checks
do not establish use by an external caller.

The [file tests](../../test/req_llm/providers/openai_files_test.exs) check
a single multipart upload and reuse of the reference without file bytes.
Two new local responses check a missing file and a malformed list. A bad
list with HTTP 200 must return a request error with the response error as
its cause. It must expose no partial list or private file ID.

**80.** The Responses tests share the checks for terminal events and the
WebSocket create message. The continuation case checks both the previous
answer and the new user input with storage disabled. The local WebSocket
server now binds to an available loopback port and reports that port.
Tests restore the previous application settings and API key.

The [concurrent cancellation case](../../test/req_llm/stream_server/core_test.exs#L94)
queues two calls before it lets the server run. Both must return success
and the server must exit normally. This case alone reached
[the pending cancellation path](../../lib/req_llm/stream_server.ex#L233).
It remains separate from cancellation after exit. All 20 selected cases
passed 11 consecutive runs with seed 173.

**Case record.** Three cases used the same input and action as retained
cases. The retained checks now use one request for each scenario.

| Removed case | Retained case and check |
| --- | --- |
| `includes proper headers` | [Bedrock streaming request](../../test/req_llm/providers/amazon_bedrock/streaming_test.exs#L364) checks the signed content type, event stream accept header and authorization. |
| `signs request with AWS SigV4` | The same request checks the signature algorithm, test credential, region and service. |
| `owned websocket sessions stop after HTTP fallback` | [WebSocket close 1009](../../test/req_llm/openai_websocket_test.exs#L468) checks fallback text, completion, one HTTP request and return to the original session set. |

| Measure | Start | Review 70 | Review 80 |
| --- | ---: | ---: | ---: |
| Offline passed / excluded | 6,780 / 68 | 6,802 / 68 | 6,805 / 68 |
| Replay passed / skipped | 207 / 18 | 206 / 19 | 206 / 19 |
| Library lines hit with seed 0 | 21,993 | 22,092 | 22,161 |
| Test lines | 141,120 | 139,261 | 139,241 |
| Support lines | 12,029 | 12,483 | 12,483 |

All 854 focused cases passed with both seeds. The ordinary suite took
32.3 seconds. Replay took 0.5 seconds and kept all 225 selections. The
live billing placeholder remains skipped. All 1,383 public API, 85 extension,
38 provider boundary, two host and 14 suspected defect cases match review
70. The 68 exclusions and six warnings remain.

Coverage took 32.2 seconds with seed 0 and 32.4 seconds with seed 173.
Both inventories matched the ordinary suite. Both hit the same 22,161 of
26,284 library lines and retained every baseline and review 70 hit.
The 69 new hits cover OpenAI files (11), the delegate (one) and the
stream body function and its helpers (57).

All 32 faults in temporary copies failed the intended checks. These included
missing headers, a wrong signature algorithm, a lost tool result, an
incorrect cache position, a lost reasoning signature, wrong routes,
duplicate uploads, leaked file IDs, a second fallback request and an
unexpected session. The nine edited test files passed format and strict
Credo. The diff, source and link checks passed. Local evidence is in
`tmp/test-consolidation/r80/` and `tmp/test-consolidation/checkpoint-080/`.

**Case cost.** A separate seed 0 run took 31.9 seconds. It matched the
ordinary inventory. The fastest 1,000 tests took 58 ms combined and the
slowest ten took 7.61 seconds. The three catalog cases identified at
review 70 again took the most time, 4.27 seconds combined. Case times
can overlap and exclude loading and some cleanup.

**Decision at 80.** Continue with 81–90. The [OpenRouter tests](../../test/req_llm/providers/openrouter_test.exs)
look up the same GPT-4 model 23 times. Share the common setup and keep
the plugin, safety, PDF and usage differences visible. Check the rerank
deadline at 87. Measure the cost of loading and restoring the catalog
separately at 88. The slow-reader defect from review 10 remains open.
All 25 reserve rounds remain.

### Review 90 · 2026-12-12

**81–82.** The [OpenRouter tests](../../test/req_llm/providers/openrouter_test.exs)
share the model specification and PDF setup. Each PDF case checks both
parts in order, the filename and bytes, and the presence or absence of the
parser plugin. A table gives each option, its wire key and the expected
value. The empty request omits all 11 keys. The [Fireworks tests](../../test/req_llm/providers/fireworks_ai_test.exs)
share Kimi request setup. They still check the non-streaming token limit,
the streaming exception, provider overrides and unsupported options.
The metadata check now requires both messages. Other compatible providers
keep their own models. Both versions passed the same 72 cases. A local
comparison matched the arguments and results of all 82 calls to prepare,
build or translate requests. It compared request methods, URLs and bodies
and replaced callbacks with their arity and process IDs with a fixed value.

**83–85.** The [image decoder tests](../../test/req_llm/providers/openai_images_test.exs)
share a response builder and keep separate requested and reported size
checks. A new case checks the order, prompt and count for a URL, an invalid
item and a binary image. [Image stream errors](../../test/req_llm/images/openai_compatible_stream_test.exs)
must produce exactly one terminal error. A [video test](../../test/req_llm/video_generation_test.exs)
now requires exactly two polls for queued then cancelled. The retry case
requires four closed connections and one successful response. The original
failure, completion and timeout checks remain. Speech and transcription
share [event setup](../../test/support/telemetry_events.ex) with an optional
model filter. Each result still has the required struct type and exact field
map. The [audio tests](../../test/req_llm/transcription_test.exs) check the
sent bytes and media type for binary and base64 input. They retain literal
text, whitespace and the single exception after an HTTP 200 parse failure.

**86–87.** Four duplicate cases now share the stronger checks below.
One case changed its group name. All retained cases have the public API tag.

| Previous case | Retained check |
| --- | --- |
| Embedding validates OpenAI embedding models | [Model input formats](../../test/req_llm/embedding_test.exs) checks the exact provider and model for the same string. |
| Embedding works with ReqLLM.model/1 | The same case resolves the catalog struct and requires successful validation. It also checks the tuple. |
| Embedding handles empty list | The empty text list case uses the same model and empty list and requires the specific error message. |
| embed_many/3 rejects non-embedding models | The same assertion now runs under the actual function name, embed/3, in the batches group. |
| OCR omits pages when absent | The [default body test](../../test/req_llm/ocr_test.exs) checks the same input and rejects a pages key, even if nil. |

The new embedding case returns results in reverse index order and checks
that the caller receives vectors in input order. Single and batch failures
check the sent dimensions and the exact mismatch. The OCR extension case
used to stop at an invalid model and ignore the expected media type. It
keeps each error and now checks the full request data URL for PDF, PNG,
JPG, JPEG, WebP and an unknown extension. The [rerank test](../../test/req_llm/rerank_execution_test.exs)
uses one dispatch function. Keep both 600 ms delays and the 1,000 ms
budget. Each delay must fit alone and they must exceed the shared limit
together. The first dispatch and second preparation must occur in order.
A second dispatch fails the test.

**88.** On locked LLMDB 2026.11.6, the [catalog fixture](../../test/support/catalog_fixture.ex)
saves the prior snapshot and options before a legacy load. It registers
cleanup first and restores both through the legacy store when available.
It still loads the real filter or custom offers for each suite. An isolated
failure after two nested changes restored the exact earlier filtered
snapshot and options. A temporary copy without the store API used the
previous default reload and restored the default digest and options.
The installed-model path remains unchanged and unverified.

Three isolated measurements took 1.03–1.34 seconds to load the filter,
3.44–3.66 seconds to reload defaults and about 22 ms to restore a saved
snapshot. The same 216 catalog, routing and evaluation cases took 22.7
seconds before the change and 12.7 seconds after it. They cover offer
availability, invalid answers, order and filtering. Cleanup time is outside
the individual case measurements.

**89–90.** The [tier tests](../../test/req_llm/billing/core_test.exs)
share six rates. They keep both exact cost calculations and add the first
token above the threshold. Checks for 22 cache aliases now distinguish
read counts from write counts. A shared [billing fixture](../../test/support/billing/usage_fixture.ex)
runs buffered and in-process requests and replays stream chunks. The
[replay checks](../../test/req_llm/billing/layers_test.exs) compare input,
output, cache durations and costs. Incomplete durations must remain
unpriced after a stream merge. The [command tests](../../test/req_llm/billing/contracts_test.exs)
check 11 rejection reasons, including missing selections, wildcards,
invalid limits and missing credentials. They only parse recording arguments.
All 91 billing selections passed. The normalization and pipeline filters
each selected and passed ten cases.

**Verification.** Both focused runs passed the same 1,256 cases. The
ordinary run passed 6,805 with 68 excluded in 21.4 seconds. Review 80
took 32.3 seconds with the same count. Four additions offset four merges.
The group removes 393 test lines and adds 91 support lines. There are
138,848 lines in 482 test files and 12,574 lines in 64 support files.
The public API count changed from 1,383 to 1,380. The entries above
account for the difference, including the new order check. The 85 extension,
38 provider boundary, two host and 14 suspected defect cases matched.
The same six warnings remain.

Replay passed 206 and skipped 19 in 0.5 seconds. All 225 selections match
review 80. The live billing placeholder remains skipped. Coverage runs with
seeds 0 and 173 took 21.7 and 22.0 seconds. Both matched the ordinary
inventory and hit the same 22,167 of 26,284 library lines. Every baseline
and review 80 hit remains. Six new hits concern image URLs, invalid items,
standard quality and an error without a message or code.

All 55 faults in temporary copies failed the intended checks. Examples
include an extra video poll, changed audio, wrong document types, a second
batch dispatch, swapped cache counts and incorrect output counts for all
ten billing samples. Formatting and strict Credo passed on all 20 edited
files. Diff, source and link checks passed. Evidence is in
`tmp/test-consolidation/r90/` and `tmp/test-consolidation/checkpoint-090/`.

**Case cost.** A separate seed 0 run passed the same cases in 21.6 seconds.
The fastest 1,000 used 59 ms combined. The slowest ten used 7.74 seconds,
including 4.43 seconds for the three catalog cases. Case times can overlap.
These timings support reducing repeated setup while keeping short examples
that detect distinct failures. They do not establish a fixed run time.

**Decision at 90.** Continue with 91–100. Neither coverage run reached
any of the 307 executable lines in the [generation task](../../lib/mix/tasks/gen.ex).
Check its argument handling and output in isolation. Complete the case,
contract, coverage and quality checks before deciding on reserve work.
The slow-reader defect from review 10 remains open. All 25 reserve rounds
remain.

### Review 100 · 2026-12-12

**91–92.** The [generation command](../../test/mix/tasks/req_llm.gen_test.exs)
can halt the VM. Five cases start separate Elixir processes with a
[local provider](../../test/support/gen_command.exs). A missing prompt and
an unknown provider must exit with status 1. The other three cases require
status 0 and check the chosen model, limit and prompt, streaming without
reasoning text and a JSON object. The parent report cannot measure these
child processes. A separate Erlang cover run measured 68 lines for the
three successful commands. Exclude these hits from the library comparison.

The [model support](../../test/mix/tasks/model_support_test.exs) and
[compatibility](../../test/mix/tasks/model_compat_test.exs) tests share
inputs and keep the date boundary explicit. Missing evidence means
experimental support. A nonzero exit invalidates a passing summary. All
67 task cases passed. Separate invocations returned 0 for missing evidence
and 1 for an invalid switch or unknown operation.

**93–95.** The [provider case](../../test/support/provider_case.ex)
delegates two identical fixtures. Three OAuth suites use the same fixed
[HTTP response](../../test/support/http_adapter.ex). Direct struct matches
require fields even when the expected value is nil. The stream must keep
the original handle and cancel function. The focused run passed 3,474 cases.

The [xAI suite](../../test/req_llm/providers/xai_test.exs) now prepares
each default request once. This updates the decision at 44. Each mode has
its own test. Neither mode runs the other mode's request.

| Old cases | Retained case and assertions |
| --- | --- |
| JSON schema format, parallel calls, tool removal and operation | `requests a strict object schema without tools` checks type, name, strictness, object schema, disabled parallel calls, absent tools and choice, and the operation. |
| Strict tool, forced choice and parallel calls | `requires structured_output in strict mode with parallel calls disabled` checks the named strict tool, function choice and name, and disabled parallel calls. |

The two extra-option requests remain separate. All 54 xAI cases passed.
Of 5,958 parsed test bodies, the two remaining duplicate groups check
token limits and usage for different Inference models. Keep them. None
of the 54 groups of repeated private helper bodies reached 120 characters.
Most return small values or implement separate callback clauses. The scan
compared parsed `do` bodies. It cannot detect every form of duplication.

A source search, including generated and optional suites, found no callers
for `billing_cost/2`, `assert_normalized_response/1`,
`merge_provider_options/2` or `materialize_stream/1` in
[Helpers](../../test/support/helpers.ex). Removed these functions and
three private functions used only by the unused assertion. Kept the shared
structure check. The provider and coverage run passed 3,109 cases. The
225 replay selections and all 312 reads of 242 files matched review 30.
Unselected files can serve other model and operation filters. Kept them all.

**96–97.** All 420 contract cases match the start. The five V2 groups
contain 43, 56, 156, 92 and 57 cases. The separate tag runs passed 1,380
public API, 85 extension, 38 provider boundary, two host and 14 suspected
defect cases. All 17 temporary faults failed in the expected assertions.
They included wrong Bedrock and OpenAI routes, a missing tool call, a
dropped thinking event, a replaced cancel function, a missing nil field,
unexpected provider metadata and ten incorrect xAI request properties.

**98–99.** Both seeds passed the same 3,742 focused cases. The project
quality command passed in the standard development environment. An extra
test-environment run found a map in place of the HTTP context required by
[the billing helper](../../test/support/billing/usage_fixture.ex). The
helper now supplies the HTTP context with the same URL and checks success.
All 192 billing tests passed. Repeated the full checks after this change.

The extra test-environment Dialyzer check is not clean. Rebuilt all 55
original support sources from copies with matching hashes. With the same
390 other modules and the test lookup table, the original and revised
support code have the same eight diagnostics outside unknown functions.
They concern two mock callbacks, VCR replay, two patterns and a missing
callback definition. Unknown function reports rose from 94 to 116.
The runtime exports all 17 distinct functions in those reports, including
ExUnit and the local server dependencies. No warning filters changed.

**100.** The first timing run took 22.8 seconds. The fastest 1,000 cases
used 58 ms combined. The 5,896 cases below 1 ms used 1.53 seconds.
The three synchronous catalog cases used 4.48 seconds. A case time can
overlap other work. No count target follows from these measurements.

| Measure | Start | Review 90 | Review 100 |
| --- | ---: | ---: | ---: |
| Passed / excluded | 6,780 / 68 | 6,805 / 68 | 6,807 / 68 |
| Replay passed / skipped | 207 / 18 | 206 / 19 | 206 / 19 |
| Library lines hit out of 26,284 | 21,993 | 22,167 | 22,167 |
| Test lines | 141,120 | 138,848 | 138,812 |
| Support lines | 12,029 | 12,574 | 12,511 |

The comparison with the start has 39 removed or changed rows and 66
added or changed rows. The case records at 10, 20, 44, 60, 70, 80, 90 and
100 account for the changes. The five output tool cases gained the public
tag. The changed billing placeholder is the only replay difference.
No active replay case was lost. The six warnings remain. Evidence is in
`tmp/test-consolidation/r100/` and `tmp/test-consolidation/checkpoint-100/`.
The earlier full comparison is in `checkpoint-100-pre99/`.

The ordinary runs took 22.8 seconds each with seeds 0 and 173. The two
coverage runs took 22.9 and 23.0 seconds. All four inventories matched.
Both coverage sets include all initial and review 90 hits. Replay took
0.5 seconds. All local documentation links and source checks passed.

**Decision at 100.** Select five reserve items. Count only completed work.
The slow-reader finding remains open. Recheck all acceptance conditions
after these items.

| ID | Evidence before starting | Check |
| --- | --- | --- |
| Item 112 | The Vertex tests exercise successful refresh. The failure path in the [request callback](../../lib/req_llm/providers/google_vertex/auth.ex) has no hit. | Use a local token source. Check the error, retry and header. |
| Item 115 | [Response decoding](../../lib/req_llm/providers/openai/responses_api/stream_decoder.ex) has unexecuted function call delta handlers. | Replay a name and split arguments and check the projected call. |
| Item 116 | The [ZAI tests](../../test/req_llm/providers/zai_test.exs) check history and endpoints. The shared tool choice branches have no hits. | Check both providers and the encoded request. |
| Item 123 | The gateway test loads the same catalog as the gateway harness. Two suites apply the same evaluation filter. | Share the two loads. Compare case names, inputs and time. |
| Item 124 | The [compatibility matrix](../reference/v2-compatibility-matrix/README.md) lists 55 telemetry cases. Its H5 reference now selects a vector count test. | Correct both entries. Run all 57 cases and the three telemetry isolation cases. |

The other 20 triggers have no new actionable evidence. The 24 empty files
and the 19 skips have the explanations at review 30. The timing checks,
fallback routes, extension and billing cases have direct evidence above.
No new selection, order, isolation or cleanup failure requires another
round. Keep the recording and dependency limits in the closing report.

### Closing review · 2026-12-12

**Result.** Completed 105 rounds. Stopped with 20 reserve items unused.
This comparison uses the same working product, dependencies and fixture
files on `release/v2`. No product or fixture changes were necessary.

| Measure | Starting suite | Final suite | Change |
| --- | ---: | ---: | ---: |
| Offline passes | 6,780 | 6,809 | +29 |
| Exclusions | 68 | 68 | Same cases |
| Seed 0 elapsed time | 41.0 s | 19.7 s | 21.3 s less |
| Library lines hit | 21,993 | 22,199 | +206, zero lost |
| Share of 26,284 library lines | 83.7% | 84.5% | +0.8 percentage points |
| Replay passes / skips | 207 / 18 | 206 / 19 | One empty live case classified as skipped |
| Public API tags | 1,378 | 1,380 | +2 |
| Extension / provider boundary | 85 / 38 | 85 / 38 | Same cases |
| Host / suspected defect | 2 / 14 | 2 / 14 | Same cases |
| Warnings in the ordinary run | 12 | 6 | Six unreachable clauses removed |
| Test lines | 141,120 | 138,881 | −2,239 |
| Support lines | 12,029 | 12,543 | +514 |
| Test and support lines | 153,149 | 151,424 | −1,725 |

**Count and cost.** The last timing run passed the same 6,809 cases in
20.0 seconds. The fastest 1,000 used 54 ms combined. Of all passing cases,
5,873 took less than 1 ms each. Together they used 1.56 seconds. The
slowest ten used 7.48 seconds. These times overlap and exclude some setup
and cleanup. The command tests pay for process isolation. Two long timeout
cases need real delays to check the total budget. The focused comparisons
at 41–42, 88 and 123 show where removing repeated work helped. Use repeated
inputs, duplicated assertions and expensive setup to decide what to merge.
Keep a separate failure report for each distinct contract.

**Reserve work and case record.** The five numbers identify the selected
items. The count excludes all other reserve items.

- **112.** The [Vertex credential file case](../../test/req_llm/providers/google_vertex/auth_test.exs)
  now also checks the former expiry margin case with the same 3,600-second
  lifetime, 300-second margin and five-second tolerance. Each file uses
  its own temporary directory. The new case checks the error and cause
  on a failed refresh. It then checks the header after success and reuse
  of the token when another refresh would fail. The two suites passed
  30 cases and excluded eight.
- **115.** The [Responses decoder](../../test/req_llm/providers/openai/responses_api/streaming_test.exs)
  now has one local sequence with two interleaved tool calls. It checks
  names, IDs, order and assembled arguments. All 57 tests passed.
- **116.** The [ZAI suite](../../test/req_llm/providers/zai_test.exs)
  covers two named tool forms on each endpoint. It checks the encoded
  choice, tool, thinking, response format and stream usage. The existing
  buffered case also checks absence of all five optional keys. All six
  cases passed.
- **123.** The catalog gateway protocol case moved from the resolved
  execution suite to the [gateway harness](../../test/req_llm/catalog_gateway_harness_test.exs).
  It uses the same catalog model and checks all four operations. The
  unavailable Azure offer case moved to the [evaluation filter suite](../../test/req_llm/evaluation_filter_test.exs).
  Both filter tests now use one setup. The [Azure fixture](../../test/support/azure_evaluation.ex)
  keeps the original questions, deployment and HTTP rejection. All 30
  names, tags and outcomes matched. The two runs took 6.5 and 6.6 seconds
  before the moves and 3.3 and 3.4 seconds after them, with seeds 0 and 173.
- **124.** Corrected the [telemetry count and H5 links](../reference/v2-compatibility-matrix/README.md).
  The 57 telemetry contracts and all three linked embedding tests passed.

**Acceptance evidence.** Both focused runs passed the same 588 cases.
All 17 new faults in isolated copies failed the intended checks. They
include deletion of each of the four tool events, a wrong credential error,
a bad token, a lost cache entry, incorrect ZAI keys, a wrong gateway route
and an unexpected Azure offer.

Seed 173 took 20.1 seconds. Instrumented runs took 19.3 and 20.0 seconds.
All four runs had identical case inventories. Both instrumented runs hit
the same library lines. These include every initial hit and every hit from
each ten-round review. The last five items added eight hits in Vertex,
21 in OpenAI and three in ZAI. Child process coverage stays separate.

Of the original inventory rows, 42 changed or went away. The final
inventory has 71 added or changed rows. A move, tag or name change appears
on both sides. The [review at 100](#review-100--2026-12-12) accounts for
39 of the original rows. The other three are the expiry merge and two
moves above. All 420 cases in `test/contracts` matched the starting set.
The seven changed public rows are the two model errors, four embedding
cases and one OCR case mapped at 60 and 90. The nine replacement or added
public rows are the renamed embedding rejection, a new vector ordering
check, five output tool tags and two metadata lifecycle cases.

Replay took 0.5 seconds. The same 206 cases executed. The complete set
of 225 selections matched, including repeated tuples. The read trace
matched all 312 reads of 242 paths. All 3,018 fixture files retained
their original hashes. The head commit and all 82 original status entries
remain. The source check found no changes to the working library, Mix
files, configuration or maintainer library. No live provider ran.

The project quality command passed in development. Formatting, strict
Credo, the diff and local links passed. The extra test-environment
Dialyzer comparison has the same eight other diagnostics as the baseline.
There are 117 unknown function reports, compared with 94 initially. The
additional call since 100 is the Azure rejection helper. All 17 distinct
functions exist at runtime. The ordinary run still warns five times about
an unverified GPT-4 model and once about the deliberately invalid options
in the stream planning case.

**Remaining limits.** The original [later-read checks](../../test/contracts/stream_contract_test.exs#L224)
passed 11 consecutive runs. A separate copy with a 50 ms pause after the
consumer releases the peer still receives one extra terminal chunk on
both OpenAI Chat and Anthropic. This reproduces the initial finding at 10.
Keep the assertions in place. A product fix needs separate work. The
locked dependency exercises the legacy catalog path. The installed-model
path, live providers and cases that require new recordings remain unverified.

**Stop decision.** The coverage, selection and failure checks passed.
The remaining repeated test bodies use distinct model recordings. No
other reserve trigger has evidence of a further improvement within this
scope. Stop at 105 of 125. The local evidence is under
`tmp/test-consolidation/`. Use `base/` and `checkpoint-105/` for the
source, case and coverage comparison. Use `r105/` for the two case
difference lists, timing, replay trace, quality and failure runs.

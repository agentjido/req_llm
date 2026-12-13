---
title: Simplify V2 provider architecture
status: complete
last-reviewed: 2026-12-12
---

# Simplify V2 provider architecture

The owner requested a local checkpoint for [the previous work](v2-code-reduction.md)
and 60 checked rounds on `release/v2`. Codex implemented and checked the changes.
The project owner decides whether to accept the result. Keep the new work
local and uncommitted.
Preserve public functions, provider and host behavior, warnings, errors and
coverage. Use recorded traffic and local fixtures. Do not make live calls.

## Work order

1. Check the previous result and commit it. Establish the baseline and map
   the current decisions in rounds 1–10.
2. Check Google Interactions stream transitions in rounds 11–20. Then align
   buffered and streamed response rules in rounds 21–30.
3. Consolidate OpenAI-compatible request construction in rounds 31–40.
   Simplify option translation and routing in rounds 41–50.
4. Remove redundant paths and verify the integrated result in rounds 51–60.

Review after every 20 rounds. Extend only for a measured opportunity that
justifies more changes. Stop at 100 or when further changes add complexity.
Aim for 62,000–63,000 implementation lines, at most 25 clauses above
complexity 10, none above 20 and at least the original library coverage.
Preserving behavior takes priority over size.

## Checkpoint

The local commit is `ac648e89`. The staged and committed tree IDs matched.
The message check passed with a Mix event subscription warning. The tree was
clean after the commit. No remote change was requested.

## Rounds 1–20

| Round | Result | Self-check |
|---|---|---|
| 1 | Reproduce the syntax scan and compare all library sources to the previous coverage input. | Identical scan for 332 files. 64,827 implementation lines and 44 clauses above 10. |
| 2 | Map the 11 complex Google Interactions clauses to lifecycle validation, input encoding and stream processing. | Two lifecycle, three encoder and six stream clauses. The stream module contains 1,284 implementation lines. |
| 3 | Identify which work belongs to the stream and which belongs to the shared decoder. | Inspected start, delta, stop, completion, error and flush paths. The decoder already converts complete steps. Streaming must retain partial data and order. |
| 4 | Establish how wrapped events, plain maps, malformed payloads and terminal markers are recognized. | 360 cases matched on the second run, including stateful and stateless results. |
| 5 | Check start, late start, delta without start and stop precedence. | 1,050 histories reproduced the same trace and final state, including seven invalid input exceptions. |
| 6 | Check status changes, failure, final snapshots, resumes with a snapshot and explicit flush. | 1,800 traces matched. Resume lookup without a snapshot stays in the mocked suite. |
| 7 | Check the current turn boundary and resolved calls independently of the stream. | 400 histories matched for indices, resolved call IDs, buffered chunks and stateless stops. |
| 8 | Keep the event detector separate from the wrapper decoder. Test malformed JSON and unknown event prefixes. | 35 focused tests passed. |
| 9 | Test the precedence of an explicit failure status and the error in the nested interaction. | 36 focused tests passed. |
| 10 | Test the difference between an explicit flush and a completed interaction. Retain the terminal state on repeated delivery. | 115 focused tests passed. |
| 11 | Recognize event names and binary data independently. Preserve the different key precedence for detection and decoding. | 3,610 event cases matched. |
| 12 | Use one index order for steps and built-in tools. Sort integer indices before taking values. | 3,610 event cases matched. |
| 13 | Store completed steps and built-in tools with the same index rule on stop and flush. | 3,610 event cases matched. |
| 14 | Resolve usage from the latest nonempty event, prior raw usage or derived tool counts. Apply this rule at each state transition. | 3,610 event cases matched. |
| 15 | Give step stops a single decision for complete steps, accumulated steps and missing data. Emit metadata with one rule in both decoders. | 3,610 event cases matched. |
| 16 | Update identity, model, format and response metadata once for creation and completion. Keep their status defaults separate. | 3,610 event cases matched. |
| 17 | Move the snapshot decision into one function. Only decode snapshot chunks when no earlier steps were observed. Avoid sorting unused observations. | 3,610 event cases matched. |
| 18 | Select stop fields by step type. Keep streamed summaries and full snapshots distinct. | 3,610 event cases matched. |
| 19 | Make incomplete call handling explicit. Fall back to stop arguments only if the incremental JSON is invalid. | 3,610 event cases matched. |
| 20 | Use the same failure constructor on status and completion. Preserve the different error sources and the original response body. | 760 focused tests passed with 10 exclusions. |

### Review at 20

Continue to round 40. The offline suite passed 6,852 tests with 68 exclusions
and three new tests. Library coverage rose from 21,688/25,462 (85.1779%) to
21,658/25,412 (85.2275%). No unchanged covered line lost coverage.
Implementation lines fell to 64,677 and clauses above 10 fell from 44 to 39.
None exceeded 20. The completion path can select the same turn three times.
Share that result before changing the other providers.

## Rounds 21–40

| Round | Result | Self-check |
|---|---|---|
| 21 | Keep the indexed history after the last user input in reverse order. Read the latest tool results directly from its head. | 7,610 step cases matched. |
| 22 | Select the last turn once at completion. Use its original indices, resolved calls and steps for snapshots and recovery. | 7,610 step cases matched. |
| 23 | Use the same fallback ID for a complete call and a single step, including blank IDs. | 7,610 step cases matched. |
| 24 | Use the complete step decoder for accumulated function calls after validating the name, arguments and signature. | 7,610 step cases matched. |
| 25 | Use one metadata writer for buffered and streamed identity, agent, service tier and environment. | 7,610 step cases matched. |
| 26 | Avoid building a full stream state for a stateless stop. Start metadata with an empty map. | 7,610 step cases matched. |
| 27 | Test recovery of a broken argument fragment from the completed call. Check the ID and signature in the chunk and stored step. | 761 focused tests passed with 10 exclusions. |
| 28 | Assemble each chat choice in one order. Keep the response ID on finish and usage chunks only. Preserve empty reasoning metadata on streams. | 8,073 response cases matched. |
| 29 | Reuse Anthropic event decoding for pings, errors, message deltas and stops. Keep block tracking and start metadata in the stateful path. | 8,073 response cases matched. |
| 30 | Route Responses API events through one set of clauses. Reuse function and built-in call ID rules on item start and finish. | 8,073 response cases matched. |
| 31 | Use the existing GPT-6 effort validator for configuration and request options. Enforce the log probability rule after effort validation. | 3,696 request cases matched. |
| 32 | Separate multi-agent field checks from model and operation restrictions. Keep the original order of errors. | 3,696 request cases matched. |
| 33 | Write the storage flag and previous response ID together. Preserve omitted flags and explicit false for background and WebSocket requests. | 3,696 request cases matched. |
| 34 | Normalize request options once per entry point. Append manual tool outputs to the context input only when present. | 3,696 request cases matched. |
| 35 | Apply the Azure timeout once per model family and retain the top-level thinking option presence rule. | 336 Azure cases matched. |
| 36 | Share the PDF and image extension table across Google and OpenAI. Keep audio, video, document types and unknown defaults specific to the provider. | 4,168 media cases matched. |
| 37 | Resolve Google media types with the shared nonempty string check. Keep direct metadata ahead of nested metadata and URL inference. | 4,168 media cases matched. |
| 38 | Test file type inference through Google request bodies and intercepted OpenAI uploads. Cover uppercase, query strings and different provider defaults. | 1,342 focused tests passed. |
| 39 | Share Anthropic server tool encoding. Preserve the web search and web fetch key sets and their string fallbacks. | 2,700 tool cases matched. |
| 40 | Build the Anthropic tool list in API order. Use a single option precedence rule for server tools and output format. | 1,578 focused tests passed with 8 exclusions. |

### Review at 40

Continue to round 60. The full offline run passed 6,855 tests with 68
exclusions. No prior test was missing. Library coverage reached 21,607/25,344
(85.2549%). `mix quality` passed. The scan found 64,562 implementation lines
and 30 clauses above 10. None exceeded 20. The only loss on previously covered
lines was in `StepHistory.extract_resolved_call_ids/1`. The caller now gets
these IDs with the steps. Keep and test the existing function. An Anthropic
comparison initially differed in 72 error stack traces. The rerun excluded
stack locations and kept the other exception fields. All 8,073 decoder cases
then matched. Next, check options, host routing and Google lifecycle code.
Further line reduction requires more evidence.

## Rounds 41–60

| Round | Result | Self-check |
|---|---|---|
| 41 | Test resolved IDs across parallel calls, a new user turn and complete resolution. Check that only pending calls emit chunks. | 117 focused tests passed. |
| 42 | Read xAI reasoning effort once. Convert the four supported atom spellings only when retaining the option. | 5,502 translation cases matched. |
| 43 | Drop unsupported xAI options with one reducer. Keep warnings in parameter order and preserve the distinction between nil and false. | 5,502 translation cases matched. |
| 44 | Use a DeepSeek effort table for aliases. Preserve binary values, the default omission and conversion errors. | 5,502 translation cases matched. |
| 45 | Check Google thinking options in both namespaces with one rule. Leave explicitly set zero budgets intact on the level path. | 5,724 Google option cases matched. |
| 46 | Keep catalog thinking levels ahead of Gemini family defaults. Separate the level selection from unsupported parameter checks. | 5,724 Google option cases matched. |
| 47 | Handle atom and string namespace keys separately. Use a single schema lookup for strings without creating atoms. | 1,056 namespace cases matched. |
| 48 | Use grouped prefixes to classify hosted models for telemetry. Check catalog family before provider ID and retain separate prefix rules. | 4,284 routing cases matched. |
| 49 | Validate Vertex metadata once before classifying the model. Keep the ID override and OpenAI-compatible fallback specific to Vertex. | 4,284 routing cases matched. |
| 50 | Check the catalog base address by URI fields. Require a single leading slash on paths and preserve operation overrides and distinct errors. | 576 catalog cases matched. |
| 51 | Validate nonempty Google target options in the original order. Keep the separate service tier rule and exact error text. | 5,724 Google option cases matched. |
| 52 | Use one traversal for ordinary assistant content, annotations and provider blocks. Reserve the remaining input for thought matching. | 6,465 input cases matched. |
| 53 | Validate the source of a Google provider block once. Use the content marker to select an inline item or a separate step. | 6,465 input cases matched. |
| 54 | Use one file reference encoder for file IDs and file URLs. Decode data URIs only in URL fields. | 6,465 input cases matched. |
| 55 | Select the Google media type once per URL. Preserve explicit types, document fallback and unknown media without a MIME value. | 6,465 input cases matched. |
| 56 | Separate explicit tool content from raw output conversion. Preserve map wrapping, JSON strings, fallback text and lists. | 6,465 input cases matched. |
| 57 | Keep polling settings together and use one deadline check for the request and the delay. Reset transient retries only on a polling response. | 763 focused tests passed with 10 exclusions. |
| 58 | Test empty final summaries and output, conflicting internal fields, and broken tool fragments without a valid fallback. | 40 focused tests passed. |
| 59 | Confirm that empty Anthropic message starts and OpenAI annotations emit no synthetic metadata, with and without state. | 76 focused tests passed. |
| 60 | Check the remaining uncovered paths in request encoding, polling errors, Vertex routing and catalog validation. Repeat the full checks. | 75 focused tests passed. |

### Review at 60

Stop after 60 rounds. The ceiling is 100. The review found no change large
enough to justify the next 20 rounds. The library has 16 clauses above
complexity 10. Seven are in provider modules. No clause exceeds 16.
The library still has 64,419 implementation lines. Reaching the upper size
guide would require removing another 1,419 lines.

The same three pairs of repeated function bodies remain in the scan. It
compared formatted syntax trees for bodies of at least 140 bytes.
Two pairs are short response adapters. The other pair loads optional
dependencies and reports a different error for each dependency. Sharing
those bodies would save few lines and introduce an extra call or parameter.
Keep them local. Review a larger change only when a specific shared rule
or a measured cost warrants it.

## What changed

- [StepHistory](../../lib/req_llm/providers/google/interactions_api/step_history.ex)
  selects the latest turn and identifies resolved calls.
  [Decoder](../../lib/req_llm/providers/google/interactions_api/decoder.ex)
  converts complete steps for both response paths.
  [Stream](../../lib/req_llm/providers/google/interactions_api/stream.ex)
  tracks partial data, resume state, order and completion.
  For snapshot completion, tracing histories of 1, 100 and 1,000 turns
  showed one call to `slice_latest_turn_with_resolved/1` in each case.
  The checkpoint made three calls in each case.
- The [Interactions encoder](../../lib/req_llm/providers/google/interactions_api/encoder.ex)
  now shares file reference and media rules. It keeps explicit tool result
  content separate from tool output. The [lifecycle code](../../lib/req_llm/providers/google/interactions_api.ex)
  uses a single deadline check before requests and delays.
- The [OpenAI request encoder](../../lib/req_llm/providers/openai/responses_api/request_encoder.ex)
  writes the previous response ID and storage flag together.
  [OpenAI event decoding](../../lib/req_llm/providers/openai/responses_api/stream_decoder.ex)
  shares call IDs across starts and finishes. The
  [Anthropic decoder](../../lib/req_llm/providers/anthropic/response.ex)
  uses the same event handler when the event needs no extra state.
- [Provider options](../../lib/req_llm/provider/options/namespace.ex) keep
  schema keys ahead of canonical option errors. [Vertex](../../lib/req_llm/providers/google_vertex.ex)
  selects the protocol from the model ID first.
  [Telemetry](../../lib/req_llm/telemetry/reasoning.ex) checks catalog
  metadata first. These priorities differ by design.

The [shared media table](../../lib/req_llm/provider/media.ex) contains only
the formats common to Google GenerateContent and OpenAI uploads. Google
Interactions still uses its broader MIME rules. The combined checks at
round 50 passed 2,146 tests with 10 exclusions.

## Verification

The baseline is the committed tree at `ac648e89`. The previous coverage
report contained the same library source. All 23 changed library files were
also compiled from that commit in a separate directory for comparison.
The verification used local fixtures with live calls disabled.

| Measure | Checkpoint | Round 60 |
|---|---:|---:|
| Library files | 332 | 332 |
| Implementation lines | 64,827 | 64,419 |
| Implementation lines in Google Interactions | 4,466 | 4,196 |
| Total library lines | 96,785 | 96,296 |
| Library bytes | 3,163,015 | 3,147,041 |
| Sum of clause complexity above the starting value of 1 | 8,715 | 8,513 |
| Clauses above 10 | 44 | 16 |
| Clauses above 10 in `providers/` | 31 | 7 |
| Highest clause complexity | 18 | 16 |
| Ordinary tests passed | 6,849 | 6,865 |
| Recorded replay cases passed | 206 | 206 |
| Library lines covered | 21,688 / 25,462 | 21,556 / 25,254 |
| Library coverage | 85.1779% | 85.3568% |

The local scan parsed each Elixir file in `lib/`. It excluded blank lines,
comments, documentation, type declarations, callbacks and specifications from
the implementation count. It used Credo complexity per clause.
Library coverage counts executable lines in `lib/` only. The overall Coveralls
percentage also includes test support. It rose from 82.0% to 82.1%.
The first round 60 run found 14 uncovered executable lines in changed
sections. Five added tests covered all of them. No unchanged covered line
lost coverage. The final library has 76 fewer uncovered lines.

- The [test inventory](../../maintainer/test_inventory.exs) retained all
  original cases, outcomes and recorded tags. Sixteen new tests passed.
  The ordinary run and the coverage run kept the same 68 exclusions.
  The 10 changed test files also passed all 232 tests on the checkpoint.
  Recorded replay kept 19 skips. The ordinary runs on both versions emitted
  the same stream test type warning and five unverified model warnings.
- The [request check](../../maintainer/request_work.exs) matched all 32
  request body hashes and call counts. All 439 inspected modules kept their
  original functions, callback names and arities, and struct keys. Three
  functions were added in internal modules. No module was added.
- The local comparison scripts ran 50,190 cases on the original and final
  code. Results matched across all 12 groups. The count includes expected
  errors. The comparisons omit volatile timestamps and exception stack
  locations. The groups overlap. They do not count as ExUnit tests.
- The comparison scripts and raw reports are local files in the ignored
  `tmp/arch/` directory. The permanent regression tests include
  [stream stops](../../test/req_llm/providers/google/interactions_api/streaming_decoder_test.exs),
  [parallel calls](../../test/req_llm/providers/google/interactions_api/response_decoding_test.exs)
  and [file uploads](../../test/req_llm/providers/openai_files_test.exs).

A new polling test initially expected a request error wrapper. The adapter
returns `%Mint.TransportError{reason: :closed}` when retries are disabled.
Both versions returned that error. The corrected assertion now checks the
error and the number of attempts.

Host load was high during the final checks. With six Erlang schedulers the
ordinary run took 135.6 seconds. The checkpoint run took 22.0 seconds with
the default scheduler count. These runs cannot establish a speed change.

### Repeat the repository checks

```sh
export ERL_FLAGS="+S 6:6"
export LIVE=false REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay
MIX_ENV=test mix test --seed 0
MIX_ENV=test mix test test/coverage --include coverage --seed 0
MIX_ENV=test mix coveralls.json --seed 173
elixir -pa '_build/test/lib/*/ebin' maintainer/request_work.exs
ERL_FLAGS="+S 4:4" MIX_ENV=dev mix quality
git diff --check
```

The checks passed. The quality command checked formatting, compilation with
warnings as errors, strict Credo and Dialyzer. The changes remain local and
uncommitted for the owner to review. There was no push or live provider call.

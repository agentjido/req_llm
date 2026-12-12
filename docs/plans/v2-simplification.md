---
title: Simplify ReqLLM V2
status: complete
last-reviewed: 2026-12-12
---

# Do unchanged work once

Completed 60 rounds with reviews at 20, 40 and 60. See the [final review](#review-at-60).

Base `release/v2` at `d8cd9081`. Keep the [V2 compatibility agreement](v2-plan.md#compatibility-shell).
Use the existing checkout, local tests and recorded responses. The project owner
retains public changes, live calls, Git actions and release decisions.

Normalize accepted input at its boundary. Resolve stable facts once per request.
Encode once per protocol. Merge each new report once. Project from those facts
for each caller. Validate new input, changed options and each external entry point.
Keep provider differences explicit. Keep request data out of plan metadata.

## Sequence

| Rounds | Work | Decision at review |
|---|---|---|
| 1–20 | Measure repeated calls and protect edge cases. Reuse prepared input, output contracts and request decisions. | Compare call counts and behavior. Choose the next shared rules. |
| 21–40 | Share structured output construction, protocol rules and provider conversions. | Verify request bodies, errors, tool choice and provider exceptions. |
| 41–60 | Remove repeated usage, response and stream work. Retire superseded internal paths. | Check costs, event order, coverage and remaining work. Stop if further gains lack evidence. |
| 61–80 and 81–100 | Reserve for measured opportunities after review. | Review at 80 and 100 if reached. Never exceed 100. |

Count one independently verified result per round. Use a focused check for
each. Reassess every 20 rounds with full offline tests, fixture replay, coverage,
format, compilation and quality checks. Compare unchanged line hits and inspect
replacements for deleted branches. Preserve all previously passing cases.
Keep each change reversible. Recheck a failed change or undo that change alone.
Do not change a public result to eliminate a difference.

## Baseline

The local seed 0 inventory has 6,809 passing cases and 68 exclusions. The explicit
fixture run has 206 passes and 19 skips. The coverage report matches the source
of all 328 library files. It covers 22,199 of 26,284 executable lines (84.46%).
Keep local logs and comparisons in ignored `tmp/once/`. Use the
[offline inventory procedure](v2-test-consolidation.md#offline-checks).

## Rounds 1–20

| Round | Result and reason | Direct check |
|---|---|---|
| 1 | Added an isolated call counter in `maintainer/request_work.exs`. The local adapter stops execution before HTTP. | 1,000 messages gave 1,000–3,000 validations. Each request merged defaults twice. Google chose its API 11 times. |
| 2 | Compared direct and routed request bodies for four providers with short and long prompts, a system prompt and cleared tools. | All 16 pairs matched byte for byte. The 54 planning and router contract cases passed. |
| 3 | Protected option precedence when provider defaults and an explicit namespace overlap. | 39 namespace and tuple tests passed. The explicit value won and the independent default survived. |
| 4 | Pinned the hosted OpenAI adapters’ schema tool order, required field and forced choice alongside caller tools. | 62 wrapper and output tool tests passed, including buffered and streaming tool loops. |
| 5 | Protected different raw and normalized token priorities, missing counts and zero cost. Kept stream reconciliation cases. | 76 billing, usage and Google decoder checks passed. Corrected a float pattern warning and repeated the check. |
| 6 | Reused the routed context in Generation. Kept file reference checks and direct normalization. | 193 cases passed. All 32 body hashes matched. Routed history saved 1,000 message checks per provider. |
| 7 | Shared OpenAI and Anthropic context handling. Compilation exposed an additional compaction caller. It now uses the same rule. | 441 tests passed after correction. All 32 body hashes matched. |
| 8 | Consolidated four copies of the removed HTTP option check. Retained the existing OpenAI entry point, error and validation order. | 615 option, provider, compaction, extension and planning tests passed. |
| 9 | Unified OpenAI and Anthropic option preparation. Kept operation selection with each provider, including OpenAI image requests. | 632 tests passed, including the stream encoding contract. |
| 10 | Gave buffered and streamed output descriptors one compilation and validation sequence. | 195 generation, router, output, cache and host tests passed. |
| 11 | Shared text planning and cache lookup. Retained different stream replay and buffered cache storage. | 285 tests passed and all 32 request bodies matched. |
| 12 | Unified object setup, schema selection and validation policy. Kept buffered coercion and caching separate from streaming. | 326 generation, stream, output, router, cache and Anthropic checks passed. |
| 13 | Unified text entry and output dispatch. Apply one result policy per execution mode. | 287 cases passed and all 32 request bodies matched. |
| 14 | Combined Google chat and object preparation. The pre-Gemini-3 tool check now runs once per GenerateContent object request. | 652 tests passed. The object trace went from two tool checks to one. Invalid mode still failed before HTTP. |
| 15 | Shared GenerateContent prefill, version and URL processing. Kept the object-only token limits separate. | 696 Google, Vertex, planning and output tests passed. |
| 16 | Returned the validated Google mode to request preparation instead of selecting it again. | 652 checks passed. A text request now made 10 selections on GenerateContent and 11 on Interactions. |
| 17 | Reused the validated mode when checking model-specific thinking levels. | 665 cases passed. The same chat probes made 7 and 8 API selections. |
| 18 | Skipped thinking policy selection when callers provide no reasoning effort. Combined the two explicit override cases. | 665 tests passed. Text mode selections fell to 5 and 6. |
| 19 | Used the known API mode for object tools. Read nested Google options once for all built-in tools and grounding. | 652 tests passed. Both object probes now match the chat counts of 5 and 6. |
| 20 | Let Google request preparation use the protocol and model already selected in RequestPlan. Raw provider calls still resolve and validate their input. | 1,149 focused cases passed. All 32 hashes matched. GenerateContent selected the mode 4 times instead of 11. |

### Review at 20

Continue. The seed 0 run passed 6,812 cases with 68 exclusions. Replay passed
206 with 19 skips. Coverage used seed 173, the same as the base coverage run.
All earlier test identities retained their status. Three checks were added.
Coverage reached 22,178 of 26,243 library lines (84.51%). Uncovered lines fell
from 4,085 to 4,065. No unchanged executable line lost a hit in a source diff.
The number of covered lines fell because the change removed repeated code.
The quality checks passed. Mix needed the local TCP build lock outside the sandbox.

All 32 request bodies matched the baseline. Routed checks per 1,000 messages
fell from 2,000 to 1,000 on OpenAI and Anthropic, and from 3,000 to 2,000 on
Google and Groq. Google mode selections fell from 11 to 4 on standard text.
There are still two namespace and default passes. Guard external callbacks
and changed inputs before attempting to remove them. Check the three remaining
uncovered branches in the moved code. Then share schema tool construction,
response extraction and provider message handling. Keep host-specific policies.

## Rounds 21–40

| Round | Result and reason | Direct check |
|---|---|---|
| 21 | Exercised previously uncovered direct validation paths for legacy object tools, option conflicts and missing HTTP options. | 78 option and routing tests passed. |
| 22 | Replaced two matching hosted OpenAI context-tool implementations with one use of the existing schema tool builder. | 115 wrapper, tool loop, Bedrock and Vertex tests passed. |
| 23 | Shared the hosted OpenAI Chat body and tool choice translation. Vertex retains its model metadata. Bedrock still removes unsupported message names. | 115 adapter and contract checks passed. |
| 24 | Shared synthetic tool creation with the hosted Anthropic adapters. Kept the Anthropic tool choice shape. | 1129 focused tests passed. |
| 25 | Reused the same rule for Converse. Kept its explicit nil tool-list handling in the adapter. | 1129 focused tests passed. |
| 26 | Shared named function choice and insertion between the default and strict OpenAI paths. Kept model-specific token and parallel settings. | 1632 focused tests passed. |
| 27 | Removed xAI and Bedrock Responses copies of strict tool insertion. Retained the different option locations for parallel calls. | 1632 focused tests passed. |
| 28 | Reused capability-based tool choice in Azure. Retained required choice when forced selection is unavailable. | 1632 focused tests passed. |
| 29 | Unified native Anthropic schema conversion, token defaults and operation tagging. Preserved the strict tool error tuple. | 368 focused tests passed. |
| 30 | Shared the root object schema rule for Alibaba and Anthropic. Preserved separate recursive schema transformations. | 368 focused tests passed. |
| 31 | Centralized the schema-tool name, description, callback and strictness. Kept both raising and tuple constructors. | 1632 focused tests passed. |
| 32 | Unified JSON schema extraction for default and Z.AI decoders. Kept first-tool and named-tool fallbacks distinct. | 536 focused tests passed. |
| 33 | Shared the response context merge for default, xAI and Anthropic decoders. Z.AI retains its different behavior for missing context. | 536 focused tests passed. |
| 34 | Shared Gemini message selection and splitting for image, chat and object requests. Chat still controls function history replay. | 653 focused tests passed. |
| 35 | Restored all Gemini metadata in one pass over the encoded history. Fixed a stale variable found at compile time. Tool history uses the original message. | 653 focused tests passed. |
| 36 | Built both metadata indexes in a single pass without two temporary flat lists. Preserved last matching ID precedence. | 653 focused tests passed. |
| 37 | Combined video preparation with indexing. Removed the separate context traversal and retained the original content for signature checks. | 653 focused tests passed. |
| 38 | Unified Gemini function construction for structs and maps. Kept string-key precedence during conversion and atom-key precedence during sorting. | 653 focused tests passed. |
| 39 | Selected and encoded tool media once. Older Gemini models keep sibling media and newer models keep nested media. | 653 focused tests passed. |
| 40 | Reduced role conversion to the two Gemini exceptions and a default. Applied the blank assistant rule only to tool calls. | 653 focused tests passed. |

### Review at 40

Continue to 60. Seed 0 passed 6,814 tests with 68 exclusions. Replay passed
206 with 19 skips. All baseline cases kept their result. The seed 173 report
covers 22,114 of 26,135 library lines (84.61%). It matches all 328 files.
Uncovered lines fell to 4,021. No unchanged executable line lost coverage.
The library has 453 fewer source lines. All 32 request bodies still match
the base. Format, compilation, Credo and Dialyzer passed.

The source comparison flagged 12 uncovered lines in moved or changed code.
Check schema tools, raw Gemini messages, Bedrock and Z.AI before simplifying
usage. A local sample found two cache reads, two cache writes and two checks
of the reported flags for a single normalization. A metadata event triggered
three provider lookups. Compare normalized usage and prices, including invalid
counts and conflicting keys. Then check partial and complete stream events.

## Rounds 41–60

| Round | Result and reason | Direct check |
|---|---|---|
| 41 | Added contract checks for explicit tool choice, callbacks, non-object schemas and nil Converse tools. | 181 focused tests passed. |
| 42 | Verified Z.AI with two competing tool results and JSON text. The response format controls which one wins. | 96 focused tests passed. |
| 43 | Covered raw Gemini tool calls and signed text after media. Checked that blank assistant text stays absent. | 655 focused tests passed. |
| 44 | Pinned nil, zero and invalid alias precedence, plus Gemini presence flags independent of canonical counts. | 276 focused tests passed. |
| 45 | Shared the first non-nil lookup between billing and normalization. Stopped at the first value, including false. Kept different alias priorities. | 276 focused tests and 7,000 usage comparisons passed. |
| 46 | Reused the raw token values to infer presence. Removed redundant string probes already covered by atom lookups. | 276 focused tests and 7,000 usage comparisons passed. |
| 47 | Read each raw cache counter once for both validation and display. Shared the clamp rule and summed write groups directly. | 276 focused tests and 7,000 usage comparisons passed. |
| 48 | Stopped reading nested cache details when an explicit count exists. Preserved prompt-detail precedence and invalid counts. | 276 focused tests and 7,000 usage comparisons passed. |
| 49 | Validated cache write groups against the original group map during normalization. Retained collision detection and invalid values. | 276 focused tests and 7,000 usage comparisons passed. |
| 50 | Constructed and validated reported flags once. Invalid flags still disable pricing and mark both counts as unreported. | 276 focused tests and 7,000 usage comparisons passed. |
| 51 | Removed duplicate atom and string probes for tool and reasoning fallbacks. Retained explicit tools before search requests and sources. | 276 focused tests and 7,000 usage comparisons passed. |
| 52 | Reused normalized compute units and the raw reasoning flag for both billing eligibility and canonical output. | 276 focused tests and 7,000 usage comparisons passed. |
| 53 | Resolved provider pricing keys once per metadata event and reused the incoming metadata. Kept providers without a pricing declaration separate. | 613 focused tests and 7,000 usage comparisons passed. |
| 54 | Detected new pricing facts in the same pass that reconciles atom and string keys. A chunk with usage and facts still triggers one pricing operation. | 613 focused tests and 7,000 usage comparisons passed. |
| 55 | Checked repeated and partial deltas, Unicode, divergent final text, stop-only output and a single terminal event. | 239 focused tests and 6,084 stream comparisons passed. |
| 56 | Matched the emitted prefix and selected the remaining bytes in one operation. Fixed the compiler warning about pinning the size. | 239 focused tests and 6,084 stream comparisons passed. |
| 57 | Returned the unmatched list tail while comparing annotation and media prefixes. Kept the original fallback for reordered items. | 239 focused tests and 6,084 stream comparisons passed. |
| 58 | Collected text, annotations and media in one traversal of each content list. Preserved annotations on non-text items. | 239 focused tests and 6,084 stream comparisons passed. |
| 59 | Built ordered content directly from reverse blocks. Removed the preliminary reversal and per-item lists. | 239 focused tests and 6,084 stream comparisons passed. |
| 60 | Checked for prior summary text only when a thought stop can replace it. Stopped at the first match and removed duplicate merge rules. | 239 focused tests and 6,084 stream comparisons passed. |

### Review at 60

**Stop at 60.** Keep the 100-round ceiling unused. The remaining two option
passes occur at different boundaries. `Operation.resolve/5` resolves caller
options. `Provider.Options` processes adapter options after the context,
operation or schema can change. Google and Groq also accept direct requests.
Skipping checks on every context struct would trust unverified input.
An extension needs evidence that the specific input and defaults are unchanged
across those boundaries, including errors and warnings. The remaining matching
function bodies span at most 14 lines each and include separate pattern clauses.
That scan does not justify another 20 rounds.

| Measure | Base | Round 60 |
|---|---:|---:|
| Library source files | 328 | 328 |
| Library lines, including documentation | 99,195 | 98,643 |
| Library bytes | 3,233,131 | 3,216,074 |
| Groups of matching function bodies | 36 | 28 |
| Function clauses with Credo complexity above 20 | 7 | 5 |
| Credo complexity of Gemini single-message conversion | 34 | 16 |
| Routed message checks per 1,000 messages, OpenAI and Anthropic | 2,000 | 1,000 |
| Routed message checks per 1,000 messages, Google and Groq | 3,000 | 2,000 |
| Google mode selections for a standard text request | 11 | 4 |
| Raw field lookups for one sample report and one metadata event | 87 | 25 |
| Provider declaration lookups for the metadata event | 3 | 1 |

The source scan compares Elixir function bodies rendered with `Macro.to_string/1`.
It counts a group when at least two clauses have identical rendered bodies
of 140 bytes or more. Heads and guards can differ. The measurements show
a reduction in repeated work. They do not establish a latency improvement.

#### Verification

The first full review at round 60 passed 6,822 offline tests. The coverage
comparison identified branches to check. I reproduced the base behavior for a
cache duration collision, reordered or shorter annotation lists and a thought
with no initial text. I added three regression tests and repeated all checks.

| Offline check | Base | Round 60 |
|---|---:|---:|
| Seed 0 passed | 6,809 | 6,825 |
| Excluded | 68 | 68 |
| Explicit replay passed | 206 | 206 |
| Replay skipped | 19 | 19 |
| Covered library lines at seed 173 | 22,199 of 26,284 | 22,114 of 26,100 |
| Library coverage | 84.46% | 84.73% |
| Uncovered library lines | 4,085 | 3,986 |

The final seed 0 run took 28.7 seconds. The seed 173 run passed the same
6,825 tests. All base identities, outcomes and recorded tags remain in the
ordinary, replay and coverage inventories. The 16 additions are regression
tests. No test was removed. Format, compilation with warnings as errors,
Credo, Dialyzer and `git diff --check` passed. Test output includes the
existing invalid input and unverified model warnings.

The library percentages use only files under `lib/`. The overall ExCoveralls
console result is 81.6% and includes other source files. All 328 library
sources matched the report on each side. A line diff found no unchanged
executable line that went from covered to uncovered. The total number of
covered lines fell by 85 as the number of executable lines fell by 184.
Two changed or moved fallback lines have no hits. They handle an unsupported
Google tool call and an empty text block in the Google stream accumulator.
The first had zero hits at the base. The previous empty-list expression in
the second had no separate counter. Normal stream events skip empty blocks
before accumulation. Keep both defensive cases.

#### Reproduction and limits

Run the offline checks from this repository. The request probe uses a separate
VM. It counts calls and stops each request at a local adapter before HTTP.

```sh
export LIVE=false REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay
MIX_ENV=test mix test --seed 0
MIX_ENV=test mix test test/coverage --include coverage --seed 0
MIX_ENV=test mix coveralls.json --seed 173
MIX_ENV=dev mix quality
elixir -pa '_build/test/lib/*/ebin' maintainer/request_work.exs
```

All 32 request body hashes matched the base. Local probes in ignored
`tmp/once/usage.exs` and `tmp/once/stream.exs` used the same isolated VM
command in place of `maintainer/request_work.exs`. The usage sample uses
20 input, 5 output, 4 cache read, 2 cache write and 0 reasoning tokens.
The metadata event supplies the default OpenAI service tier.

For the larger comparisons, the usage probe combined ten possible field
values across three positions in seven layouts. It compared normalized maps,
raw and normalized billing results, and exception types. The stream probe
paired 78 delta lists with 78 final lists. It compared every emitted chunk
and completed step. The hashes matched those from the affected modules loaded
from `d8cd9081` in a separate VM. The probes do not test a live service.

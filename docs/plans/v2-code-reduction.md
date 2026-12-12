---
title: Remove unnecessary V2 code
status: complete
last-reviewed: 2026-12-12
---

# Remove unnecessary V2 code

The owner requested a second campaign on `release/v2`. The first campaign is
in [the previous report](v2-structural-complexity.md). The local checkpoint
is `96cc6d6e`. Codex implemented each step and checked its own work.
The project owner decides whether to accept the result. Keep this campaign
local and uncommitted.

## Work order

1. Verify the checkpoint. Identify redundant rules and their callers.
2. Remove redundant code in small steps. Start with common operations. Then
   check Google, stream processing, options and compatibility, usage and telemetry.
3. Check the affected behavior before the next change. Compare the whole
   result at each 20-round review and check recorded replay at delivery.

Plan 100 rounds with a ceiling of 150. Stop when further changes would add
complexity. A 5–10% reduction in implementation lines is desirable when safe.
Preserve APIs, host and provider differences, errors, warnings and coverage.
Use the Work refactor procedure and offline checks. No paid or live calls.

The initial syntax scan counted 65,887 implementation lines out of 98,009
lines under `lib/`. It excludes blank lines, comments, documentation and
type declarations. There were 54 clauses above 10 in Credo complexity and
12 groups with a matching body of at least 140 bytes. The baseline passed
6,842 tests and 206 replay cases. Library coverage was 22,012 of 25,865 lines.

## Rounds 1–20

| Round | Result | Self-check |
|---|---|---|
| 1 | Removed duplicate Bedrock missing credential text. Kept the separate invalid key error. | 426 focused tests passed. |
| 2 | Checked the AWS credential type once before checking either required field. | 426 focused tests passed. |
| 3 | Removed embedding extraction wrappers. Both modes now use the same malformed response error. Batch results keep index order. | 116 focused tests passed. |
| 4 | Shared nested capability lookup for Google and Anthropic. Exact keys including nil and false have priority over string aliases. | 799 focused tests passed. |
| 5 | Shared the stateful Anthropic thinking delta handler. Kept empty content suppression and key priority. | 232 focused tests passed. |
| 6 | Removed redundant dimension dispatch. Batch validation measures each vector once and stops at the first mismatch. | 116 focused tests passed. |
| 7 | Removed a second copy of the image context and prompt extractor. MiniMax now reuses the checked shared image implementation. | 697 focused tests passed. |
| 8 | Kept one video keyword validation rule for the operation and MiniMax. Kept the nonempty prompt check specific to MiniMax. | 123 focused tests passed. |
| 9 | Kept one invalid options error in the operation module for compaction and reranking. | 49 focused tests passed. |
| 10 | Built tool calls once from matched atom keys, string keys or partial input. Kept the built-in flag and original source metadata. | 630 focused tests passed. |
| 11 | Removed the wrapper around Google token normalization and the second zero usage map. Streaming and ordinary usage share the same fallback. | 6,482 Google usage and model results matched. |
| 12 | Summed valid token details directly. Kept invalid details at zero and the explicit prompt count first. | 6,482 Google usage and model results matched. |
| 13 | Removed a five-argument token helper. Kept candidates ahead of totals, then reasoning alone. | 6,482 Google usage and model results matched. |
| 14 | Counted web search queries without building a combined list. Request pricing still counts one use. | 6,482 Google usage and model results matched. |
| 15 | Eliminated nested usage dispatch. Retained metadata precedence and the fallback for image-only responses. | 6,482 Google usage and model results matched. |
| 16 | Reused the supported thinking levels when choosing the nearest allowed level. Avoided a second capability lookup. | 6,482 Google usage and model results matched. |
| 17 | Grouped equal effort levels and token budgets. Unknown efforts keep their original defaults. | 6,482 Google usage and model results matched. |
| 18 | Grouped the six Gemini model families with the same three thinking levels. Kept the higher Hydrogen limit and suffix matching. | 6,482 Google usage and model results matched. |
| 19 | Parsed Gemini major versions in one place. Kept family matching for version checks and model-only matching for modern parameters. | 6,482 Google usage and model results matched. |
| 20 | Pinned the difference between model family hints and the modern parameter rules. Tested explicit nil and false capability keys. | 700 focused tests passed. |

### Review at 20

The library has 65,705 implementation lines, down 182. Matching body groups fell from 12 to 4. All 6,844 offline tests passed with 68 exclusions. Coverage reached 21,957 of 25,792 library lines (85.131%). All baseline test identities and outcomes remained. The reduced count of exact copies makes shared control flow the next priority. Check message and stream conversion.

## Rounds 21–40

| Round | Result | Self-check |
|---|---|---|
| 21 | Collapsed the four system role matches. Both atom and string keys still count, including messages with both keys. | 2,248 message results matched. |
| 22 | Kept URL resolution in one function for atom and string media records. Missing URLs still produce inspected text. | 2,248 message results matched. |
| 23 | Matched data URIs before remote files. Shared the HTTP, HTTPS and Cloud Storage handling. Preserved malformed data messages. | 2,248 message results matched. |
| 24 | Removed duplicate inline data construction for legacy file bytes and data URLs. Both routes share the output shape. | 2,248 message results matched. |
| 25 | Reused the optional map field rule to omit absent and generic file types. Left MIME hints ahead of URL inference. | 2,248 message results matched. |
| 26 | Moved nested tool media selection into the tool result path. Ordinary messages no longer test two media defaults. | 2,248 message results matched. |
| 27 | Simplified role and content lookup for messages. Retained explicit nil and atom key priority. | 2,248 message results matched. |
| 28 | Removed a second branch over reasoning details. Only nonempty lists require ordering. | 2,248 message results matched. |
| 29 | Removed a temporary list of call ID and index pairs. The final duplicate ID still controls result order. | 2,248 message results matched. |
| 30 | Shared media type lists for tool parts. Kept string-only decoding for string keys and removed the redundant empty role case. | 664 focused tests passed. |
| 31 | Replaced seven Gemini event branches with independent content, usage, finish and grounding rules. Usage alone ends a stream. Empty parts with usage do not. | 4,688 stream results matched. |
| 32 | Kept raw finish reasons and optional messages on the first candidate without searching the event a second time. | 4,688 stream results matched. |
| 33 | Checked for Interactions events once on initial state. Kept nil and empty history distinct and retained stateless handling of later mixed events. | 4,688 stream results matched. |
| 34 | Handled text and function parts separately. Preserved signed empty text, thought signatures and text precedence. | 4,688 stream results matched. |
| 35 | Generated a call ID only when the event omitted it. Made the existing malformed part error explicit. | 4,688 stream results matched. |
| 36 | Removed separate JSON array start, buffer and initialization helpers. Examined the combined buffer once and retained the SSE fallback. | 4,688 stream results matched. |
| 37 | Shared JSON container entry checks. Reversed completed events directly onto pending terminal events. | 4,688 stream results matched. |
| 38 | Moved Bedrock delta selection out of envelope parsing. Read the delta once. Preserved text, reasoning, tool and citation priority. | 4,688 stream results matched. |
| 39 | Reused the Bedrock response metadata reader for streaming. Kept cache details and skipped empty metadata. | 4,688 stream results matched. |
| 40 | Shared Bedrock tool use construction across tool structs and map inputs. Kept strict JSON decoding for struct arguments. | 1,194 focused tests passed. |

### Review at 40

All 6,844 offline tests passed with 68 exclusions. Library coverage reached 85.141% (21,912 of 25,736). The library has 65,527 implementation lines, 97,582 total lines and 3,187,193 bytes. There are 50 clauses above complexity 10, none above 20 and three matching body groups. Continue with shared response and request paths. Check malformed events and provider errors separately.

## Rounds 41–60

| Round | Result | Self-check |
|---|---|---|
| 41 | Select web sources in one pass. Keep missing and explicit null titles distinct. | 2,304 buffered response results matched. |
| 42 | Read raw finish data from the same candidate once. | 2,304 buffered response results matched. |
| 43 | Build chat content once. Only text parts remain when there are no thoughts or calls. | 2,304 buffered response results matched. |
| 44 | Share the Google response envelope and fallback choices across object and chat modes. | 2,304 buffered response results matched. |
| 45 | Remove nested matching for reasoning details in the first choice. Keep the list guard. | 2,304 buffered response results matched. |
| 46 | Use the common optional map insertion for both Google JSON keys. | 664 focused tests passed. |
| 47 | Report invalid Google response shapes through one error constructor. | 112 focused tests passed. |
| 48 | Decode retrieved and cancelled interactions with the same model and context rules. | 112 focused tests passed. |
| 49 | Keep method, suffix, operation and error text together for each lifecycle action. Share validation and HTTP handling. | 112 focused tests passed. |
| 50 | Prepare the interaction ID with the path before the first request. Preserve the same options on the version retry. | 664 focused tests passed. |
| 51 | Use the common provider check for Azure model resolution. | 192 Azure request results matched. |
| 52 | Use the shared private request fields for Azure evaluation and generation. | 192 Azure request results matched. |
| 53 | Build Azure evaluation requests with the shared HTTP builder. Apply custom headers last. | 192 Azure request results matched. |
| 54 | Use the HTTP builder for all Azure transport options and hooks. Retain Azure header order. | 192 Azure request results matched. |
| 55 | Reuse the resolved Azure model family for timeout selection and combine equal timeouts. | 192 Azure request results matched. |
| 56 | Resolve each Azure request target at the existing credential check. Use that target for the five request types. | 192 Azure request results matched. |
| 57 | Centralize Azure image model validation and dispatch after the provider check. | 192 Azure request results matched. |
| 58 | Use one image request path for Azure. Keep stream validation order, input context priority and multipart behavior. | 192 Azure request results matched. |
| 59 | Reuse the provider validator for Copilot and Bedrock. Verify all Azure request paths. | 982 focused tests passed. |
| 60 | Add a permanent check for source order, missing URIs and null versus absent titles. | 1,127 focused tests passed. |

### Review at 60

All 6,845 offline tests passed with 68 exclusions. Library coverage reached 85.154% (21,876 of 25,690). The library has 65,261 implementation lines, 97,289 total lines and 3,177,927 bytes. There are 49 clauses above 10, none above 20, and three matching body groups. The quality check passed. The first Azure comparison found 80 differences. Each difference was in the exception stack trace. Excluding that field left 112 successful and 80 error results that matched. Continue with repeated option rules and internal adapters. Keep specific provider validation, warnings and option precedence.

## Rounds 61–80

| Round | Result | Self-check |
|---|---|---|
| 61 | Share the OpenRouter and Zenmux effort translation. Keep unknown values including the atom max. | 2,346 option and routing results matched. |
| 62 | Use the same field table to migrate legacy OpenRouter names and emit the wire fields. Keep warning order. | 2,346 option and routing results matched. |
| 63 | Remove the empty warning list and duplicated top-k return logic. Preserve warnings for legacy options. | 2,346 option and routing results matched. |
| 64 | Apply Zenmux direct and provider options with a single precedence rule. | 2,346 option and routing results matched. |
| 65 | Use one stream usage flag for OpenAI Chat, Zenmux and OpenRouter. | 2,346 option and routing results matched. |
| 66 | Use the existing tool conversion for named functions. Keep OpenRouter auto removal and tuple handling. | 2,346 option and routing results matched. |
| 67 | Align encoded messages once per transform. Keep atom key priority, string fallback and length mismatch behavior. | 2,346 option and routing results matched. |
| 68 | Normalize provider options once per OpenAI Chat request. Keep embedding and token processing separate. | 2,346 option and routing results matched. |
| 69 | Remove single-use OpenAI field wrappers. Keep top-level options first for audio and service tier. | 2,346 option and routing results matched. |
| 70 | Use the same stream usage flag for Azure OpenAI. Check translated requests across all four providers. | 1,452 focused tests passed. |
| 71 | Build the WebSocket response.create frame and HTTP fallback metadata in one place for Codex and OpenAI. | 725 focused tests passed. |
| 72 | Share WebSocket option cleanup. Keep the Codex model ID and the OpenAI provider model ID separate. | 725 focused tests passed. |
| 73 | Use the existing unsupported operation error for xAI and Zenmux embeddings. | 119 focused tests passed. |
| 74 | Build the Superlinked score items once for direct and option inputs. | 36 focused tests passed. |
| 75 | Share rerank input processing, authentication and transport. Leave path encoding and JSON ordering with each provider. | 132 focused tests passed. |
| 76 | Share token response decoding, expiry conversion and blank checks. Keep OpenAI account extraction and Anthropic prechecks. | 72 focused tests passed. |
| 77 | Use one OAuth refresh response handler. Preserve each request encoding and its provider name in errors. | 72 focused tests passed. |
| 78 | Share the cache rule for system and message blocks. Leave existing control keys, including explicit nulls, in place. | 5,880 cache results matched. |
| 79 | Apply the message offset directly to the list. Out-of-range offsets, missing messages and empty lists stay unchanged. | 5,880 cache results matched. |
| 80 | Use a negative list index for the last non-deferred tool. Preserve cache metadata and skip deferred tools. | 804 focused tests passed. |

### Review at 80

All 6,845 offline tests passed with 68 exclusions. Library coverage reached 85.184% (21,785 of 25,574). The library has 64,990 implementation lines, 96,968 total lines and 3,167,929 bytes. There are 46 clauses above 10, none above 20, and three matching body groups. The quality check passed. Continue to 100 for telemetry, usage, billing and targeted regression checks. Retain the different behavior of strict schemas, token limits, option precedence and authentication. More generic adapters would hide these differences.

## Rounds 81–100

| Round | Result | Self-check |
|---|---|---|
| 81 | Build reasoning mode, normalized budget and explicit signal flags in one function for all nine contracts. | 21,384 telemetry results matched. |
| 82 | Evaluate positive and zero budgets once. Keep explicit disable ahead of enable. | 21,384 telemetry results matched. |
| 83 | Read requested effort from direct and nested options through the same lookup. | 21,384 telemetry results matched. |
| 84 | Normalize OpenAI effort signals once for both option input and the actual body. | 21,384 telemetry results matched. |
| 85 | Use one Zenmux depth and enable rule for requested and effective reasoning. | 21,384 telemetry results matched. |
| 86 | Use the same Anthropic type and budget rules for the platform fields and the top-level body. Preserve adaptive effort. | 21,384 telemetry results matched. |
| 87 | Use one boolean signal rule for Alibaba and one string toggle rule for other providers. Keep false distinct from absent. | 21,384 telemetry results matched. |
| 88 | Share effort and budget handling for OpenAI and Google. Accept only the original four Google thinking levels. | 21,384 telemetry results matched. |
| 89 | Remove unreachable merge cases for modes other than enabled or disabled. Preserve explicit disable priority. | 21,384 telemetry results matched. |
| 90 | Keep one disabled effective state for new and reset telemetry. Verify all affected hosts. | 1,523 focused tests passed. |
| 91 | Declare the six cache format markers once. Accept atom and string spellings even with a null value. Give explicit OpenAI details priority. | 12,325 usage and billing results matched. |
| 92 | Read cached token aliases in order and stop at the first non-null value, including false. | 12,325 usage and billing results matched. |
| 93 | Keep a single nonnegative integer check for normalized token counters and billing. Leave fractional non-token meters alone. | 12,325 usage and billing results matched. |
| 94 | Share cache group key collision and value validation across usage and billing. Keep TTL translation and sum checks at their current stages. | 12,325 usage and billing results matched. |
| 95 | Remove duplicate fallback logic for missing totals. Use the existing optional-field helper for compute units and reported cost. | 12,325 usage and billing results matched. |
| 96 | Check both spellings of each separate cache counter. Cover absent values and conflicting OpenAI details. | 467 focused tests passed. |
| 97 | Check cache offsets and the preservation of explicit null or false cache fields on system and message blocks. | 201 focused tests passed. |
| 98 | Check legacy option replacement and the order of the deprecation and OpenAI warnings. | 635 focused tests passed. |
| 99 | Read the Anthropic thinking type once and remove the temporary effort binding. Construct disabled telemetry fields together. | 21,384 telemetry results matched. |
| 100 | Test conflicting reasoning controls. Check explicit disable, numeric zero and an adaptive hosted response. | 468 focused tests passed. |

### Review at 100

Stop at 100 rounds. The local changes remove 1,060 implementation lines
(1.61%). The largest reductions are in reasoning telemetry (126 lines),
Azure request preparation (108) and Google stream decoding (99). The work
did not reach the suggested 5–10% reduction. The three remaining groups
of matching bodies use different provider response builders, reduction
functions or dependency errors. Sharing them would require more parameters
or callbacks for very little reduction. Keep the separate host rules.

| Measure | Local checkpoint `96cc6d6e` | Local result |
|---|---:|---:|
| Files under `lib/` | 332 | 332 |
| Implementation lines | 65,887 | 64,827 |
| All library lines | 98,009 | 96,785 |
| Library bytes | 3,199,168 | 3,163,015 |
| Function and macro clauses | 9,866 | 9,839 |
| Sum of clause complexity above a base of one per clause | 8,949 | 8,715 |
| Clauses above complexity 10 | 54 | 44 |
| Clauses above complexity 20 | 0 | 0 |
| Groups of matching bodies | 12 | 3 |
| Covered executable library lines | 22,012 of 25,865 | 21,688 of 25,462 |
| Uncovered executable library lines | 3,853 | 3,774 |
| Library line coverage | 85.103% | 85.178% |
| Offline tests passed | 6,842 | 6,849 |
| Offline tests excluded | 68 | 68 |
| Recorded cases passed | 206 | 206 |
| Recorded cases skipped | 19 | 19 |

The scan used Credo cyclomatic complexity on each function and macro clause.
It compared bodies of at least 140 bytes after rendering parsed Elixir syntax
with `Macro.to_string/1`. It excludes heads and guards from the body comparison.
The size figures use source files. They do not measure a compiled application
or a package download.

## Verification and limits

The first full run after round 100 had one failure. The stream metadata test
used three 30 ms sleeps with a 50 ms timer. This left little time for a busy
scheduler. The test now waits for the metadata caller to register. After each
of two content events it sends the previous timeout token and checks that a
new finite timer is active. It still requires successful completion and the
original finish reason. The server implementation did not change. The test
passed 11 consecutive runs and both subsequent full runs.

The ordinary suite used `mix test --seed 0`. All 6,849 tests passed in 22.0
seconds after exclusions. The recorded suite used
`mix test test/coverage --include coverage --seed 0`. All 206 passing cases also
passed in the ordinary suite. The coverage suite used `mix coveralls.json --seed 173`. All
three ran with `LIVE=false`, `REQ_LLM_FIXTURES_MODE=replay` and
`REQ_LLM_BILLING_MODE=replay` in the test environment. No live provider
calls were made.

- Seven tests were added. No baseline entry changed its identity, tags or
  result. The test output retained the existing warnings for the unverified
  model and the stream argument type.
- No unchanged library line identified by the comparison lost coverage.
  Forty lines in changed blocks had no hit in the coverage run. Examples
  include malformed Google media, Bedrock deltas and fallback responses.
  The comparison matches lines within each file. It cannot prove that all
  error paths are equivalent. The total Coveralls display was 81.9% for
  both runs when support files were included.
- All 439 inspected modules kept their existing exported functions, callback
  names and arities, and struct keys. Twelve shared internal functions became
  available to other modules. No new library module was needed.
- All 57,849 local comparison cases matched their results before the relevant
  changes. The cases covered Google messages, streaming, buffered responses,
  Azure requests, option translation, prompt caching, telemetry and billing.
  The Azure comparison excluded stack traces. The comparison inputs were generated
  separately from ExUnit. A separate rerun of the previous campaign's
  12,203 comparison cases also matched. The two sets overlap.
- All 32 request samples in `maintainer/request_work.exs` kept the same body
  hashes and measured call counts. Development `mix quality` passed formatting,
  compilation with warnings as errors, strict Credo and Dialyzer. The Git
  whitespace check passed.

The second campaign is complete and returned for owner review. It changes
41 library files and seven test files. This report is the only new file
in the Git status output. All work after the checkpoint remains local and
uncommitted.

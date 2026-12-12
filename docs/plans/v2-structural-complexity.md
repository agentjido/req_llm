---
title: Reduce structural complexity in ReqLLM V2
status: complete
last-reviewed: 2026-12-12
---

# Reduce structural complexity in ReqLLM V2

Start at `7bd25150` on `release/v2`. Keep this work local. Preserve supported
behavior, extension callbacks, error and warning policies, prices and coverage.
Use recorded fixtures. Keep protocol rules separate from host policies.

## Plan

Each round must establish a specific finding, simplify a rule or verify a
distinct contract. Record evidence for each round. Review every ten rounds.
Stop at 100. Measure complexity and size without setting a deletion target.

| Rounds | Scope |
|---|---|
| 1–10 | Establish costs, compatible behavior and exceptions. |
| 11–20 | Share Responses events and state rules across hosts. |
| 21–30 | Simplify schema conversion and tool definitions. |
| 31–40 | Separate billing eligibility from calculations. |
| 41–50 | Reduce repeated Google history and option handling. |
| 51–60 | Share provider protocol conversions. |
| 61–70 | Share transport and fixture behavior. |
| 71–80 | Consolidate option handling and input checks. |
| 81–90 | Simplify provider declarations and common operations. |
| 91–100 | Check compatibility, remove proven redundancy and verify the candidate. |

Use the [preceding verified inventory](v2-simplification.md#review-at-60).
The base has 6,825 offline passes, 68 exclusions, 206 replay passes and 19 skips.
Library coverage is 22,114 of 26,100 executable lines (84.73%). The local
comparison data is in ignored `tmp/structure/` and `tmp/once/check60/`.

## Rounds 1–10

| Round | Decision or change | Check |
|---|---|---|
| 1 | Measured source and branch counts again. Five clauses exceed 20 in Credo complexity. | The syntax scan matched all 328 files, 98,643 lines and 3,216,074 bytes. |
| 2 | Distinguished shared rules from matching clause bodies. A matching body alone does not prove the guards are equivalent. | Found 28 groups with the same body of at least 140 bytes. Checked the transport and option duplicates in source. |
| 3 | Traced Responses dispatch from OpenAI, Codex, Azure, Bedrock, Meta and xAI. Kept the host entry points. | A single text delta called agent attribution twice in the stateful decoder. |
| 4 | Captured standalone and stateful Responses output, including phases, tool data and malformed events. | 4,995 results across three model providers. No exceptions. |
| 5 | Compared root, nested and direct Nimble conversions plus four tool formats. Nested fields require a type. Root fields have a default. | 648 schema results including 27 errors and 36 tool results. |
| 6 | Recorded text, image and missing price outcomes through the diagnostic billing API. | 3,645 cases. 115 priced and 3,530 unknown. |
| 7 | Measured repeated history searches when Google tool results lack names. | 450 request outcomes including 89 errors. The 1, 10 and 100 call samples used 4, 13 and 103 list reversals. |
| 8 | Captured function exports, callback names and struct keys for compatibility checks. | 435 modules. Counted 41 protocol declarations and 9 builder declarations. |
| 9 | Replayed direct and routed requests. Kept the two provider option boundaries. Both locations for the stream alias have the same precedence. | All 32 request hashes and call counts matched the prior review. |
| 10 | Verified fixture replay, stream transport, options and host contracts before editing. | 303 focused tests passed. |

### Review at 10

Start with the repeated attribution and event selection. Preserve the two
stateful tool completion exceptions and the standalone callback. For each
comparison use the base result hash, including errors. Repeat focused tests
after the changes. Keep a separate measurement for repeated work.

## Rounds 11–20

| Round | Decision or change | Check |
|---|---|---|
| 11 | Applied multi-agent attribution once after stateful decoding. Kept the standalone callback intact. | 4,995 Responses cases matched. |
| 12 | Selected the event type once. Both entry points now use the same precedence for the header and data fields. | 4,995 Responses cases matched. |
| 13 | Shared the reasoning delta handler across all three event names. Empty deltas and completion markers stay silent. | 4,995 Responses cases matched. |
| 14 | Unified stream failure metadata while retaining separate nested and top-level error priorities. | 4,995 Responses cases matched. |
| 15 | Used one initial state for nil or partial stream state. Preserved caller fields, including nil values. | 4,995 Responses cases matched. |
| 16 | Combined the added and completed item tracking rules. Both keep string and atom item keys. | 4,995 Responses cases matched. |
| 17 | Centralized checks for prior tool calls, fragments and text in one index lookup. Kept standalone decoding stateless. | 4,995 Responses cases matched. |
| 18 | Constructed all tool argument chunks in one place. Preserved the different wire index rules and suppression of duplicate arguments. | 4,995 Responses cases matched. |
| 19 | Computed item metadata once. Used the same tool call constructor for completed calls and partial deltas. | 4,995 Responses cases matched. |
| 20 | Gave the stream state sole ownership of the built-in call key list. Regrouped clauses after compiler warnings and kept name validation before metadata processing. | 1221 focused tests passed. |

### Review at 20

The 4,995 response results matched after formatting. Fixed call IDs and normalized only the two clock fields. One delta now invokes attribution once. The two files lost 119 lines in total. Continue with the two object-schema paths and the different root and nested field rules.

## Rounds 21–30

| Round | Decision or change | Check |
|---|---|---|
| 21 | Grouped scalar Nimble types by their JSON representation. Preserved integer minima and the unknown type fallback. | 708 schema results matched. |
| 22 | Separated enum conversion from field conversion. Ranges keep their limits and other enumerable structs keep their fallback. | 708 schema results matched. |
| 23 | Combined object construction for root and nested fields. Preserved strict type lookup and required flags in nested schemas. | 708 schema results matched. |
| 24 | Shared union variant conversion and preserved nullable single types, enum values and variant order. | 708 schema results matched. |
| 25 | Shared the Zoi description rule for six supported types. Other structs still use the generic conversion. | 708 schema results matched. |
| 26 | Produced ordered property names and nested Zoi metadata together. Converted each field name once. | 708 schema results matched. |
| 27 | Removed the final recursive walk over an already normalized Zoi tree. Kept normalization for unknown nested types. | 708 schema results matched. |
| 28 | Shared strict mode and function parameter construction across OpenAI and Anthropic. Kept provider extensions in Anthropic. | 708 schema results matched. |
| 29 | Reused the strict tool definition for Converse. Retained its nested input schema and the separate Google format. | 708 schema results matched. |
| 30 | Used one formatter for Zoi errors in schema validation, evaluation and Cohere embeddings. | 1849 focused tests passed. |

### Review at 30

All 708 schema results matched after formatting. The Zoi probe uses ordered fields because map enumeration varied across clean VMs. The library now has 212 fewer lines. Price checks must preserve invalid, absent and zero values separately.

## Rounds 31–40

| Round | Decision or change | Check |
|---|---|---|
| 31 | Validated all five token counters with one rule. Kept the strict integer requirement for each count. | 3,645 billing results matched. |
| 32 | Unified the required input and output checks. An omitted optional meter remains valid, and a non-boolean flag fails. | 3,645 billing results matched. |
| 33 | Derived prompt and uncached input together from a single cache policy decision. Negative computed input still fails. | 3,645 billing results matched. |
| 34 | Separated image-only model eligibility from detailed counts. Preserved the no-modality return for ordinary text billing. | 3,645 billing results matched. |
| 35 | Validated image output details in one place. Omitted details use the aggregate count. Explicit invalid details still fail. | 3,645 billing results matched. |
| 36 | Partitioned selected rates and modifiers in one traversal. Used the rate list for billability without appending unresolved entries. | 3,645 billing results matched. |
| 37 | Stopped at the first missing price and retained the original diagnostic order. Reused selected keys when checking active components. | 3,645 billing results matched. |
| 38 | Removed intermediate activity lists. Collected selected and active meter keys together and kept duplicate-rate checks. | 3,645 billing results matched. |
| 39 | Used binary matching for token component prefixes and legacy cache aliases. Kept the component meter as the fallback. | 3,645 billing results matched. |
| 40 | Skipped the extra scan for billable rates when there are no unresolved modifiers. Retained errors for relevant unresolved charges. | 369 focused tests passed. |

### Review at 40

The billing digest matched 3,645 cases. The independent 7,000-case usage comparison also matched. Four of the original five clauses above 20 are now below that threshold. The provider macro remains. Next check the Google tool name rule before replacing the history search.

## Rounds 41–50

| Round | Decision or change | Check |
|---|---|---|
| 41 | Pinned result name precedence for repeated IDs, duplicate calls in the same turn and explicitly named results. | 23 focused tests passed. |
| 42 | Indexed assistant calls by ID once per tool history. Later messages win and the first call in each message wins. | 707 Google cases matched. |
| 43 | Shared the encoding of leading and trailing thoughts. Removed two intermediate lists and kept signature-only steps. | 707 Google cases matched. |
| 44 | Used one key for each singleton tool and one per named MCP server. Preserved explicit declarations and unnamed servers. | 707 Google cases matched. |
| 45 | Built one allowed-tools choice for both nested and top-level names. Nested choice still wins. | 707 Google cases matched. |
| 46 | Normalized string and atom mode aliases through a single map. Preserved the original input in invalid mode errors. | 707 Google cases matched. |
| 47 | Shared Google search tool construction. Preserved explicit search types before grounding and retained disabled flags. | 707 Google cases matched. |
| 48 | Removed an unnecessary OpenAI tool wrapper when encoding Google function tools. Used the same schema converter directly. | 707 Google cases matched. |
| 49 | Combined system message extraction and blank removal without changing the prompt fallback. | 707 Google cases matched. |
| 50 | Reused the source message list for splitting and lookup. The same rule decides when to index names and when to use them. | 659 focused tests passed. |

### Review at 50

Keep the index for unnamed results. With 1, 10 and 100 results the reversal count fell from 4, 13 and 103 to 3 in each case. All 707 comparisons matched. The midpoint run passed 6,826 tests and 206 replay cases with 68 exclusions and 19 skips. After five more regression tests and a lint correction, the coverage run passed 6,831 tests. Library coverage reached 22,046 of 26,012 lines (84.753%). No previously covered unchanged line lost coverage. Quality passed. Check the ignored call branch and image formats next.

## Rounds 51–60

| Round | Decision or change | Check |
|---|---|---|
| 51 | Built both Google image responses with one assistant message, ID generator and context merge. Kept their usage rules separate. | 680 image cases matched. |
| 52 | Reused image response construction for OpenAI-compatible hosts. Kept their format, size class, context and token accounting. | 680 image cases matched. |
| 53 | Shared generated image counts and request lookup for MiniMax and xAI. Only MiniMax uses the returned ID. | 680 image cases matched. |
| 54 | Resolved model IDs and mapped media options once for image and video requests. Kept the image-only unknown model fallback. | 680 image cases matched. |
| 55 | Used the OpenAI image item decoder for xAI. Retained xAI PNG handling and base64 priority over a URL. | 680 image cases matched. |
| 56 | Decoded revised prompt metadata once for URL and binary image parts. Ignored non-string prompts. | 680 image cases matched. |
| 57 | Shared image format conversion. Preserved explicit wire strings and the MiniMax base64 default. | 680 image cases matched. |
| 58 | Put string, integer and boolean field filters in one media module. Kept the existing video functions callable. | 680 image cases matched. |
| 59 | Filtered invalid MiniMax entries during decoding. Removed the extra traversal of the combined list. Kept URLs before binary images. | 680 image cases matched. |
| 60 | Used the existing content part constructors for Google, MiniMax and OpenAI-compatible image bytes and metadata. | 693 focused tests passed. |

### Review at 60

Keep one image response builder and the typed media field filters. All 320 response and 360 request comparisons matched after formatting, including 56 errors. The comparison normalized only generated image IDs. Keep model selection, image type detection and error messages specific to each protocol. Move to stream lifecycle rules. The ignored Google call case still needs a check.

## Rounds 61–70

| Round | Decision or change | Check |
|---|---|---|
| 61 | Moved replay path selection into Streaming.Fixtures for both clients. Preserved the no-fixture result when test support is absent. | 274 focused tests passed. |
| 62 | Used one test module lookup for capture and replay. Kept separate defaults and the configured capture backend. | 274 focused tests passed. |
| 63 | Handled exactly four expected shutdown exits at one stream server boundary. Kept strict event delivery available. | 274 focused tests passed. |
| 64 | Finished buffered HTTP errors once, including transport failures after an error status. | 132 focused tests passed. |
| 65 | Shared the stream receive timeout fallback for ordinary chat, lazy streams and WebSocket reads. Kept explicit timeouts and thinking mode. Replaced a timing race with a stale timer signal and verified actual expiry. | 304 focused tests passed. |
| 66 | Applied the fallback to Google, xAI and Anthropic. Retained the Anthropic 120 second default and the provider-specific thinking checks. | 851 focused tests passed. |
| 67 | Used one monitor, timer and reply implementation for WebSocket and Bedrock callers. Kept timeout messages private to each transport. | 43 focused tests passed. |
| 68 | Delivered each event to the first live caller or queued it once. Removed duplicate skip and retry loops. | 43 focused tests passed. |
| 69 | Shared monitor removal and timeout replies. Only the matching caller leaves the queue. Stale messages have no effect. | 43 focused tests passed. |
| 70 | Used one enqueue and completion path for native and decoded chunks. Checked progress once for both metadata and idle timers. Tested normal shutdown and unexpected exits. | 396 focused tests passed. |

### Review at 70

Keep one delivery path for native and decoded chunks. Keep the WebSocket and Bedrock timeout message shapes separate. A 35 ms sleep made the old test depend on scheduler timing. It now checks a new timer token, rejects an old timeout signal and waits for real expiry. The combined stream and HTTP checks passed. Next check option precedence, false values, provider validation and error text.

## Rounds 71–80

| Round | Decision or change | Check |
|---|---|---|
| 71 | Normalized stream aliases once for plans, Google and provider options. Kept xAI translation separate because false has a different effect. | 244 focused tests passed. |
| 72 | Shared MiniMax option lookup across images and V1 video. Explicit false still overrides nested values. List and map keys retain their exact semantics. | 1,400 MiniMax cases matched. |
| 73 | Read MiniMax status codes and messages once. Preserved image and video fallback text and the optional V2 type error. | 1,400 MiniMax cases matched. |
| 74 | Shared V1 query and HTTP error reporting. Preserved failed tasks as task results and kept the transport status on HTTP errors. | 1,400 MiniMax cases matched. |
| 75 | Shared the HTTP 200 and retry header rules for MiniMax images and V2 video. Checked provider errors before transport status. | 1,400 MiniMax cases matched. |
| 76 | Removed repeated V1 status checks. Kept query failures as task data, including unformatted error metadata. Preserved the unknown operation exception. | 182 focused tests passed. |
| 77 | Matched file IDs in one place for OpenAI Responses and Anthropic. Preserved the legacy fallback and provider ownership check. | 448 focused tests passed. |
| 78 | Routed Google generation and Interactions model checks through the existing HTTP provider validator. Retained the same invalid provider error. | 660 focused tests passed. |
| 79 | Kept one conversion for predefined telemetry attribute keys. Applied it to histogram metrics and spans. | 208 focused tests passed. |
| 80 | Verified that raw built-in records cannot replace a function name in Google history. Rechecked option precedence and MiniMax responses. | 225 focused tests passed. |

### Review at 80

Keep the exact key and false value rules for MiniMax. All 1,400 cases matched again after formatting. Provider failures, HTTP errors and failed V1 tasks remain distinct. The ignored Google call case now has a regression test. Next verify provider macro inputs, unsupported operation text and first-party declaration resolution.

## Rounds 81–90

| Round | Decision or change | Check |
|---|---|---|
| 81 | Shared unsupported operation errors for generated and default requests. Kept each provider name and ordered operation list. | 64 declaration cases matched. |
| 82 | Routed Anthropic, Cohere and Ollama errors through the same formatter. Left host-specific Bedrock and Reflection messages in place. | 64 declaration cases matched. |
| 83 | Replaced three identical MiniMax rejection clauses with one guard. Removed duplicate MiniMax and Meta error builders. | 64 declaration cases matched. |
| 84 | Separated validation of identity and endpoint fields from macro expansion. Preserved missing key order and false environment keys. | 64 declaration cases matched. |
| 85 | Validated optional operations, wire protocol and auth in order. Preserved rejection of true wire flags and unsupported auth values. | 64 declaration cases matched. |
| 86 | Generated optional request callbacks separately from provider identity and schema registration. Preserved override support for custom providers. | 64 declaration cases matched. |
| 87 | Emitted default wire callbacks only for an enabled protocol with no provider override. Kept the non-generation fallback. | 64 declaration cases matched. |
| 88 | Shared application module discovery between the registry and declarations. Kept the retry after application load and the explicit missing application error. | 29 focused tests passed. |
| 89 | Shared the provider behaviour check for registration and discovery. Built the first-party registry directly and retained configured override order. | 78 focused tests passed. |
| 90 | Pinned the generated provider contract. Checked validation order, error text, disabled defaults, custom wire callback priority and request overrides. | 1075 focused tests passed. |

### Review at 90

The coverage run passed 6,835 tests. Library coverage rose to 85.010% and every previously covered unchanged line remained covered. The scan found 12 matching body groups and no clause above 20. Quality flagged the order of one Bedrock alias. Fix it and exercise the untested caller race, error and image paths before the final comparisons. The empty operation list probe emitted the same unreachable guard warning before and after.

## Rounds 91–100

| Round | Decision or change | Check |
|---|---|---|
| 91 | Tested dispatch before a dead caller's monitor signal is handled. Verified that the next caller gets the event once and later Bedrock reads retain the failure. Corrected alias order. | 44 focused tests passed. |
| 92 | Checked Google snake case MIME fields and xAI binary priority, metadata, ID generation, request model fallback, context and usage. | 695 focused tests passed. |
| 93 | Pinned MiniMax nested map options, wire format pass-through, ignored invalid fields, application errors before HTTP status and retry header filtering. Restored video delegate specifications. | 123 focused tests passed. |
| 94 | Verified the Ollama operation list and default wire selection for an external provider. Checked custom protocols separately. | 54 focused tests passed. |
| 95 | Removed properties and array items before normalizing their parent. This prevents each ancestor from traversing the converted children again. | 1429 focused tests passed. |
| 96 | Compared compiled function names and arities, callback names and arities, and struct fields. Rechecked provider indexes. | All 435 original modules retained their exports and shapes. Four new internal modules. Protocol, builder, reasoning, request reasoning and operation declaration counts stayed at 41, 9, 15, 14 and 11. |
| 97 | Recompiled the changed baseline modules in separate processes. Compared decoded events, requests, errors, billing outcomes, schemas and generated providers. | 12,203 comparisons matched. All 32 direct and routed request hashes and call counts matched. |
| 98 | Repeated the library scan and checked compilation, formatting, Credo and Dialyzer. | 12 duplicate body groups remain. No clause exceeded 20. `mix quality` passed with zero Dialyzer errors. |
| 99 | Repeated the offline suite and recorded provider replay with seed 0. Compared each test name, module, file, result and recorded tags. | 6,842 passed and 68 excluded. Replay passed 206 and skipped 19. No baseline case changed or disappeared. |
| 100 | Repeated coverage with seed 173. Checked the source in the report against the working files and compared matching lines. | 22,012 of 25,865 library lines covered. No line identified as unchanged lost coverage. All 17 additional tests passed. |

### Review at 100

Stop here. The shared rules reduced repetition in response handling, image
conversion, stream delivery and provider declarations. Most of the library
size remains. Separate protocol behavior and host policies still need their
own implementations. Keep this work local for review.

| Measure | Synced commit | Local result |
|---|---:|---:|
| Elixir files under `lib/` | 328 | 332 |
| Lines including documentation | 98,643 | 98,009 |
| Bytes | 3,216,074 | 3,199,168 |
| Function and macro clauses | 9,905 | 9,866 |
| Clauses with complexity above 10 | 61 | 54 |
| Clauses with complexity above 20 | 5 | 0 |
| Groups of matching bodies | 28 | 12 |
| Copies after the first body in each group | 29 | 12 |
| Covered executable library lines | 22,114 of 26,100 | 22,012 of 25,865 |
| Uncovered executable library lines | 3,986 | 3,853 |
| Library line coverage | 84.728% | 85.103% |
| Overall Coveralls report | 81.6% | 81.9% |
| Offline passes | 6,825 | 6,842 |

The four new internal modules handle image responses, typed media options,
MiniMax status and option rules, and stream callers. The export comparison
checked existing function names and arities, callback signatures by name and
arity, and struct keys. It does not establish full behavioral equivalence.

The scan used Credo cyclomatic complexity for each function or macro clause.
It grouped bodies of at least 140 bytes after rendering the parsed Elixir
syntax with `Macro.to_string/1`. The comparison excludes function heads.
Matching bodies can have different guards, aliases or module attributes.
The 12 remaining groups include provider loading, embedding extraction and
response parsing. A match alone is insufficient to combine them.

| Work measured in a separate process | Synced commit | Local result |
|---|---:|---:|
| Agent attribution calls for a stateful text delta | 2 | 1 |
| List reversals for 100 unnamed Google results | 103 | 3 |
| Normalization calls for a 20-level Zoi schema | 1,396 | 103 |

The nested schema sample alternates objects and arrays. At depths 1, 5, 10
and 20 the output hashes matched. Before round 95 the 20-level example still
needed 1,253 calls. These counts measure work for specific inputs. They do
not measure elapsed time for all requests.

The comparison set included 4,995 Responses cases, 708 schemas and tools,
3,645 billing cases, 707 Google cases, 680 image cases, 1,400 MiniMax cases,
64 declaration and operation cases and four nested schemas. The checks
ignored generated image IDs and volatile event timestamps where applicable.
Separate tests check the generated image ID format. The 32 request samples
used `maintainer/request_work.exs`.

Run `mix test --seed 0`, `mix test test/coverage --include coverage --seed 0`
and `mix coveralls.json --seed 173` with live calls disabled and fixture and
billing modes set to replay. Run `mix quality` in the development environment.
The test log still includes the existing model warnings. Excluded and skipped
cases provide no live provider evidence. Some changed transport error paths,
optional instrumentation and fallback branches remain uncovered. The line
comparison only identifies unchanged lines within the same file.

---
title: V1 to V2 public API invariant
status: proposed
last-reviewed: 2026-12-12
---

# V1 to V2 public API invariant

**Change only the ReqLLM version. Every application and extension that uses
the protected V1.32.0 API must still compile and run without edits. For the
same inputs, configuration and provider events, it must observe the same
contract. Only the 25 listed deprecated signatures may disappear.**

## Define the baseline once

Use the published V1.32.0 source (`d1acc6d2`). Use V1 main (`cfae953f`)
to locate a change. A change on main cannot replace the release baseline.
Use V1 documentation, guides, types and code to identify public contracts.
Include documented provider callbacks and defaults, protocols, options,
public types and structs, and documented host integration points. Keep
experimental interfaces in the review under their V1 label. Exclude private,
hidden and explicitly internal implementation details.

Identify each declaration by **module, kind, name and arity**. Expand default
arguments. Keep functions, macros, callbacks and types separate. A function
cannot satisfy a callback. A new arity cannot satisfy an old one.

Let `P1` be the V1 public declarations, `P2` the candidate declarations and
`E` the approved exceptions. Require all three conditions.

1. Every entry in `E` has a V1 deprecation and a named replacement.
2. `P1 − P2 ⊆ E`. An unlisted removal fails the check. An addition must leave
   existing calls and extensions valid, including imports and optional callbacks.
3. Every retained V1 contract passes the same consumer and behavior tests
   on both builds. A new required dependency, callback or option is a break.

## Exact exceptions for deprecated functions

The [V1 ledger](https://github.com/agentjido/req_llm/blob/v1.32.0/priv/deprecations.json)
lists 15 declarations. Default arguments expand them to 25 signatures.
The candidate removes all 25. The [V2 test list](../../../test/contracts/v1_deprecated.txt)
permits exactly these removals. Each entry names a replacement. The last
column shows the historical V1 ledger decision. That ledger approved the
first eight signatures and marked the other 17 as unapproved.

| Module | Function and accepted argument counts | Count | V1 approval |
| --- | --- | ---: | --- |
| `ReqLLM` | `stream_text!/2,3`, `stream_object!/3,4` | 4 | Approved |
| `ReqLLM.Generation` | `stream_text!/2,3`, `stream_object!/3,4` | 4 | Approved |
| `ReqLLM.Context` | `assistant_with_tools/1,2`, `assistant_tool_call/2,3`, `assistant_tool_calls/1,2` | 6 | Unapproved |
| `ReqLLM.Keys` | `fetch/1,2`, `fetch!/1,2` | 4 | Unapproved |
| `ReqLLM.ToolCall` | `builtin_flag?/1` | 1 | Unapproved |
| `ReqLLM.Providers.Meta` | `format_request/1,2`, `format_llama_prompt/1`, `parse_response/2`, `extract_usage/1`, `parse_stop_reason/1` | 6 | Unapproved |

Apply the [deprecation policy](../../../COMPATIBILITY.md#deprecated),
including the two-minor-release overlap. The ledger gives the Meta entries
an `unreleased` date. The [V1.18.0 source](https://github.com/agentjido/req_llm/blob/v1.18.0/lib/req_llm/providers/meta.ex)
already contains all five notices. Retain that evidence with the decision.
See the [migration examples](../v2-application-migration.md). A migration
check, a new V2 deprecation or a module name grants no exception.

### Deprecated data and options

Keep the following V1 behavior. The [same tests](../../../test/contracts/v1_provider_alias_test.exs)
run on both versions in the release check.

- Usage preserves `:reasoning` alongside `:reasoning_tokens`. The OpenAI
  documentation marks the first key as deprecated.
- OpenRouter translates `:models`, `:route`, `:provider`, `:transforms`,
  `:top_k`, `:repetition_penalty`, `:min_p`, `:top_a` and `:top_logprobs`
  to the corresponding `openrouter_` keys and emits warnings.
- xAI converts `:search_parameters` to a web search tool and warns.

## Verify behavior

Compile unchanged V1 application and extension examples against both packages.
Compare offline recordings and local HTTP calls. Check valid and invalid
inputs, option defaults and precedence, struct fields and encoding, return
and error values, exceptions, stream order and completion, tool identity,
usage, cost and telemetry. Check authentication, request count, retries,
cancellation and mock isolation. A mocked call must never reach a provider.

Compare generated identifiers by their relationships. Preserve explicit IDs.
Record each unstable field and the reason for normalization. Keep a skipped
or untested case open. Require a separate regression test and a reference to
the V1 contract for any correction to erroneous V1 behavior.

## Current decision

**The local V2 candidate fails the full invariant.** The [application
check](application.md) passes all 399 non-deprecated exports in 31 modules.
Run `bash scripts/compat/run.sh api` for the [release test](../../../scripts/compat/api.exs).
It checks 1,975 V1 declarations. After the 25 exceptions, 341 declarations
are missing, 39 are hidden and three callbacks are newly mandatory. The
383 entries count individual declarations across providers.

The wider comparison found 245 missing, individually documented runtime
functions and callbacks. These include two experimental signatures. Count
the following additional items separately.

- 16 missing functions or callbacks lack individual documentation. Check
  module and guide text. For example, V1 describes `Provider.build_body/1`
  in the module documentation. V2 uses `build_body/4`.
- Seven runtime types are absent. Another 39 functions remain callable but
  are now hidden in documentation. V2 adds 162 runtime functions, five
  callbacks and 29 types. Check additions for changes to existing calls.
- The V2 package omits 62 documented functions and five types from
  `ReqLLM.Compatibility.*`, plus six Mix tasks.
- The new required callbacks are `ReqLLM.Provider.decode_response/2`,
  `ReqLLM.Providers.OpenAI.API.build_body/4` and
  `ReqLLM.Providers.OpenAI.API.decode_response/2`.
- The same name and arity can still break consumers. For example,
  `Provider.prepare_request/4` now returns a `ReqLLM.HTTP.Request` on success
  where V1 returned a `Req.Request`. V1 Req plug mocks also need changes.

The [existing comparisons](../../../scripts/compat/README.md) use V1 main
for the recorded behavior check and permit six Google corrections. They do
not enforce this complete release rule. Resolve each remaining difference
against the V1 tag before claiming a drop-in upgrade.

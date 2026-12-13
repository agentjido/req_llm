---
title: V1 to V2 public API invariant
status: current
last-reviewed: 2026-12-13
---

# V1 to V2 public API invariant

**Keep the application API.** Preserve all 399 non-deprecated application
signatures, including the 83 on `ReqLLM`. No new public function belongs on
`ReqLLM` in this migration. The 25 deprecated signatures have exact
replacements. The provider interface can change. The
[transport list](../../../test/contracts/v1_transport.txt) identifies
each change by kind and signature. It cannot excuse an application removal.

## Define the baseline once

Use the published V1.32.0 source (`d1acc6d2`). Use V1 main (`1d53dd83`)
with the [same catalog as V2](../../../scripts/compat/README.md#compare-the-same-recordings)
to locate a change. A change on main cannot replace the release baseline.
Use V1 documentation, guides, types and code to identify public contracts.
Include documented provider callbacks and defaults, protocols, options,
public types and structs, and documented host integration points. Keep
experimental interfaces in the review under their V1 label. Exclude private,
hidden and explicitly internal implementation details.

Identify each declaration by **module, kind, name and arity**. Expand default
arguments. Keep functions, macros, callbacks and types separate. A function
cannot satisfy a callback. A new arity cannot satisfy an old one.

Use three separate checks.

1. Check the [application signatures](../../../test/contracts/v1_application_api.txt)
   and all replacements. Each must remain public.
2. Check the [deprecated signatures](../../../test/contracts/v1_deprecated.txt)
   against the V1 tag. Only V1 deprecations belong in this list.
3. Compare all other declarations. Require exactly the reviewed missing
   members and newly required callbacks. A new, hidden or stale difference
   fails. Do not exclude a whole module. Test behavior separately.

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

Apply the [deprecation policy](../../../guides/compatibility.md#deprecated),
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

Run shared application examples on both versions. Compile a migrated provider
in a separate V2 application. Check that obsolete providers fail clearly.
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

The [application check](application.md) protects the 399 signatures.
The [release test](../../../scripts/compat/api.exs) checks all 1,975
V1.32.0 declarations against the extracted V2 package. The current review
permits 194 missing transport declarations and three required callbacks.
The [tooling list](../../../test/support/v1_api.ex) separately permits eight
removals. These are the installer and migration audit tasks, the migration
report type, `audit/0,1,2`, `exit_status/1` and `format_human/1`.

| Candidate | Missing | Hidden | New mandatory callbacks | Total differences |
| --- | ---: | ---: | ---: | ---: |
| Initial V2 at `f015a267` | 341 | 39 | 3 | 383 |
| Round 20 | 280 | 0 | 3 | 283 |
| Rounds 40 and 60 | 194 | 0 | 3 | 197 |
| After tooling removal | 202 | 0 | 3 | 205 |

Keep the [dependency check](../../../test/contracts/no_req_dependency_contract_test.exs).
The [provider migration](../../plans/v2-provider-migration.md) explains each group.
The [fast test](../../../test/contracts/v1_transport_test.exs) runs in the default
suite. Use `bash scripts/compat/run.sh api` for the package check. Set
`REQ_LLM_STRICT_V1=1` to require zero differences. This stricter
comparison still fails on the 205 reviewed changes.

A matching declaration can still have incompatible behavior. For example,
`Provider.prepare_request/4` returns a `ReqLLM.HTTP.Request` in V2 where
V1 returned a `Req.Request`. V1 Req plug mocks still need changes.
The [recording comparison](../../../scripts/compat/README.md) checks V1
main and permits six specific Google corrections. It does not prove a
drop-in upgrade from the tag.

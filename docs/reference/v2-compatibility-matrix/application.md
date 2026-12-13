---
title: V1 application compatibility check
status: candidate
last-reviewed: 2026-12-13
---

# V1 application compatibility check

**A standard application can keep its generation calls.** Existing Req
middleware, test plugs and custom provider callbacks need a separate review.
Use the [application migration guide](../v2-application-migration.md) to check
a consumer before an upgrade.

## Scope

This check used V1.32.0 (`d1acc6d2`), V1 main (`cfae953f`) and the local
V2 changes on top of `9cc44baf`. Each build used Elixir 1.20.5, OTP 29 and
its own locked dependencies. The comparison runs offline.

### Application functions

All 83 non-deprecated top-level signatures from V1 remain. The four
removed top-level signatures are `stream_text!/2,3` and `stream_object!/3,4`.
V1 deprecated both functions. They could return without making a request.
Check user intent before replacing a call with an active stream.

The [signature test](../../../test/contracts/v1_application_api_test.exs)
checks 399 V1 function and arity pairs across 31 modules, including the 83
above. V2 keeps all 399. In these modules, V2 removes 19 deprecated
signatures and adds `ReqLLM.Provider.Options.inspect_translation/2` and
`ReqLLM.Provider.Options.routing_options/4`. This changes the total from
418 to 401. The [behavior tests](../../../test/req_llm/v1_compatibility_test.exs)
also cover lazy streams, validation errors, wrapper callbacks and option
handling. Both run under the default CI test command.

An earlier comparison at `81737788` retained 386 of these signatures.
The next changes restored the 13 listed below and one provider helper.

| Area | Restored functions |
| --- | --- |
| Applications | `Context.wrap/2`, `ParamTransform.apply/2`, `Response.text_stream/1`, `Response.object_stream/1`, `Response.join_stream/1`, `Response.Stream.join/2`, `Response.decode_object/3`, `Response.decode_object_stream/3` |
| Provider authors | `Provider.Options.extract_provider_options/1`, `extract_generation_opts/1`, `filter_generation_options/2`, `generation_subset_schema/1`, `merge_with_defaults/2` and `Provider.Defaults.default_display_name/1` |

### Extensions and tools

The local package restores the telemetry protocol, streaming request
builders, Finch retry helper, cache strategies, experimental Clairic
extraction, deprecation ledger and compatibility tools. A production consumer
now implements `ReqLLM.Telemetry.RequestSource` for a custom struct and
dispatches to the implementation after protocol consolidation.

The [release check](public-api-invariant.md) includes functions, callbacks,
types and tasks. The [provider migration](../../plans/v2-provider-migration.md)
records the 197 changes separately from deprecated application calls.

Also check optional Dotenvy and WebSockex dependencies, telemetry transport
matches, cache settings and direct use of Req. A clean consumer without
WebSockex emits an Elixir 1.20 compiler warning about the unavailable
WebSocket success branch. The application checks exercise HTTP and SSE.

## Observed behavior

| Check | Evidence |
| --- | --- |
| Decoding | 2,656 comparable responses matched V1 main. The 2,704 inputs also included 28 error results and 20 exceptions. |
| Public streaming | 449 responses matched V1 main exactly in the selected fields. Six Google responses returned one copy of the same tool payload. Two errors and one process exit also occurred on both V1 builds. |
| Local HTTP | All 64 calls per build matched across all three builds. The 32 requests per build with a V1 custom header sent that header exactly once. |
| Packaged application | 44 tests passed with the extracted archive, an external provider and no repository HTTP test adapter. |
| Public API | 31 shared tests passed on each version. The V1 self-check passed. The package check matched exactly 194 missing transport declarations and three new mandatory callbacks. |
| V2 suites | 7,075 default tests passed with 68 excluded. The replay run passed 206 cases and skipped 19. The unit run passed 6,329 tests and covered 23,235 of 25,767 executable lines in 344 files under `lib/` (90.17%). |

The decoder and public stream checks overlap. A matching failure remains an
unverified success path. The comparison does not establish complete error,
billing, provider or production parity.

### Changes that matter to an application

- Google previously produced two identical structured output calls on six
  V1 streams. The pushed V2 build exited on a second completion event.
  V2 now ignores that event after successful completion. The comparison
  requires one copy of the original payload.
- Azure now preserves `:stop` for a completed structured object. A real
  tool in the same stream still produces `:tool_calls`.
- The V1 HTTP key works for supported options. V2 rejects an unsupported
  `:plug` before generation dispatch. A renamed outer key alone cannot
  port a Req mock.
- V1 main already differed from the tag on 46 decoder chunk sequences.
  The public comparison also found 205 usage changes in the cost model
  and line items, plus six generated tool ID differences, with three
  overlapping cases. Check these changes when upgrading from the tag.

## Repeat the check

Use the [comparison commands](../../../scripts/compat/README.md) for the
full release check. Run both recording and loopback modes. The default CI
suite runs the fast contract tests. The larger comparisons are separate
local checks. A negative control that changed an Azure finish reason, a
Google outcome and a tool payload produced three differences and a nonzero
exit. Keep unexpected differences visible until each one has a test and
an explicit decision.

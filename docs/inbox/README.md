---
title: Documentation inbox and intake log
status: current
last-reviewed: 2026-12-13
---

# Documentation inbox

The inbox contains one unprocessed item:

- [V2 ecosystem hardening ideas](2026-11-15-v2-ecosystem-hardening-ideas.md)
  records additive integration ideas from ReqLLM consumers, Jido V3, and Tune.
  It excludes deprecated third-party provider packages and does not change the
  active [V2 plan](../plans/v2-plan.md).

## Intake log

| Source | Destination | Intake date | Status | Notes |
| --- | --- | --- | --- | --- |
| V2 namespace review | [Module map](../plans/v2-plan.md#cross-cutting-internal-owners) | 2026-12-13 | placed | Updated model, operation, provider and HTTP references. |
| Astra catalog update in `580b9dc1` | [V1 comparison](../../scripts/compat/README.md#compare-the-same-recordings) | 2026-12-13 | placed | Use LLMDB 2026.12.1 for V1 main and V2. |
| Astra rebase and catalog update in `1d53dd83` | [Public API rule](../reference/v2-compatibility-matrix/public-api-invariant.md) | 2026-12-13 | placed | Keep the V1.32.0 baseline. Compare usage with the same catalog on V1 main and V2. |
| Provider option review after `838d0693` | [Provider options](../plans/v2-provider-options.md) | 2026-12-13 | placed | Check precedence, direct calls, repeated work and coverage. |
| HTTP core review of local V2 changes after `b9a41974` | [HTTP core](../plans/v2-http-core.md) | 2026-12-13 | placed | Check repeated work per attempt, application behavior and unit coverage. |
| Application compatibility and provider migration | [Provider migration](../plans/v2-provider-migration.md) and [application guide](../reference/v2-application-migration.md) | 2026-12-13 | placed | Preserve the application API. Track the 197 transport changes separately. Warn on the HTTP alias. |
| V1.32.0 and the local V2 package | [Compatibility work](../plans/v2-api-compatibility.md) and [migration checklist](../../guides/v2-migration-audit.md) | 2026-12-12 | placed | Keep the ban on Req references and Step modules. The release decision is open. |
| V1.32.0 and V2 API tests | [Public API rule](../reference/v2-compatibility-matrix/public-api-invariant.md) and [application results](../reference/v2-compatibility-matrix/application.md) | 2026-12-12 | placed | The 399 application signatures pass. The full release check still fails. |
| V2 source review and offline checks | [Library coverage](../plans/v2-unit-coverage.md) | 2026-12-12 | placed | Includes the unit coverage calculation and results for the local V2 changes. |
| V2 provider code and offline comparisons | [Provider simplification](../plans/v2-provider-architecture.md) | 2026-12-12 | complete | Checked the changes against local commit `ac648e89`. See the reviews at rounds 20, 40 and 60. |
| V2 test review and offline measurements | [Test consolidation](../plans/v2-test-consolidation.md) | 2026-12-12 | complete | Completed 100 core rounds and five reserve items. See the closing comparison and open stream finding. |
| V2 code, protocol tests and offline measurements | [HTML architecture guide](../reference/v2-architecture.html) | 2026-12-11 | placed | Added the request flow, route examples and queue simulation. |
| Local V2 architecture review and offline traces | [Request architecture](../plans/v2-plan.md#4-current-request-architecture) | 2026-12-11 | placed | Checked routing, HTTP attempts, stream reduction and result handling. |
| V1.32 and V2 application API review | [Application migration](../reference/v2-application-migration.md) | 2026-12-11 | proposal | Replaces the removed V1 audit guide in the index. Compatibility decisions remain open. |
| Compatibility policy | [Guide](../../guides/compatibility.md) | 2026-12-13 | fixed-path | Moved from the repository root. HexDocs keeps `compatibility.html`. |
| `guides/v2-migration-audit.md` | Retained at source; aligned with `plans/v2-plan.md` | 2026-11-15 | placed | The V2 candidate removed this V1 guide. |
| `guides/provider-extension-decision.md` | Retained at source; referenced by `plans/v2-plan.md` | 2026-11-15 | placed | It remains the published V1 decision. |
| GitHub issue `agentjido/req_llm#830` | `plans/v2-plan.md` | 2026-11-15 | placed | The issue was closed on 2026-10-12. Its breaking scope is historical and is not part of the current stable-API architecture plan. |
| GitHub repository `mikehostetler/reqllm_next` | `plans/v2-plan.md` | 2026-11-15 | placed | This is an experimental source, not current ReqLLM authority. |
| Superseded V2 planning docs (`decisions/2026-11-15-v2-direction.md`, `plans/v2-scope.md`, `plans/v2-roadmap.md`, `plans/v2-execution-plan.md`, `plans/v2-release-candidate.md`, `plans/2026-11-15-1449-model-resolver-extraction-plan.md`, `reference/v2-source-map.md`) | Consolidated into `plans/v2-plan.md` and deleted | 2026-12-10 | consolidated | Git history retains the prior files; `plans/v2-plan.md` is now the single V2 plan document. |
| ReqLLM consumer, Jido V3, and Tune alignment review | `inbox/2026-11-15-v2-ecosystem-hardening-ideas.md` | 2026-11-15 | new | Ordered additive candidates for errors, usage, structured output, streaming, metadata, prompt cache, planning, tests, value codecs, and Tune/Jido integration. These are not V2 plan commitments. |

## Fixed-path exceptions

The root entry points, policy files, published `guides/`, agent instructions,
security policy, contribution guide, change log, and usage rules remain at
their current paths. Moving them would affect package, HexDocs, or repository
consumers.

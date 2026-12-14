---
title: ReqLLM project documentation
status: current
last-reviewed: 2026-12-13
---

# ReqLLM project documentation

This directory is the project knowledge base for contributors. User guides
remain under `../guides/` because the package and HexDocs use those paths.

## Current V2 plan and reference

- [V2 scope and execution plan](plans/v2-plan.md) is the single authoritative
  document for V2 direction, scope, architecture, step ledger, defect and risk
  registers, release-candidate evidence, and open owner decisions.
  See the [current request architecture](plans/v2-plan.md#4-current-request-architecture)
  for routing, transport and response assembly. The [module map](plans/v2-plan.md#cross-cutting-internal-owners)
  lists the code that owns each step.
- [V2 test consolidation](plans/v2-test-consolidation.md) compares the starting and final
  offline suites and records why work stopped after 105 rounds.
- [V1.32 compatibility work](plans/v2-api-compatibility.md) records the
  first 60 rounds and the original release questions.
- [V2 provider options](plans/v2-provider-options.md) shows how request planning
  and execution reuse the same settings. It includes the offline call counts.
- [V2 HTTP core](plans/v2-http-core.md) records the 100 rounds, HTTP call
  counts, compatibility checks and unit coverage.
- [V2 provider migration](plans/v2-provider-migration.md) records the next
  60 rounds, the exact transport changes and the offline checks.
- [V2 library coverage](plans/v2-unit-coverage.md) shows how to verify 90%
  coverage with unit and mocked tests. It records the source changes and checks.
- [V2 provider simplification](plans/v2-provider-architecture.md) records the
  shared provider rules and the behavior and coverage checks for 60 rounds.
- [V2 architecture guide](reference/v2-architecture.html) explains request planning, provider routes and stream processing with interactive examples.
- [V2 compatibility matrix](reference/v2-compatibility-matrix/README.md) maps
  each protected contract to its test in `test/contracts/`. See the
  [V1.32 application results](reference/v2-compatibility-matrix/application.md)
  and the [public API rule](reference/v2-compatibility-matrix/public-api-invariant.md).
  [Compare recorded requests](../scripts/compat/README.md#compare-the-same-recordings)
  with the same model catalog on V1 main and V2.
- [V2 application migration](reference/v2-application-migration.md) gives a coding
  agent prompt, before and after examples, and remaining migration work.

## Fixed-path project documents

- [Compatibility policy](../guides/compatibility.md) defines protected V1 contracts.
- [Provider extension decision](../guides/provider-extension-decision.md)
  defines the V1 extension contract and V2 reconsideration rules.
- [Root README](../README.md) is the package and repository entry point.

## Documentation system

- [Project role](ROLE.md)
- [Documentation instructions](AGENTS.md)
- [Inbox and intake log](inbox/README.md)

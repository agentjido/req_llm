---
title: ReqLLM project documentation
status: current
last-reviewed: 2026-11-15
---

# ReqLLM project documentation

This directory is the project knowledge base for contributors. User guides
remain under `../guides/` because the package and HexDocs use those paths.

## Current V2 direction

- [V2 direction](decisions/2026-11-15-v2-direction.md) records the accepted
  architecture consolidation strategy and stable public compatibility shell.
- [V2 scope](plans/v2-scope.md) defines the delivery boundary, risks, and
  explicit exclusions.
- [V2 roadmap](plans/v2-roadmap.md) turns that direction into small,
  evidence-gated migration steps.
- [V2 execution plan](plans/v2-execution-plan.md) defines the `release/v2`
  branch model, Task gate, added steps, and progress ledger.
- [V2 compatibility matrix](reference/v2-compatibility-matrix/README.md) maps
  each protected contract to its test and lists suspected defects.
- [V2 source map](reference/v2-source-map.md) records the evidence from current
  ReqLLM, issue 830, and the experimental `reqllm_next` repository.

## Fixed-path project documents

- [Compatibility policy](../COMPATIBILITY.md) defines protected V1 contracts.
- [V2 migration audit](../guides/v2-migration-audit.md) defines the current
  deprecation ledger and mechanical migration checks.
- [Provider extension decision](../guides/provider-extension-decision.md)
  defines the V1 extension contract and V2 reconsideration rules.
- [Root README](../README.md) is the package and repository entry point.

## Documentation system

- [Project role](ROLE.md)
- [Documentation instructions](AGENTS.md)
- [Inbox and intake log](inbox/README.md)

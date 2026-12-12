---
title: ReqLLM project documentation
status: current
last-reviewed: 2026-12-10
---

# ReqLLM project documentation

This directory is the project knowledge base for contributors. User guides
remain under `../guides/` because the package and HexDocs use those paths.

## Current V2 plan and reference

- [V2 scope and execution plan](plans/v2-plan.md) is the single authoritative
  document for V2 direction, scope, architecture, step ledger, defect and risk
  registers, release-candidate evidence, and open owner decisions.
- [V2 compatibility matrix](reference/v2-compatibility-matrix/README.md) maps
  each protected contract to its test in `test/contracts/`.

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

---
title: V1.32.0 compatibility work on release/v2
status: historical
last-reviewed: 2026-12-13
---

# V1.32.0 compatibility work on release/v2

This page records the first review. The [next review](v2-provider-migration.md)
records the decision to change the provider interface. It supersedes the
open questions and the instruction to keep the release check failing below.
The initial work resolved 186 of 383 differences. It left 197 transport
changes for the next review. The [25 deprecated exceptions](../../test/contracts/v1_deprecated.txt)
did not change.

The review starts at `f015a267` on `release/v2`. The reference is
[V1.32.0](https://github.com/agentjido/req_llm/tree/v1.32.0) at `d1acc6d2`.
Use V1 main at `cfae953f` to identify intervening behavior changes. See the
[release rule](../reference/v2-compatibility-matrix/public-api-invariant.md)
and [application results](../reference/v2-compatibility-matrix/application.md).

## Release decision

The 197 rows are separate declarations. Most refer to the same four
operations on different providers. These counts explain the failures.
They have no effect on the test.

| Open contract | Rows | Reason |
| --- | ---: | --- |
| 41 provider implementations | 164 | Each V1 provider exposes `attach/3`, `build_body/1`, `encode_body/1` and `decode_response/1` for the Req pipeline. A Finch function with the same name would not restore this contract. |
| `ReqLLM.Step.*` | 12 | The ban excludes these modules. The rows cover 11 functions and `Error.api_error/0`. |
| V1 behavior callbacks | 6 | `ReqLLM.Provider` declares the same four operations. `ReqLLM.Providers.OpenAI.API` declares the encoder and decoder. Their input or return types include Req structures. |
| `ReqLLM.Provider.Defaults` | 6 | `default_attach/4`, `default_build_body/1`, `default_encode_body/1`, `default_decode_response/1`, `build_openai_chat_body/1` and `encode_body_from_map/2` take a prepared V1 request or request and response pair. |
| Other provider functions | 6 | The old attachment, encoding, decoding and retry hooks below use V1 request state, responses or transport errors. |
| New mandatory callbacks | 3 | V2 requires `Provider.decode_response/2`, `Providers.OpenAI.API.build_body/4` and `Providers.OpenAI.API.decode_response/2`. Making them optional would leave a V1-only driver without an executable V2 path. |

The six other functions are `ReqLLM.Images.OpenAICompatible.decode_response/1`
and these functions under `ReqLLM.Providers`.

- `Alibaba.Shared.build_body/1` and `Alibaba.Shared.encode_body/1`
- `AmazonBedrock.attach_embedding/3`
- `OpenAI.ResponsesAPI.build_body/1`
- `OpenAICodex.should_retry?/2`

The Step rows cover `Error.attach/1`, `Error.api_error/0`,
`Fixture.maybe_attach/3`, `Retry.attach/1,2`, `Retry.should_retry?/2`,
`Telemetry.attach/2,3,4` and `Usage.attach/1,2,3`.
For exact module names, run `bash scripts/compat/run.sh api` and open
`tmp/v1-compat/api-differences.tsv`.

The dependency test checks the ReqLLM application specification and every
compiled ReqLLM module. Both checks passed in the checkout and the
production consumer. The existing locked `llm_db` package still depends on
`:req` transitively. The [lock file](../../mix.lock) has no changes.

The owner must decide how to support extensions that depend on Req.
Keep the core free of Req references and Step modules. A separate adapter
would need an explicit scope and evidence from unchanged V1 consumers.
Until a decision is made, keep the release check failing and outside
required CI. A full release also needs tests for contracts that keep their
arity, such as the return value of `prepare_request/4`, custom stream
overrides, telemetry sources and test plugs. See the
[application migration guide](../reference/v2-application-migration.md).

## Work record

Each round covers one implementation or verification item. The plan was
60 rounds, with a review every 20 and a ceiling of 100.

| Rounds | Work in order |
| --- | --- |
| 1–5 | Pin the tag and candidate. Group the dependency conflicts. Restore the 38 public environment key functions. Restore the Azure stream initializer. Restore the telemetry protocol. |
| 6–10 | Share URI redaction. Test request and fixture dispatch. Restore the optional provider stream callback. Route direct builders through the Finch client. Restore the OpenAI driver callback and image builder. |
| 11–15 | Restore the Alibaba shared builder. Reuse the catalog execution path and headers. Filter internal V1 options. Restore provider option and credential lookup. Preserve Finch pool precedence. |
| 16–20 | Use the shared retry policy. Verify partial data and final HTTP errors with the tag tests. Compare provider requests. Run the same tests in both VMs. Recount the declarations. |
| 21–25 | Restore eviction metadata. Check FIFO. Check LRU. Check custom strategies and failure recovery. Preserve the V2 entry cap and test concurrent memory pressure. |
| 26–30 | Restore Clairic validation. Use the shared HTTP operation for dispatch. Verify spans, zero, null and errors. Restore the V1 ledger and read-only audit. Check the Mix command and exit codes. |
| 31–35 | Compare maintainer source with the tag. Include the existing modules and tasks in the package. Build an isolated consumer. Compile an external protocol implementation. Check the dependency ban on the production application. |
| 36–40 | Read declarations from extracted package sources. Reject empty inventories. Compare the packaged ledger byte for byte. Run the shared migration tests. Compare all differences with the starting report. |
| 41–45 | Reconcile the 41 provider groups. Check specialized functions. Trace behavior callbacks and defaults to V1 types. Count Step members. Verify that new mandatory callbacks still need a decision. |
| 46–50 | Measure unit coverage. Test human audit reports. Test invalid input and model syntax. Check implicit validation and stream updates. Exercise cache failure and invalid-limit handling. |
| 51–55 | Compare eight additional provider request builders. Check stream preparation failures. Run the original Clairic tests on V1. Compare recorded results. Compare local HTTP requests. |
| 56–60 | Repeat unit coverage. Run the default and replay suites. Check quality and documentation. Repeat the package, self-comparison and negative checks. Reconcile every remaining row and record the release decision. |

### Reviews

- **20** — 283 differences remained. The first group restored 54 missing
  functions, four types, three callbacks and 39 hidden functions. Continue
  with the cache, extraction, audit and package.
- **40** — 197 remained. The second group restored 72 functions, seven
  types, six tasks and one callback. The package test exposed a temporary
  path mismatch. Resolve the physical path and reject an empty inventory.
  Continue with defect checks and coverage. The first unit run covered
  23,092 of 25,679 lines (89.93%).
- **60** — The final report has the same 197 rows as round 40. Each was
  present at the start. No hidden declarations or missing replacements
  remain. Stop at 60. Further changes to the remaining contracts need
  the release decision above.

## Verification

Use the [offline commands](../../scripts/compat/README.md) and the
[library coverage calculation](v2-unit-coverage.md#repeat-the-coverage-check).
The runs used Elixir 1.20.5 and OTP 29. Counts from overlapping runs must
stay separate.

| Check | Local result |
| --- | --- |
| [Release test](../../scripts/compat/api.exs) | Compared 1,975 V1 declarations with 1,956 V2 declarations. The 25 exceptions and the 399 application signatures passed. The full comparison failed with 194 missing declarations and three additional requirements. |
| Control | V1 compared with itself passed. Removing `Migration.audit/2` from a copy of the inventory produced exactly one failure. |
| [Shared tests](../../scripts/compat/run.sh) | 31 passed in each VM. The original eight retry tests also passed on V2. |
| [Packaged consumer](../../scripts/compat/consumer.exs) | 31 passed. This includes the dependency check, consolidated protocol dispatch, an offline HTTP adapter and six Mix entry points. |
| [Differential checks](../../scripts/compat/compare.exs) | 2,656 decoder responses and 455 public stream responses compared with V1 main. Six expected Google corrections. All 64 loopback calls per build matched. |
| `mix test --seed 0` | 7,055 passed, 68 excluded. |
| `mix test test/coverage --include coverage --seed 0` | 206 passed, 19 skipped. |
| `test/req_llm/` with coverage, seed 173 | 6,311 passed, 10 excluded. All 342 files under `lib/` accounted for. 23,139 of 25,679 executable lines covered (90.11%). |
| `mix quality` and `mix docs` | Passed. Dialyzer reported zero errors. HTML and Markdown built. |

The unit calculation uses the same `lib/` scope as previous runs. The
ten existing files in `maintainer/lib/` now ship in the archive. The unit
run covers 571 of 1,627 lines there (35.10%). The combined figure is
23,710 of 27,306 (86.83%). The unit command excludes the separate Mix tests.
Nine of those files match V1 exactly. The model support task uses
`LLMDB.model/1` instead of constructing a lookup from a catalog snapshot.
Tasks that use repository fixtures or billing test support still need a checkout.

The isolated consumer emitted an existing warning for the unavailable
WebSocket branch without WebSockex. Default tests also emitted the existing
invalid stream argument and unverified model warnings. No check used a live
provider. The results do not prove compatibility with every provider or
a different consumer lock file.

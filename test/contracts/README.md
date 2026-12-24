# V1 contract test inventory

This inventory maps the compatibility policy to focused tests already present in
the suite. Tests tagged `contract: :public_api` protect the stable facade and
value contracts. Tests tagged `contract: :provider_extension` protect the
third-party provider boundary.

Run the focused suites with:

```sh
mix test --only "contract:public_api"
mix test --only "contract:provider_extension"
mix test --only "host_contract:true"
```

## Plumbline on 1.x

Use the locked Hex dependency (1.0.0-rc.1) with Elixir 1.20. `.plumbline.exs`
selects the Jido standard with a 91% coverage floor, the provider replay
check and the two named behavior requirements. Jido requires a clean build,
formatted code, no unused dependencies, no compile-connected cycles, strict
Credo, Dialyzer, documentation and typespec coverage, ExDoc groups, usage
rules and an API contract for every public module.

The API contracts under `test/plumbline/api/` record the exports, specs,
types and callbacks of each public module. A change to the public surface
shows up as a contract diff to review. A contract does not promote an
experimental module, such as `ReqLLM.OpenAI.Realtime`, to a stable API.
On Elixir versions before 1.20, the test helper defines a stand-in
`Plumbline.APICase`, so the contracts compile to nothing. The named
requirements `req_llm.routing.I1` and `req_llm.stream.I1` are ordinary
tagged ExUnit tests under `test/plumbline/behavior/`, and each named
scenario in them must pass.

```sh
mix compile --warnings-as-errors
mix plumbline --compact
mix plumbline --only provider_replay --agent
mix plumbline --only public_api --agent
mix plumbline --only behavior --agent
mix plumbline.climb --compact --limit 1
```

The [replay check](../../checks/provider_replay.exs) requires at least
13 passing tests across 10 named scenarios in four suites. It also
requires the 18 recordings that the scenario catalog lists for those
suites. During this check, the transcript reader reports the provider
and fixture name after it reads each recording. Reading one recording
twice cannot replace a missing recording. For example, Anthropic auto
mode must read the recordings with and without other tools.

The check forces offline replay. It rejects failed, skipped or untagged
tests, incomplete results and a failed run. The usage rules check
requires a populated `usage-rules.md` in the package. Review the
instructions in that file when the public API changes.

For a broader comparison, run `mix mc "*:*"` in replay mode on the
base and candidate commits. Compare the failing model and scenario IDs.
Keep the strict request comparison in place. A change in model metadata
can change a token limit even when the provider code stays the same.

The full test suite and `mix quality` remain required in shared CI.
Plumbline 1.0 has no standard lock, so review changes to `.plumbline.exs`,
thresholds and contracts in the pull request.

## Stable public contracts

| Contract | Primary evidence |
| --- | --- |
| Model strings, tuples, plain maps, and `%LLMDB.Model{}` values | `test/req_llm_test.exs`, `test/req_llm/model_operation_test.exs` |
| Text generation, streaming, and structured output tuples and bang helpers | `test/req_llm/generation_test.exs` |
| Embedding, image, transcription, speech, reranking, and OCR facades | Corresponding operation tests under `test/req_llm/` |
| Public errors and directly documented key/configuration behavior | `test/req_llm/error_test.exs`, `test/req_llm/keys_test.exs`, `test/req_llm/auth_test.exs` |
| Context, message, content part, tool, tool call, tool result, response, stream response, and stream chunk values | Corresponding value tests under `test/req_llm/` |
| Stream enumeration, metadata, materialization, cancellation, and cleanup | `test/req_llm/stream_response_test.exs` and `test/req_llm/response/stream_test.exs` |
| Deprecated streaming bang helpers and their warnings | `test/req_llm_test.exs`, `test/req_llm/generation_test.exs` |
| One-call host integration across buffered, materialized stream, event, tool-inspection, and continuation paths | `test/contracts/host_integration_contract_test.exs` |

The host integration contract uses representative OpenAI and Anthropic data to
verify that host control flow can remain on canonical public values. Provider
modules only construct the representative responses and stream chunks; the
host-facing projections do not depend on provider modules or wire keys.

## Stable provider extension contracts

`test/contracts/provider_extension_contract_test.exs` applies the reusable
`ReqLLM.ProviderCase.provider_contract/1` checks to a provider defined outside
the first-party provider namespace. It protects required callbacks,
registration, inline model routing, generated identity and schema helpers, and
the callbacks inherited from `ReqLLM.Provider.Defaults`. A minimal provider
fixture verifies that optional callbacks remain optional.

The adapter contract suites under `test/req_llm/provider/adapter*_test.exs`
compare the internal `ReqLLM.Provider.Adapter` with direct V1 callback calls.
They cover inherited defaults, explicit `use ReqLLM.Provider.Defaults`, bare
behavior implementations, provider selection and catalog gateway errors,
stream startup results, and optional callback detection for loaded and unloaded
modules. Generated request IDs and captured exception stacktraces differ
between separate calls; the suites compare every other field and test exact
pass-through of provider-owned request, error, stream, and cancellation values.
The adapter is an internal seam for the subsequent Runtime migrations, not a
new provider API. Production call sites remain unchanged until those migrations.

Existing provider defaults and first-party implementations remain covered by
`test/req_llm/provider/defaults_test.exs`, `test/req_llm/providers_test.exs`, and
the provider tests under `test/req_llm/providers/`. Live model matrices and recorded
provider responses remain compatibility evidence, but are not duplicated by
this contract suite.

## Intentionally not frozen by this suite

- `ReqLLM.OpenAI.Realtime` is explicitly experimental. Its raw session and
  event shapes are not promoted to stable V1 contracts here. Its additive
  projected view reuses stable `ReqLLM.StreamEvent` values only for exact
  overlap while preserving provider-native events separately.
- Venice search-result stream chunks enabled by its explicitly experimental
  provider option are not promoted to stable V1 stream semantics here.
- Private modules, intermediate request maps, and first-party module layout are
  internal implementation details.
- Agent loops, approvals, memory, and workflow orchestration belong to Jido or
  another host and are not ReqLLM API contracts.

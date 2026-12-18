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

Use the locked Hex dependency with Elixir 1.20. The standard requires a
clean build, formatted code, no unused dependencies and no
compile-connected cycles. API contracts cover `ReqLLM`, `ReqLLM.Provider`,
`ReqLLM.Router.Request` and `ReqLLM.StreamChunk`. The named cases check
inline model identity, isolated router inputs and streamed tool arguments.
They use ordinary ExUnit tests on older supported Elixir versions.
Compile first so the replay check can load the scenario catalog.

```sh
mix compile --warnings-as-errors
mix plumbline --only usage_rules --agent
mix plumbline --only api --agent
mix plumbline --only obligations --agent
mix plumbline.tune --agent --only ReqLLM.Checks.ProviderReplay
mix plumbline.ci
mix plumbline --report
mix plumbline.climb
```

The [replay check](../../checks/provider_replay.exs) requires at least
13 passing tests across 10 named scenarios in four suites. It also
requires the 18 recordings that the scenario catalog lists for those
suites. During this check, the transcript reader reports the provider
and fixture name after it reads each recording. Reading one recording
twice cannot replace a missing recording. For example, Anthropic auto
mode must read the recordings with and without other tools.

The check forces offline replay. It rejects duplicate test IDs, skipped
tests, missing tags and incomplete results. The usage rules check
requires a populated `usage-rules.md` in the package. Review the
instructions in that file when the public API changes.

For a broader comparison, run `mix mc "*:*"` in replay mode on the
base and candidate commits. Compare the failing model and scenario IDs.
Keep the strict request comparison in place. A change in model metadata
can change a token limit even when the provider code stays the same.

The full test suite and `mix quality` remain required in shared CI.
Plumbline also reports oversized files, coverage against the 90% target
and documentation gaps. These higher levels remain advisory until their
checks pass. Review a proposed lock against the base branch before you
accept a stronger standard.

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

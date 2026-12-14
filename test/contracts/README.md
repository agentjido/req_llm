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

## V1.32 application checks

[The API manifest](v1_application_api.txt) covers 399 function signatures
in 31 modules. [The export test](v1_application_api_test.exs) checks that
each function and every [replacement](v1_deprecated.txt) remains public.
The [alias tests](v1_provider_alias_test.exs) cover usage and provider
options. The [application tests](../req_llm/v1_compatibility_test.exs)
check the restored functions, provider wrappers, HTTP configuration, mock
rejection and stream completion. These tests run with the default suite.

Run `bash scripts/compat/run.sh api` for the full declaration check against
the V1.32.0 tag. It fails on unresolved differences. See the
[cross-version checks](../../scripts/compat/README.md) for the report,
recorded response comparisons and local HTTP tests.

## V2 compatibility contracts

The V2 architecture consolidation added contract files for model input and
Router behavior, wrapper platforms, value shapes, streams, and telemetry. The
[V2 compatibility matrix](../../docs/reference/v2-compatibility-matrix/README.md)
maps each contract to its test. These tests pin current behavior. A test with
the tag `suspected_defect` pins behavior that a separate fix can change.

```sh
mix test test/contracts
mix test --only suspected_defect
```

## Stable public contracts

| Contract | Primary evidence |
| --- | --- |
| Model strings, tuples, plain maps, and `%LLMDB.Model{}` values | `test/req_llm_test.exs`, `test/req_llm/model/resolver_test.exs`, `test/req_llm/model/capabilities_test.exs`, `test/req_llm/operation/descriptor_test.exs` |
| Text generation, streaming, and structured output tuples and bang helpers | `test/req_llm/generation_test.exs` |
| Tool calls with structured output, explicit mode selection and final validation | [Output tool tests](../req_llm/output_tools_test.exs) |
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

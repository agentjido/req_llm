# ReqLLM development guide

ReqLLM is an Elixir client for LLM providers. Keep the public application
API stable. Check the [compatibility policy](guides/compatibility.md) before you
change a signature, return value, error or stream event.

Get explicit approval for public contract changes, live provider calls,
fixture recording, commits, pushes, GitHub changes, publication and releases.

## Start with a focused check

- Add a regression test for the behavior you change. Run the affected file
  first. See [test/AGENTS.md](test/AGENTS.md) for paths, tags and fixtures.
- Use `ReqLLM.Test` adapters for HTTP tests. Run tests that change global
  state synchronously and restore the original values on exit.
- For code changes, run the offline suite and the quality checks.

```sh
REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay mix test
mix quality
```

- For public API changes, run `bash scripts/compat/run.sh api`. See the
  [V1 comparison guide](scripts/compat/README.md) for prerequisites.
- Keep unit coverage of `lib/` at or above 90%. Use the
  [coverage check](docs/plans/v2-unit-coverage.md#repeat-the-coverage-check)
  to measure it separately from provider fixture tests.

## Trace a request

Start in [lib/req_llm.ex](lib/req_llm.ex). Module names below omit `ReqLLM.`.

1. `RequestPlan.Input.resolve/4` resolves the model or router. Keep plain map
   inputs valid. Normalize them to `%LLMDB.Model{}` early. A complete model
   spec can work without a catalog entry.
2. `Provider.Adapter.resolve/3` selects a provider module or the catalog
   gateway. `Model.Capabilities` checks the selected model when the operation
   requires it. `Provider.Options` handles defaults and namespaces. Reuse its
   result while the provider, operation, model and provider options match.
3. `RequestPlan.from_input/3` records the transport, wire protocol, stream
   decoder and response builder. Keep credentials and request data out of
   plan metadata.

- **Buffered HTTP** uses `Runtime` and `Provider.Adapter.prepare_request/2`.
  Apply the result callback before the final telemetry event.
- **HTTP streams** use `HTTP.Client.prepare_stream/1` for the first Finch
  attempt and `stream_prepared/4` for retries. `StreamServer` manages the
  queue, back pressure and stream lifetime.

Use [the Finch client](lib/req_llm/http/). Keep Req, `AWSAuth.Req`,
`ReqLLM.Step.*` and `ReqLLM.Transport` out of the compiled library.
The [dependency test](test/contracts/no_req_dependency_contract_test.exs)
checks module references and runtime dependencies.

## Change a provider

- Follow the [provider guide](guides/adding_a_provider.md). Keep the public
  callbacks in the provider module. Use `ReqLLM.Provider` and its defaults.
- Build a `%ReqLLM.HTTP.Request{}` in `prepare_request/4` for both buffered
  and streaming requests. Use `build_body/4` for the payload. Decode responses
  in `decode_response/2` and stream events in `decode_stream_event/2` or `/3`.
- Translate provider options in `translate_options/3`. Keep provider names
  out of core logic. For built-in providers, read internal `resolved_*`
  functions through `Provider.Declarations`. Custom providers do not need them.
- Use `ReqLLM.Keys` for API keys. Use `default_env_key: :llmdb` for a single
  catalog key ending in `_API_KEY` with a `PROVIDER_API_KEY` fallback. Keep
  explicit names for special authentication and existing integrations.
- Use `mix req_llm.model_support` to inspect recorded evidence. Catalog
  membership alone does not confirm support. `mix mc "anthropic:*"` runs
  provider checks and can update files in `priv/`. Review the diff.

## Shared behavior

Test buffered and streaming requests together when you change shared behavior.
Keep intentional differences explicit.

| Change | Module |
| --- | --- |
| Operation schemas and capabilities | `Operation.Descriptor`, `Model.Capabilities` |
| Response assembly | `Provider.Reduction`, `Provider.ResponseBuilder`, `StreamResponse.Materialization` |
| Finish reasons and structured objects | `Provider.FinishReason`, `Provider.ObjectExtraction` |
| Usage and cost | `Usage.StreamMerge`, `Usage.Pipeline` |
| Retries and HTTP errors | `HTTP.RetryPolicy`, `HTTP.ErrorMapping` |
| Events and reasoning | `Telemetry`, `Telemetry.Reasoning` |
| Fixture capture | `FixtureCapture` |

Use `Provider.ResponseBuilder.for_protocol/2` for planned requests and
`for_model/1` when no plan exists. Keep the default stream incremental.
Preserve chunk order when a builder needs the full stream.

## Code and documentation

- Follow Elixir conventions. Prefer pattern matching and explicit module calls.
  Use clear names. Do not add inline comments inside function bodies.
- Document public modules and functions. Use Zoi for schema validation.
  Return `{:ok, result}` or `{:error, reason}` for fallible operations.
  Use the existing Splode errors in [error.ex](lib/req_llm/error.ex).
- Keep runtime dependencies before development and test dependencies in
  `mix.exs`. Fix types and specs before considering a Dialyzer exclusion.
- Keep compatibility tools in `maintainer/lib/`. They ship in the package.
  Some tasks also need repository fixtures or test support.
- See [the project index](docs/README.md) for design decisions. Follow
  [docs/AGENTS.md](docs/AGENTS.md) when editing `docs/`. Check README and
  guide changes with `mix docs --warnings-as-errors`.

## Review and release

When authorized to update labels after a substantive review, set one review
label and remove the other in the same step. Use `ready_to_merge` only when
CI passes, the PR has no conflicts and no changes are necessary. Use
`needs_work` for failures, unresolved comments, missing tests or other risks.
Check the label after a push. Remove a stale approval while checks are pending.

Use conventional commits. Do not edit `CHANGELOG.md`. The release workflow
generates it from Git history.

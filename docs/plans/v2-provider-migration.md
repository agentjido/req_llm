---
title: V2 application compatibility and provider migration
status: verified locally
last-reviewed: 2026-12-13
---

# V2 application compatibility and provider migration

Keep application calls stable on `release/v2`. Change the provider interface
where V1 requires the old transport. See the [application guide](../reference/v2-application-migration.md)
and the [provider example](../../guides/adding_a_provider.md#migrate-a-v1-provider).
The [first review](v2-api-compatibility.md) restored 186 declarations.
This review starts at `9cc44baf` and accounts for the remaining 197.

## Release rule

- Keep all 83 non-deprecated functions and arities on `ReqLLM`. Keep the
  [399 application signatures](../../test/contracts/v1_application_api.txt)
  across 31 modules, including those 83.
- Permit only the [25 V1 deprecations](../../test/contracts/v1_deprecated.txt)
  with their named replacements. Keep the V1 ledger unchanged.
- Compare each [transport change](../../test/contracts/v1_transport.txt)
  by module, kind, name, arity and change. Require the exact set of 197.
  A changed count alone cannot establish compatibility. A stale entry also fails.
- Keep the [dependency check](../../test/contracts/no_req_dependency_contract_test.exs)
  in both the checkout and the extracted package. ReqLLM must have no direct
  Req dependency or compiled references to Req or the removed step modules.
  The locked `llm_db` dependency still brings in Req transitively.

| V1 area | Count | Required migration |
| --- | ---: | --- |
| Functions on 41 providers | 164 | Replace `attach/3` with `prepare_request/4`. Replace `build_body/1` and `encode_body/1` with `build_body/4`. Use `decode_response/2` instead of `decode_response/1`. |
| Callback declarations | 6 | Remove the four old callbacks from the provider contract and the two codec callbacks from the OpenAI API contract. |
| Provider defaults | 6 | Use `super` for request preparation, body and response defaults. Pass model, input and options to `build_openai_chat_body/3`. Let the HTTP client encode the body. |
| Specialized provider helpers | 6 | Use `decode_response/2` for images. Use `build_body/4` for Alibaba and OpenAI Responses. Use the client encoder for Alibaba, request preparation for Bedrock embeddings and the HTTP retry policy for Codex. |
| Step functions and error type | 12 | Use native error results, offline adapters, retry options, telemetry events and response usage. Remove calls to step attachment functions. |
| New required callbacks | 3 | Implement `decode_response/2` on the provider. OpenAI API drivers also require `build_body/4` and `decode_response/2`. |

The first five rows are the 194 missing declarations. The last row changes
the obligations of an extension. None of these entries permit a change to
an application signature. A provider that returned a V1 request from
`prepare_request/4` must now return `{:ok, %ReqLLM.HTTP.Request{}}`.
This change keeps the same arity. A signature comparison cannot detect it.

## Migration behavior

Use `http_options` in new code. The alias `req_http_options` emits a warning.
Both use the same validation. Supply only one key. A provider callback
receives a map if the caller supplied a map. The alias preserves the
position of the option. The transport can still use a keyword list.
Preserve custom adapter options. Replace plug mocks and middleware steps. Test old unary adapters
with the new request and response types. Matching arity alone is insufficient.
Use `ReqLLM.plan/3` for diagnostics and [offline adapters](../../lib/req_llm/test.ex)
to check the resulting requests. The V1 migration audit still reads the V1 ledger.

The provider macro rejects obsolete overrides. Manual and configured providers
must pass validation before registration. An explicit `attach_stream/4` controls
Finch streams. A callback error stops the request. A custom builder can delegate
to the default builder. The client runs attempt hooks once per attempt.

## Work record

The plan has 60 rounds. Each round covers one change or check. Reassess
after each group of 20. Extend only for a measured compatibility or coverage
problem. Stop at 100.

| Rounds | Work in order |
| --- | --- |
| 1–5 | Pin the V1 tag. Read the compiled inventory. Separate the application list. Verify the deprecated list. Group the transport differences. |
| 6–10 | Save the extension baseline. Save the exact transport set. Check new differences. Reject stale differences. Add the checkout and package checks. |
| 11–15 | Check macro overrides. Check manual providers. Check configuration. Protect the existing registry on failure. Validate the prepared request. |
| 16–20 | Distinguish the generated builder. Dispatch custom streams. Preserve Finch request fields. Test errors and delegation. Run 100 focused tests. |
| 21–25 | Trace HTTP entry points. Replace the V1 subset. Warn on the alias. Reject old middleware. Check native extension keys. |
| 26–30 | Check maps and keyword lists. Test private values. Test buffered dispatch. Test SSE dispatch. Check conflicts and warning counts. |
| 31–35 | Build offline response and error adapters. Emit streams. Capture requests. Test concurrent sequences. Check retry and partial output. |
| 36–40 | Reproduce duplicate hooks. Separate template construction. Check both dispatch routes. Prepare the consumer example. Run 271 focused tests. |
| 41–45 | Compare the extracted package. Check the external provider. Measure unit coverage. Compare recordings. Compare local HTTP requests. |
| 46–50 | Update the migration examples. Update the release rule. Check plan diagnostics. Reject repeated option keys. Check the two names in identical plans. |
| 51–55 | Check adapter modes and modules. Reject malformed results. Run 273 focused tests. Check the top-level package exports. Check the final API report. |
| 56–60 | Repeat the behavior comparisons. Repeat unit coverage and fix callback input formats. Run default and replay suites. Run quality and documentation checks. Review results and scope. |

## Reassessments

- **20** — The 100 focused tests passed. Continue with HTTP option parity and offline testing.
- **40** — The 271 focused tests passed. Delegation initially caused duplicate hooks.
  The regression test now requires one call to each hook. Continue with the package and consumer checks.
- **60** — The unit run caught seven changes to callback inputs in compaction,
  reranking and video. Request planning now preserves the input format.
  All 345 focused tests passed after the fix. All required offline checks
  passed. Stop at 60. There is no measured failure that requires another
  group of 20 rounds.

## Final local results

| Check | Result |
| --- | --- |
| [Release comparison](../../scripts/compat/README.md) | 1,975 V1 declarations and 1,966 V2 declarations. All 197 reviewed changes matched. Zero new or stale differences. |
| Shared tests | 31 passed on V1.32.0 and 31 passed on V2. Three release checks passed. |
| [Production consumer](../../scripts/compat/consumer.exs) | 44 passed with the local archive. Includes the consolidated protocol, provider override and offline adapters. |
| Recordings | 2,656 baseline decoder responses and 455 public stream responses. No unexplained differences against V1 main. The six known Google corrections remain separate. |
| Local HTTP | 64 calls per build on the tag, V1 main and V2. No unexplained differences. |
| Unit coverage | 6,329 passed and 10 excluded. All 344 Elixir files in `lib/` were present. Tests hit 23,235 of 25,767 executable lines, or 90.17%. |
| Default suite | 7,075 passed and 68 excluded. |
| Replay suite | 206 passed and 19 skipped. |
| Static checks | `mix quality`, `mix docs --warnings-as-errors` and `git diff --check` passed. |

Run the [compatibility commands](../../scripts/compat/README.md) with live
calls disabled. Use `mix coveralls.json --output-dir tmp/unit-check test/req_llm/ --seed 173`
for unit coverage. Check that every file in `lib/` is present in `cov.json`.
Count numeric entries in those files and divide positive entries by that
count. The combined report also includes support and maintenance code.
Its 84.2% total has a different denominator.

These checks use the local package and offline inputs. The production
consumer excludes optional WebSockex. Elixir warns about its unavailable
success branch. The locked TOML dependency also emits compiler warnings.
No live provider, publication or remote CI run is part of this review.

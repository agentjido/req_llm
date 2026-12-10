# V2 release-candidate evidence

Status: evidence collected on `release/v2` on 2026-12-10, first at `17f3d345`
and again after V2-19A to V2-19C. The
release decision (gate G6) belongs to the owner. Nothing is pushed, tagged, or
published. `mix.exs` still says version 1.32.0.

## Evidence

| Check | Result |
| --- | --- |
| `mix test` | 7148 passed, 68 excluded, in 2 of 2 runs (after V2-19). |
| `mix test test/coverage/ --include coverage` | 207/222 passed, 3 skipped. The 15 failures equal the baseline from before V2-01 (fixtures missing or stale: Azure streaming structured output 6, Google embedding 3, telemetry live 3, OpenAI logprobs 2, Google comprehensive 1). |
| `mix quality` | Format, compile with warnings as errors, Dialyzer (0 errors), Credo strict (no issues) pass. `.dialyzer_ignore.exs` is unchanged. |
| `MIX_ENV=prod mix compile --warnings-as-errors` | Passes. |
| `mix docs` | Builds. 10 warnings, the same count as before V2-11. |
| `mix hex.build --unpack` | Builds a package of 417 files. No test file is in it. Not published. |
| Live provider APIs | Not run. No fixture was recorded. |
| CI | Not run. The branch is local. |

## Preserved contracts

No public function, option, struct, documented callback, default, error,
warning, returned value, or telemetry event changed. The evidence is the
contract tests in `test/contracts/`, the compatibility matrix in
`docs/reference/v2-compatibility-matrix/`, and one equality-proof test for each
migrated path (`test/req_llm/**/*_equality_test.exs`,
`test/req_llm/provider/*reduction*_test.exs`): old functions are kept verbatim
in the test and compared with the new path over tables, every LLMDB catalog
model, and every recorded fixture.

## Internal changes

- A provider is a host and a wire protocol. `ReqLLM.Provider.ResolvedExecution`
  records both before the request runs.
- Provider facts are internal `resolved_*` declarations on first-party provider
  modules, read through `ReqLLM.Provider.Declarations`. Shared modules name no
  provider; a guard test enforces this for the cleaned files.
- Buffered and streamed results share one reduction contract
  (`ReqLLM.Provider.Reduction`), one usage and cost path
  (`ReqLLM.Usage.Pipeline`), one retry policy (`ReqLLM.RetryPolicy`), one HTTP
  error mapping (`ReqLLM.HTTPErrorMapping`), one finish-reason module
  (`ReqLLM.Provider.FinishReason`), one telemetry emitter (`ReqLLM.Telemetry`),
  and one fixture capture module (`ReqLLM.FixtureCapture`).
- The five largest provider files are split by responsibility: `google.ex`
  4,265 to 391 lines, `openai/responses_api.ex` 3,479 to 175, `anthropic.ex`
  2,168 to 356, `azure.ex` 1,996 to 557, `amazon_bedrock.ex` 1,781 to 477.
  `telemetry.ex` 2,564 to 1,266. `stream_server.ex` 1,869 to 1,516.

## Observable changes that are not public contract

- Stacktraces and `FunctionClauseError` text name the internal modules.
- Logger `mfa` metadata of moved log calls names the internal modules.
- Some Req steps are remote captures of internal modules.

## Known risks

1. Where the buffered and streamed paths behaved differently, both behaviors
   are kept as explicit clauses. They are listed as H6 to H13 in the execution
   plan and are candidates for `main`, not fixed here.
2. Partial steps: V2-06 (auth and route are not selected before execution),
   V2-08 (the stream response selects its builder late), V2-17
   (`stream_server.ex` is above its size target), V2-18 (three finish-reason
   tables and seven provider error readers remain). The V2-11 inventory in the
   execution plan lists 14 live old paths and what each migration needs.
3. `ReqLLM.FixtureCapture` is in `lib/` and names two test-support modules,
   resolved at run time.
4. `test/req_llm/embedding_test.exs:471` is flaky (H5).
5. The 15 coverage failures predate V2 and need fixtures recorded against live
   APIs, which needs owner authority.
6. The equality proofs replay recorded fixtures. A provider behavior with no
   fixture has no proof.

## Owner decisions open

- V2-08: may the stream metadata map returned by `MetadataHandle.await/2`
  carry the builder?
- V2-10: plain-map model input.
- V2-19B: may the 32 tests that expect `execution` to be nil at plan time
  change, so that the execution is resolved when the plan is built?
- G6: release decision, version, and whether H6 to H13 go to `main` first.

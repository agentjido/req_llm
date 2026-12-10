---
title: ReqLLM V2 execution plan
status: active
last-reviewed: 2026-12-09
---

# ReqLLM V2 execution plan

## Purpose

Show how the V2 architecture consolidation runs on the `release/v2` branch:
the branch and worktree model, the agent roles, the gate for each Task, the
Task order, and the decisions that the project owner retains.

This plan does not replace the V2 documents. It adds an execution model and a
set of proposed steps.

## Authority

1. The [V2 direction](../decisions/2026-11-15-v2-direction.md) owns the design
   rules and the compatibility shell.
2. The [V2 scope](v2-scope.md) owns the delivery boundary.
3. The [V2 roadmap](v2-roadmap.md) owns steps V2-00 to V2-12 and their
   completion checks.
4. This plan owns how those steps run. It also owns steps V2-13 to V2-18,
   which the owner accepted on 2026-12-09.

The owner granted local commits on `v2/*` branches and merges into
`release/v2` on 2026-12-09. No step in this plan authorizes a push, GitHub
change, live provider call, publication, or release.

## Evidence on 2026-12-09

| Fact | Evidence |
| --- | --- |
| `release/v2` exists at `origin/main` commit `56a74261`. | `git for-each-ref refs/heads/release/v2` |
| The integration worktree is `.claude/worktrees/release-v2`. | `git worktree list` |
| The default suite passes on `roadmap/llmdb-calver-2027`: 6235 passed, 0 failed, 68 excluded. | `mix test` |
| The default suite passes on `release/v2`: 6253 passed, 0 failed, 68 excluded. | `mix test` in the integration worktree |
| A subagent with worktree isolation gets its own worktree and branch under `.claude/worktrees/`. The harness removes it when the agent ends with no change. | Probe agent, 2026-12-09 |
| V2-00 documents merge into `origin/main` without conflict. | `git merge-tree` |
| The V2-03 candidate `refactor/v2-03-model-resolver` merges into `origin/main` without conflict. | `git merge-tree` |
| The V2-03 candidate conflicts with `roadmap/llmdb-calver-2027` in `lib/req_llm.ex`. | `git merge-tree` |
| `lib/` has 101,566 lines. Providers have 47,828 lines. | `wc -l` |
| The sandbox blocks `git worktree add` and writes to `.git/config`. | Write probe failed with "Operation not permitted" |
| GitHub access from this session failed with a TLS certificate error. | `gh pr list` |

The architecture review of 2026-12-09 supplies the line references for the
proposed steps. Three read-only agents produced them. Only a small sample was
checked a second time. Each Task must confirm its own source facts before it
changes code.

## Branch and worktree model

```text
origin/main
  └─ release/v2                 integration branch, one commit per Task
       ├─ v2/01a-router-contracts     Task branch, own worktree
       ├─ v2/03-model-resolver        Task branch, own worktree
       └─ ...
```

- `release/v2` starts at `origin/main`. It receives one commit for each
  accepted Task. Do not rebase it after the first Task lands.
- Each Task has one branch named `v2/<step>-<slug>` and one worktree. The
  Task branch starts at the current `release/v2` commit.
- The lead agent merges `origin/main` into `release/v2` at each gate, and
  before a Task that touches a file changed on `main`. A merge keeps Task
  commits stable.
- Two Tasks run at the same time only when their write scopes do not share a
  file. Confirm this with `git merge-tree` before the second Task starts.
- Run at most three writer Tasks at the same time.

### How worktrees are made

The sandbox blocks `git worktree add`. The lead uses two harness tools:

- The session worktree tool made the integration worktree. Its branch was
  renamed to `release/v2`.
- The subagent tool with worktree isolation makes one worktree for each Task
  agent.

A Task worktree starts on a branch with a generated name. The probe could not
show its base, because `origin/main` and `release/v2` were the same commit.
The documented default base is `origin/main`. Thus each brief starts with
these steps, and the lead confirms them at the first Task:

1. `git merge --ff-only release/v2`
2. `git branch -m v2/<step>-<slug>`
3. Bootstrap the worktree.

`.git/config` is read-only in the sandbox. A branch cannot get an upstream
setting from this session. A push needs an explicit refspec and GitHub
access that this session did not have.

### Worktree bootstrap

A new worktree has no `deps/` or `_build/`. Copy both from the primary
checkout with `cp -Rc`. This is correct only while `mix.lock` is equal on both
branches. If `mix.lock` differs, run `mix deps.get`. Do not set
`LLMDB_CHECKOUT` unless the Task says so.

## Roles

| Role | Who | Responsibility |
| --- | --- | --- |
| Owner and acceptor of gates | Project owner | Scope, grants, reserved decisions, gate acceptance, release. |
| Lead, assigner, integrator | Fable session | Write each Task brief. Create worktrees. Check each diff and gate result. Merge to `release/v2`. Keep the ledger in this file. |
| Assignee, design work | Opus subagent | Steps with a new internal boundary or protocol reduction. |
| Assignee, bounded work | Sonnet subagent | Steps with a clear pattern: caller migration, code moves, contract tests from a matrix. |
| Verifier | A second Opus subagent | An independent verdict at each risk gate. It receives the diff and criteria, not the assignee's conclusion. |

An assignee report is a claim. The lead reads the diff and runs the gate
before a Task is accepted.

## Task gate

Each Task passes all of these checks in its own worktree before it merges:

1. `mix format --check-formatted`
2. `mix compile --warnings-as-errors`
3. `mix test`
4. `mix test test/coverage/ --include coverage`, compared with the coverage
   replay baseline in the progress ledger
5. `mix quality`
6. `git diff release/v2 --stat` shows only files in the Task write scope.
7. No public function, struct field, option, callback, default, or telemetry
   name changed. The contract suites from V2-01 are the evidence.
8. No comment in a function body. No change to `CHANGELOG.md`.

The checks use recorded fixtures only. A Task that needs a new recording
stops, because a recording needs a live provider call.

## Task brief

Each brief gives the assignee:

- the step ID, the goal, and the roadmap completion check;
- the write scope as a list of files, and files it must not change;
- the source facts to confirm first, with file and line;
- the old path that must stay until the check passes;
- the gate commands; and
- the stop conditions from this plan.

## Task order

Model: O is Opus, S is Sonnet. "Roadmap" steps come from the V2 roadmap
without change. "Added" steps are defined below.

| Wave | Step | Source | Model | Write scope | Starts when |
| --- | --- | --- | --- | --- | --- |
| 0 | V2-00 documents on `release/v2` | Roadmap | Lead | `docs/` | G0 |
| 1 | V2-01A Router contracts | Roadmap | S | New files in `test/contracts/` | V2-00 |
| 1 | V2-01B Wrapper platform contracts | Roadmap | O | New files in `test/contracts/` | V2-00 |
| 1 | V2-01C Value-shape contracts | Roadmap | S | New files in `test/contracts/` | V2-00 |
| 1 | V2-01D Stream contracts, with buffered and streamed parity | Roadmap | O | New files in `test/contracts/` | V2-00 |
| 1 | V2-01E Telemetry contracts | Roadmap | S | New files in `test/contracts/` | V2-00 |
| 1 | V2-01F Ledger reconciliation | Roadmap | Lead | `priv/deprecations.json`, guide | V2-00 |
| 2 | V2-02 Operation descriptor | Roadmap | O | `model_operation.ex` and its readers | G1 |
| 2 | V2-03 Model resolver | Roadmap | S | `req_llm.ex`, `model_resolver.ex` | G1 and the LLMDB branch on `main` |
| 2 | V2-07 Split `Provider.Defaults` | Roadmap | O | `provider/defaults.ex`, new `provider/defaults/*` | G1 |
| 3 | V2-10 Context accessors | Roadmap | S | Context readers in `lib/` | V2-07 |
| 3 | V2-04 Router-aware planning | Roadmap | O | `request_plan*`, `runtime.ex`, one operation | V2-02, V2-03 |
| 4 | V2-05A to V2-05J Operation planning | Roadmap | S | One operation module for each step | G2 |
| 5 | V2-06 `ResolvedExecution` | Roadmap | O | `provider/adapter.ex`, `provider_dispatch.ex`, `runtime.ex` | V2-05J |
| 6 | V2-14A Reasoning rules leave `telemetry.ex` | Added | O | See below | G3 |
| 6 | V2-15A Wrapper platforms use shared Anthropic helpers | Added | O | See below | G3 |
| 6 | V2-08 Reduction contract | Roadmap | O | `provider/response_builder.ex`, `chunk_accumulator.ex` | G3 |
| 7 | V2-09A to V2-09D Reduction by protocol family | Roadmap | O | One protocol family for each step | V2-08 |
| 8 | V2-14B Remaining provider branches leave core modules | Added | O | See below | G4 for all families |
| 8 | V2-15B Wrapper platforms use shared OpenAI-compatible decode | Added | O | See below | G4 for all families |
| 8 | V2-13 One owner for each cross-cutting concern | Added | O | See below | G4 for all families |
| 8 | V2-16 Split large provider modules | Added | S | One provider module for each step | G4 for that family |
| 8 | V2-18 Remove small duplicates | Added | S | See below | V2-05J |
| 9 | V2-17 Reduce `StreamServer` to queue and lifecycle | Added | O | `stream_server.ex`, `streaming/*` | V2-13 |
| 10 | V2-11 Remove old branches | Roadmap | S | One old branch for each step | G5 |
| 11 | V2-12 Release candidate evidence | Roadmap | Lead | Release notes | G6 |

Wave 1 Tasks add new test files only. They can run at the same time.

Wave 4 follows the roadmap order. Two V2-05 steps can run at the same time
only when `git merge-tree` shows no shared file.

## Added steps

These steps come from the 2026-12-09 review. Each one stays inside the
compatibility shell. Each one follows the expand, migrate, and remove rule.

| Step | Change | Direct completion check | Old path and rollback | Depends on |
| --- | --- | --- | --- | --- |
| V2-13A | One usage and cost path for buffered and streamed results. Today `step/usage.ex` and `stream_server.ex` each have one. | Usage and cost values are equal on both paths for each protocol family. | Keep the stream copy until parity passes. Revert the stream caller. | V2-06, V2-09D |
| V2-13B | One retry policy and one error mapping. Today `step/{retry,error}.ex` and `streaming/{retry,failure}.ex` each have one. | Retry count, delay, and error structs are equal on both paths. | Keep both callers on their old module until parity passes. | V2-09D |
| V2-13C | One telemetry emission path. | The telemetry contract from V2-01E passes with no event, metadata, or measurement change. | Revert the stream emitter to its old functions. | V2-13A |
| V2-13D | One fixture capture path. Remove test-support lookups from runtime modules where the fixture step can own them. | Recorded fixtures replay without change. | Revert the caller group. | V2-13B |
| V2-14A | Move reasoning rules for each provider out of `telemetry.ex` to the protocol owner. About 1,060 lines. | Reasoning telemetry is equal for each provider family and wrapper platform. | Keep the old functions until each family moves. Revert one family. | V2-06 |
| V2-14B | Replace the remaining core branches on provider identity with values on `ResolvedExecution`. The review found about 25 sites. | A search finds no provider atom or provider module name in core modules outside dispatch. Contracts pass. | Move one site group for each pull request. Revert that group. | V2-06, V2-08 |
| V2-15A | Azure, Vertex, and Bedrock use the shared Anthropic helpers for tools, reasoning translation, and token limits. | Fixtures for each platform pass with equal request bodies. | Where the copies differ, keep the difference as an explicit input. Revert one platform. | V2-07 |
| V2-15B | Wrapper platforms use the shared OpenAI-compatible decode. `extract_and_set_object` has 9 definitions today. | Fixtures for each platform pass with equal responses. | Revert one platform. | V2-07, V2-09A |
| V2-16A to V2-16E | Split `google.ex`, `openai/responses_api.ex`, `anthropic.ex`, `azure.ex`, and `amazon_bedrock.ex` by responsibility. Module names and public functions stay. | Code moves only. Provider fixtures and extension contracts pass. | Revert the move commit. | The V2-09 step for that family |
| V2-17 | `StreamServer` keeps the queue, back pressure, and lifecycle. Decode, usage, fixture, and telemetry work move to their owners. | Stream contracts for order, terminal behavior, and cancellation pass. | Keep the old callbacks until each concern moves. | V2-13A to V2-13D |
| V2-18 | One finish-reason normalizer and one HTTP status error handler in core modules. | Search shows one definition of each. Error messages are equal. | Revert the caller group. | V2-05J |
| V2-06B | Each first-party provider module states its wire protocol for a request in an internal function. `Provider.Adapter` asks the module. | Each provider and each wrapper platform format resolves to the correct protocol. A custom provider resolves to `:provider` and gets no new function. | Remove the function from the modules. The adapter returns `:provider`. | V2-06 |

V2-11 also depends on V2-13 to V2-18.

A copy that has drifted is not always safe to merge. When two copies differ,
the Task records the difference as a contract case first. A fix to the
difference is a separate `fix:` change on `main`.

## Changes for `main`, not for `release/v2`

These are small corrections. They do not depend on V2.

| Item | Change |
| --- | --- |
| H1 | Declare `:telemetry` in `mix.exs`. It is a transitive dependency today. |
| H2 | Remove `ReqLLM.Model.Metadata`, `ReqLLM.Metadata`, and `ReqLLM.Capability` from the documentation groups in `mix.exs`. These modules do not exist. |
| H3 | Correct `AGENTS.md`. It names `ReqLLM.Provider.DSL`, which does not exist. |
| H4 | Find out if option processing differs between buffered and streamed requests. 20 of 36 files that define `attach_stream` call `Options.process`. This can be a defect. |
| H5 | `test/req_llm/embedding_test.exs:471` fails at random. Its telemetry handler receives `[:req_llm, :request, :start]` events from other async tests and reads `request_payload` from the first one. Filter the event by request, or make the test synchronous. |
| H6 | `Streaming.start_stream/4` accepts any `:operation` atom. For an operation other than `:chat`, `:object`, or `:image`, the `StreamServer` stops with `KeyError :text_bytes` (`telemetry.ex:364`) on the first text chunk. Refuse the operation at the start, or make the telemetry summary total. |
| H7 | `ResponseBuilder.for_model/1` selects a builder that does not agree with the wire protocol of the request: Azure Responses models with a flat `"wire_protocol"` key, Azure Anthropic, and Bedrock Anthropic get the default builder; 26 Bedrock InvokeModel requests and 2 Converse requests get the Responses builder; 23 Vertex OpenAI-compatible and Mistral models and Google Interactions requests get the Google builder. Find out which of these give a wrong streamed response. |
| H8 | On Azure and Vertex, `reasoning_effort: "none"` as a string gives no budget, and the token limit step raises on `nil + 201`. Azure and Vertex send `tool_choice` without normalization. Vertex keeps `reasoning_effort` and `reasoning_token_budget` in the options for a model without reasoning. |
| H9 | Retry and error rules differ between buffered and streamed requests. Buffered retries 408, 429, 500, 502, 503, 504, and 529; streamed retries 429 only. Streamed reads `Retry-After` with `Integer.parse`: an HTTP date gives 1000 ms, and a negative value gives a negative delay. Only the streamed error has `provider_code`, `kind`, and `retryable`. `Step.Error` logs "OpenAI error response" for each provider. Decide one rule. |
| H10 | Usage differs between buffered and streamed results. Buffered reads pricing facts from the body; streamed reads `provider_meta`, and so does not see an Anthropic `service_tier`. Buffered `Response.usage` keeps the builder's `input_tokens`. A stream whose terminal chunk comes before the usage chunk emits the stop event with `usage: nil`. |
| H11 | Azure sends a `json_schema` `response_format`, but its object extraction does not read JSON text, so the object is `nil`. ZAI takes the arguments of the first tool call of any name as the object. The Bedrock OpenAI-format decode maps `content_filter` to `:stop` and drops thinking text. |
| H12 | The Codex retry in `providers/openai_codex.ex` reads `request.options[:retry_count]`, which looks unset, so the delay is probably always 1000 ms. Buffered and streamed telemetry differ in usage shape, `response_summary.finish_reason` (streamed only), `max_tokens` in `request_options` (buffered only), and the error term. `finalize_message_metadata` adds `:message` to stream metadata only when a telemetry context exists. Found in V2-18 and V2-13C. |
| H13 | Billing buffered fixture capture writes `x-amz-security-token`, `x-auth-token`, `access-token`, and similar request headers unredacted; `Transcript` redacts only its shorter list. A stream that fails with HTTP status 400 or more, and a cancelled stream, are never saved as fixtures. `ModelResolver.resolve(42, lookup)` raises `KeyError`. `Availability` raises when `config :req_llm, :azure` is a map. Found in V2-13D and V2-14C. |

## Gates

| Gate | When | Owner decides |
| --- | --- | --- |
| G0 | Before any Task | Decisions D1 to D5 below. |
| G1 | After Wave 1 | The compatibility matrix is complete enough to protect the migration. |
| G2 | After V2-04 | The planning design is correct before ten operation migrations start. |
| V2-05A | Complete 2026-12-10 | `v2/05a-generation-planning` | `db8a3ace` | Object, text stream, and object stream use `Input.resolve` and `from_input`. `generation.ex` calls no old constructor. 11 tests added. |
| V2-05B to V2-05E | Complete 2026-12-10 | `v2/05b-e-operation-planning` | `974f87ec`, `7e962bfb`, `15690931`, `54078259` | Embedding, rerank, image, speech, transcription. 7 tests added. |
| V2-05F to V2-05I | Complete 2026-12-10 | `v2/05f-i-operation-planning` | `656e3f0f`, `5d648d1d`, `cfb7eff4`, `3b67e81a` | OCR, video, compaction, evaluation. 6 tests added. Video upload and evaluation build the input struct directly because their model is already resolved. |
| V2-05A to V2-05I gate | Passed 2026-12-10 on `db8a3ace` | | | `mix test`: 6718 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. Old constructors still have callers in `streaming.ex`, `stream_server.ex`, `providers/openai.ex`, `providers/anthropic.ex`, and `request_plan/diagnostic.ex`. |
| V2-05J | Complete 2026-12-10 | `v2/05j-stream-operation-planning` | `03454590` | `Streaming.start_stream/4` and the two `StreamServer` start functions plan through the new internal `RequestPlan.from_stream_input/3`. An operation with no stream result policy, or an unknown operation atom, plans as before, because such calls start a stream today. 62 tests added. `mix test`: 6780 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. `RequestPlan.build` still has callers in `providers/openai.ex`, `providers/anthropic.ex`, and `request_plan/diagnostic.ex`. |
| V2-06 | Complete 2026-12-10 | `v2/06-resolved-execution` | `316cb495` | New internal `Provider.ResolvedExecution`. `Runtime` resolves it one time for each request through `Provider.Adapter.resolve_execution/1`. `Runtime` and the stream start path read the provider module and the transport from it. 38 tests added. `mix test`: 6818 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. Not done: authentication and route are not selected before execution, because each provider builds them in its Req pipeline. The plan constructors do not fill `execution`, because existing tests compare plans from old and new constructors. `wire_protocol` is `:provider` for most hosts; V2-06B corrects this. |
| V2-06B | Complete 2026-12-10 | `v2/06b-wire-protocol` | `5fefa721` | Each of the 40 first-party provider modules has the internal `resolved_wire_protocol/3`. The adapter asks the module and names no provider. Protocols: `:openai_chat`, `:openai_responses`, `:anthropic_messages`, `:google_gemini`, `:google_interactions`, `:bedrock_converse`, `:bedrock_meta_llama`, `:cohere_rerank`, `:provider`. A custom provider gets no new function. `mix test`: 6836 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. |
| G3 | Not stopped, by owner instruction of 2026-12-10 | | | V2-06 and V2-07 are complete. Wrapper platform and custom provider contracts pass. |
| V2-14A | Complete 2026-12-10 | `v2/14a-reasoning-rules` | `318b8ec0` | The reasoning rules moved from `telemetry.ex` to the new internal `ReqLLM.Telemetry.Reasoning` (804 lines). `telemetry.ex` has 1,747 lines, down from 2,564, and names no provider. 15 provider modules and 5 wrapper formatters state their reasoning contract in internal functions. The equality test compares all catalog models with the old functions. Not moved: the advisory rules in `provider/reasoning.ex`. `mix test`: 6845 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. |
| V2-08 | Complete in part 2026-12-10 | `v2/08-reduction-contract` | `451fc159` | Eight provider modules state their response builder in the internal `resolved_response_builder/1`. `ResponseBuilder.for_model/1` names no provider and gives equal results for all catalog models. New internal `ReqLLM.Provider.Reduction` defines the reduction value and two callbacks; no request uses it yet. New test support `ReqLLM.Test.ReductionParity` pins the buffered and streamed differences for five protocol families. Not done: the stream response still selects the builder late. The only internal carrier is the metadata map that `MetadataHandle.await/2` returns, and a new key changes a returned value. Owner decision necessary. The late call gives the same builder. With V2-14A: `mix test`: 6867 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. |
| V2-15A | Complete 2026-12-10 | `v2/15a-wrapper-anthropic` | `fbf7c6ee` | The Azure, Vertex, and Bedrock Anthropic formatters use shared functions in `anthropic/adapter_helpers.ex` and `anthropic/platform_reasoning.ex` for tools, token limits, structured output preparation, response decode, and reasoning translation. 859 lines became 569. Each host difference is an explicit option. The equality test makes 4,556 comparisons with the old functions. Not public, but different: an invalid tool entry raises `FunctionClauseError` from the shared function, and the Azure reasoning warning has `PlatformReasoning` as Logger module metadata. The native Anthropic tool, token, and object paths stay apart; see V2-15B. |
| V2-09A | Complete 2026-12-10 | `v2/09a-openai-reduction` | `4bc9a29a` | `Provider.Defaults.ResponseBuilder` and `OpenAI.ResponsesAPI.ResponseBuilder` implement the `Reduction` callbacks. Buffered and streamed output for OpenAI Chat, OpenAI-compatible hosts, and OpenAI Responses goes through `from_buffered/3` or `reduce_output/4`, then `to_response/2`. 2,191 recorded fixtures give equal responses with the old builders. The lead restored `nil` stream metadata as an accepted input. With V2-15A: `mix test`: 6888 passed in 2 of 2 runs. |
| V2-14B | Complete in part 2026-12-10 | `v2/14b-provider-branches` | `758f4681` | Eight groups of provider branches moved from core modules to internal functions on the provider modules: reasoning advisories, pricing, Gemini JSON object mode, rerank, OCR, catalog base URL, image streaming, and anonymous authentication. New internal `ReqLLM.Provider.Declarations` finds the functions. A guard test fails if a provider name returns to a cleaned file. Not moved: `request_plan.ex` surfaces, `model_resolver.ex`, `model_operation.ex`, `video.ex`, `availability.ex`, `doctor.ex`, `telemetry/request_options.ex`, `model_helpers.ex`. With V2-15A and V2-09A: `mix test`: 6906 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. |
| V2-09B | Complete 2026-12-10 | `v2/09b-anthropic-reduction` | `b41902c1` | `Anthropic.ResponseBuilder` implements the `Reduction` callbacks. Buffered and streamed Anthropic Messages output, for Anthropic, Azure, Vertex, and Bedrock, goes through one `to_response/2`. 334 recorded fixtures give equal responses with the old builder. |
| V2-09C | Complete 2026-12-10 | `v2/09c-google-reduction` | `edb42fa1` | `Google.ResponseBuilder` implements the `Reduction` callbacks. The buffered Gemini decode in `google.ex` now goes through the builder. 230 recorded fixtures give equal responses with the old code. Five small functions are in `google.ex` and in the builder; V2-16A removes the second copy. |
| V2-09D | Complete 2026-12-10 | `v2/09d-other-reduction` | `d5d4b0a8` | The MiniMax, Reflection, and xAI builders implement the `Reduction` callbacks. New `AmazonBedrock.Converse.ResponseBuilder`; `Converse.parse_response` is a thin wrapper. 388 recorded fixtures give equal responses. The MiniMax and Reflection buffered decode still goes through the default decoder, which uses the contract. Generation paths that do not use the contract: `amazon_bedrock/openai.ex`, `amazon_bedrock/meta/llama.ex`. With V2-09B and V2-09C: `mix test`: 6934 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. |
| V2-15B | Complete in part 2026-12-10 | `v2/15b-shared-decode` | `6f79bd52` | New internal `ReqLLM.Provider.ObjectExtraction`. The Azure, Vertex, and Bedrock OpenAI-format copies of `extract_and_set_object` use it; the Anthropic helper delegates to it. 9 definitions became 6. The ZAI, Anthropic, xAI, and default definitions give different results and stay. The Converse builder has an equal copy that stays for now. The Bedrock OpenAI-format decode stays hand-written, because it gives different values. No Vertex OpenAI-compatible fixture exists. |
| V2-13B | Complete 2026-12-10 | `v2/13b-retry-error` | `04d94ac7` | New internal `ReqLLM.RetryPolicy` and `ReqLLM.HTTPErrorMapping`. `step/retry.ex`, `step/error.ex`, `streaming/retry.ex`, and `streaming/failure.ex` call them. The buffered and streamed rules differ in almost all points; each stays as a `:buffered` or `:stream` clause. About 93,000 comparisons with the old functions. Error stacktraces show the new module. |
| V2-13A | Complete 2026-12-10 | `v2/13a-usage-path` | `99e9b829` | New internal `ReqLLM.Usage.Pipeline`. `step/usage.ex` (227 to 137 lines) and `stream_server.ex` call it for normalization, pricing context, and cost. Eight buffered and streamed differences stay as explicit clauses. About 55,000 comparisons with the old functions. With V2-15B and V2-13B: `mix test`: 6953 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. |
| V2-16A | Complete 2026-12-10 | `v2/16a-split-google` | `c007e524` | `google.ex` 4,265 to 391 lines. Eleven internal modules under `providers/google/`. Public functions, docs, and specs are equal before and after. 2,990 of 3,081 code lines moved unchanged; the rest are `__MODULE__` replaced by the module name, `defp` to `def` on 39 functions, and delegation heads. The five helpers that V2-09C duplicated now have one definition each. Oddities left: `:object` runs `reject_object_tools_before_gemini_3` twice; the moduledoc says `google_api_version` defaults to "v1" and the code uses "v1beta"; `tool_result_call_id/1` has no catch-all clause. Lead gate on `release/v2` for the three together: 6953 passed in 2 of 2 runs, coverage replay 207/222 with the same 15 failures as the baseline, `mix quality` passed. |
| V2-16B | Complete 2026-12-10 | `v2/16b-split-responses-api` | `1be8465e` | `openai/responses_api.ex` 3,479 to 175 lines. Ten internal modules under `openai/responses_api/`. Public surface equal. 2,397 of 2,484 code lines moved unchanged; the 87 others are `defp` to `def` on 43 functions. Observable: three Logger calls now carry the internal module in `mfa` metadata. Lead gate on `release/v2` for the three together: 6953 passed in 2 of 2 runs, coverage replay 207/222 with the same 15 failures as the baseline, `mix quality` passed. |
| V2-16C | Complete 2026-12-10 | `v2/16c-split-anthropic` | `9931ee55` | `anthropic.ex` 2,168 to 356 lines. Ten internal modules under `providers/anthropic/`. Public surface equal. `normalize_tool_choice`, `tool_to_anthropic_format`, and `build_tool_search_tool` stay in place because they have no catch-all clause. Observable: one Logger call carries `PromptCaching` in `mfa`; the `encode_body` and `decode_response` Req steps are remote captures. Oddities left: `attach` sets `:req_llm_model` twice; `prepare_request(:object)` raises `MatchError` on a bad model; `default_max_tokens` ignores the model. Lead gate on `release/v2` for the three together: 6953 passed in 2 of 2 runs, coverage replay 207/222 with the same 15 failures as the baseline, `mix quality` passed. |
| V2-16D | Complete 2026-12-10 | `v2/16de-split-azure-bedrock` | `c9dfc282` | `azure.ex` 1,996 to 557 lines (the moduledoc and option schema stay). Eight internal modules under `providers/azure/`. Public surface equal. Observable: Logger calls in moved code carry the internal module in `mfa`. Oddity left: the moduledoc says to edit `@model_families` "in this module"; it is now in `Azure.ModelFamily`. Lead gate on `release/v2` for both: 6953 passed in 2 of 2 runs, coverage replay equal to the baseline, `mix quality` passed. |
| V2-16E | Complete 2026-12-10 | `v2/16de-split-azure-bedrock` | `19a54290` | `amazon_bedrock.ex` 1,781 to 477 lines. Nine internal modules under `providers/amazon_bedrock/`. Public surface equal. Observable: the embedding decode Req step is a remote capture of `AmazonBedrock.ResponseDecoder`. Lead gate on `release/v2` for both: 6953 passed in 2 of 2 runs, coverage replay equal to the baseline, `mix quality` passed. |
| V2-18 | Partial 2026-12-10 | `v2/18-finish-reason-http-status` | `688bbcd3` | New internal `ReqLLM.Provider.FinishReason`: 11 of 14 mapping tables moved, one clause for each vocabulary; tables for the same protocol that differ stay separate clauses. The nine operation modules build the HTTP status error through `HTTPErrorMapping` (new `:operation` clause). Left: tables in `stream_server.ex` (two) and `telemetry.ex`; status-based mappers in Google Interactions, `openai/realtime/event_projector.ex`, `openai/responses/background.ex`; seven provider error readers that return `API.Response` with provider text; the Codex retry policy (different statuses, no jitter, ignores `Retry-After`). Lead gate on `release/v2` for V2-18 and V2-13C together with the two test fixes: 7107 passed; one run of two had the known flaky `embedding_test.exs:471` (H5) only. Coverage replay equal to the baseline, `mix quality` passed. |
| V2-13C | Complete 2026-12-10 | `v2/13c-telemetry-path` | `58918ae1` | Callers pass facts to `ReqLLM.Telemetry`; builders `lifecycle_context/4`, `start_stream/5`, `retry_event/5`, `token_usage_facts/2`, `stop_stream`, `exception_stream`. `telemetry.ex` 1,747 to 1,266 lines; new `telemetry/payload.ex` and `telemetry/summary.ex`. Snapshot of 147 sequences (437 events) from the old code is reproduced. Buffered and streamed usage shapes on token-usage and stop events stay as explicit clauses. Left: the direct emit in `provider/chunk_accumulator.ex`. The `usage_late` scenario only reorders fixture events. Lead fixes: the snapshot test ignores `Splode.Stacktrace` values (V2-18 changed the frames); three reduction tests run with `async: false` because their unverified-model warnings reached the stderr capture of `xai_test.exs:216`. For V2-17, about 460 lines of usage merge, fixture capture, chunk shaping, telemetry hooks, object accumulation, and decode remain in `stream_server.ex`. Lead gate on `release/v2` for V2-18 and V2-13C together with the two test fixes: 7107 passed; one run of two had the known flaky `embedding_test.exs:471` (H5) only. Coverage replay equal to the baseline, `mix quality` passed. |
| V2-14C | Complete 2026-12-10 | `v2/14c-provider-identity-remainder` | `8d4e2332` | The remainder of V2-14B. Provider facts moved out of `request_plan.ex` (15 to 0 code occurrences), `model_resolver.ex` (16 to 2), `model_operation.ex` (7 to 0), `video.ex`, `availability.ex`, and `doctor.ex` into twelve new `resolved_*` declarations. `Declarations` gained `first_party_named/3`, `first_party_ids/2`, and `first_party_module?/3`. Stay: an example in an error message and a struct-key placeholder in `model_resolver.ex`; `model_helpers.ex`, which reads `LLMDB.model(:anthropic, id)` for the public `anthropic_*` helpers. Five files added to the guard list. Equality test: old `ModelResolver`, `ModelOperation`, `Availability`, and `Doctor` copied verbatim and compared over every catalog model, every provider id, a third-party module, and a custom module registered as `:openai`. Oddities left: `ModelResolver.resolve(42, lookup)` raises `KeyError`; `Availability` raises when `config :req_llm, :azure` is a map. The commit applied onto the base the Task tested: 7121 passed in 2 of 2 runs, coverage replay equal to the baseline, `mix quality` passed. |
| V2-13D | Complete 2026-12-10 | `v2/17-stream-server` | `f39a7cea` | New internal `ReqLLM.FixtureCapture` owns buffered, streamed, and billing capture as explicit clauses (`capture_chunk/4`, `save_stream/1`, `record`, `request_meta/3`, `response_meta/2`). `test/support/fixture.ex` and `test/support/billing/capture.ex` changed because the owner lived there. Files are byte-equal to the old code over about 330 cases. Not moved: the billing stream observer in `finch_client.ex`, `test/support/web_socket_fixture.ex`. Note: the module is in `lib/` and names `ReqLLM.Test.VCR` and `ReqLLM.Test.ChunkCollector` as atoms resolved at run time; the prod compile passes. A mutation of `cookie` redaction was not detected because `Transcript` redacts it again. Lead gate on `release/v2` with V2-14C, V2-13D, and V2-17 together: 7132 passed; one run of two had the known flaky `embedding_test.exs:471` (H5) only. Coverage replay equal to the baseline, `mix quality` passed, `MIX_ENV=prod mix compile --warnings-as-errors` passed. |
| V2-17 | Partial 2026-12-10 | `v2/17-stream-server` | `96eaf976` | `stream_server.ex` 1,846 to 1,516 lines (target about 900 not reached: 414 lines are public docs and specs, the rest is the GenServer, queue, back pressure, timeouts, and lifecycle). Moved: `Usage.StreamMerge`, `StreamServer.PublicChunk`, `.BuiltinToolTiming`, `.ObjectJSON`, `.Message`, `.FinalMetadata`, `.Decode`, `Telemetry.StreamHooks`; the stream finish-reason table is `FinishReason.normalize(:public_stream, _)`. Left: `flush_stream_state` (a split would change the order of protocol flush, enqueue, and provider flush). New structure test forbids telemetry emits, fixture writes, pricing, and decode calls in `stream_server.ex`. Stream suite passed 5 of 5 runs (821 tests). Lead gate on `release/v2` with V2-14C, V2-13D, and V2-17 together: 7132 passed; one run of two had the known flaky `embedding_test.exs:471` (H5) only. Coverage replay equal to the baseline, `mix quality` passed, `MIX_ENV=prod mix compile --warnings-as-errors` passed. |
| V2-11 | Partial 2026-12-10 | `v2/11-remove-old-paths` | `0e448432` to `17f3d345` | G5 not stopped, by owner instruction; only dead and exact-duplicate internal code was removed. Five dead internal functions removed (32 lines; all predate V2), three duplicates folded into `ReqLLM.Provider.ObjectExtraction`, 14 live old paths and 4 public groups left. See "V2-11 inventory". `AGENTS.md`, `CONTRIBUTING.md`, `guides/adding_a_provider.md`, and the compatibility matrix README describe the current structure; four moduledoc sentences in Azure and `Defaults.ResponseBuilder` corrected. `release/v2` fast-forwarded to the Task branch, which had passed: 7131 passed in 2 of 2 runs (one test of a removed function deleted), coverage replay equal to the baseline, `mix quality` and the prod compile passed, `mix docs` 10 warnings as before. |
| V2-12 | Evidence collected 2026-12-10 | `release/v2` | (this commit) | See [release-candidate evidence](v2-release-candidate.md). Package dry run and docs build pass. CI and live APIs not run. G6 (release decision) is open for the owner. |
| V2-19A | Complete 2026-12-10 | `v2/19a-reduction-leftovers` | `fe2bc567`, `98ba8f18`, `8cd5ba72` | Live old paths from the V2-11 inventory. Bedrock OpenAI-format and Meta Llama buffered responses go through `Reduction` (new `AmazonBedrock.OpenAI.ResponseBuilder`, `Meta.Llama.ResponseBuilder`; selected by the formatter, because `resolved_response_builder/1` would change the public `for_model/1` result). `build_buffered_response/3` removed from three builders; two reduction tests now call the production path with equal comparison counts. ZAI, xAI, and Anthropic object rules are named options of `ObjectExtraction` (`pick: :first`, `text: :without_tool_calls`, `text: :first_text_part`). Stays: `Reduction.builder_response/2` (`reduction_test.exs` calls it). No native Llama stream fixture exists. Lead gate on `release/v2` for V2-19A, V2-19B, and V2-19C together: 7148 passed in 2 of 2 runs, coverage replay equal to the baseline, `mix quality` and the prod compile passed. |
| V2-19B | Partial 2026-12-10 | `v2/19b-request-plan-build` | `64403dc7` | `RequestPlan.build/3` builds through `Input.resolve` and `from_input/4` with two named options (`surface:`, `operation_policy: false`) that keep its strict behavior; 201,299 comparisons with the old constructor are equal. Stopped: filling `execution` at plan time fails 32 existing tests (one asserts every constructor leaves it nil; the others compare whole plans across constructors). Owner decision: may those tests change. V2-06 remainder needs a credential-source declaration for each provider and base URL and path on `ResolvedExecution`. Lead gate on `release/v2` for V2-19A, V2-19B, and V2-19C together: 7148 passed in 2 of 2 runs, coverage replay equal to the baseline, `mix quality` and the prod compile passed. |
| V2-19C | Complete 2026-12-10 | `v2/19c-telemetry-finish-leftovers` | `3c37a53f`, `0d1f490c`, `52b6bd07` | `tool_call_args_lost` is emitted by `ReqLLM.Telemetry`; a structure test forbids emits elsewhere in `lib/`. Both finish-reason tables of `telemetry.ex` are `FinishReason` clauses (`:telemetry_stream`, `:telemetry_summary`). The Codex retry rule is `RetryPolicy.decide(:codex, ...)` with about 325,000 equal comparisons. H12 confirmed: the Codex delay is 1000 ms at every attempt, because Req keeps the count in `private[:req_retry_count]` and the code reads `options[:retry_count]`. Stay: status-based finish mappers in Google Interactions and the OpenAI Responses, realtime, and background modules. Lead gate on `release/v2` for V2-19A, V2-19B, and V2-19C together: 7148 passed in 2 of 2 runs, coverage replay equal to the baseline, `mix quality` and the prod compile passed. |
| G3 | After V2-06 and V2-07 | Provider compatibility holds for wrapper platforms and custom providers. |
| G4 | After each V2-09 step | Response and stream results are equal for that protocol family. |
| G5 | Before V2-11 | The list of old branches to remove. |
| G6 | Before V2-12 | The complete compatibility matrix and the release decision. |

The lead stops at each gate and reports the evidence. A second Opus verifier
gives a verdict at G2, G3, and G4.

## Decisions for the owner

The owner resolved these decisions on 2026-12-09.

| ID | Question | Resolution |
| --- | --- | --- |
| D1 | Is the 2026-11-15 V2 direction still the authority? Can V2-00 land on `release/v2`? | Yes. |
| D2 | Which lands first: `roadmap/llmdb-calver-2027` or V2-03? They conflict in `lib/req_llm.ex`. | The LLMDB branch lands on `main` first. Then `release/v2` takes `main`, and V2-03 is made again on the new code. V2-03 waits for that merge. |
| D3 | Are steps V2-13 to V2-18 in the V2 scope? | Yes. |
| D4 | Can the lead commit on `v2/*` branches and merge to `release/v2`? | Yes, local only. A push or pull request needs a new grant. |
| D5 | Can a provider get a new optional callback when a core branch moves to the provider? | Yes for first-party use, marked internal. A public callback needs its own decision. |

## Not in this plan

The review also named these ideas. The V2 scope excludes each one. Each needs
a separate owner decision and is a candidate for a later major version.

- Hide internal modules from the documentation.
- Move the OpenTelemetry bridge, Kino, and maintainer tools to other packages.
- Serve thin providers from LLMDB data and remove their modules.
- Move metadata patches for a provider from ReqLLM to LLMDB.
- Remove deprecated functions.

## Stop conditions

The lead holds the affected Task and reports to the owner when:

- a check needs a public contract change to pass;
- a fixture needs a new recording;
- the same check fails three times;
- a Task needs a file outside its write scope;
- `main` changes a file that an open Task also changes; or
- a grant from G0 does not cover the next action.

Independent Tasks continue.

## Progress ledger

Mark a step complete only when its commit is on `release/v2` and its gate
evidence is recorded here.

| Step | State | Branch | Commit on `release/v2` | Gate evidence |
| --- | --- | --- | --- | --- |
| G0 | Complete 2026-12-09 | | | Owner resolved D1 to D5. |
| V2-00 | Complete 2026-12-09 | `docs/v2-architecture-consolidation` | `a87c4db1` | Merge without conflict. |
| V2-01A | Complete 2026-12-09 | `v2/01a-model-input-router-contracts` | `1b588739` | 43 tests pass. |
| V2-01B | Complete 2026-12-09 | `v2/01b-wrapper-platform-contracts` | `93c39fe2` | 56 tests pass. |
| V2-01C | Complete 2026-12-09 | `v2/01c-value-shape-contracts` | `04947fa8` | 156 tests pass. |
| V2-01D | Complete 2026-12-09 | `v2/01d-stream-contracts` | `a1b21fc4` | 92 tests pass. |
| V2-01E | Complete 2026-12-09 | `v2/01e-telemetry-contracts` | `557369a8` | 55 tests pass. |
| V2-01F | Complete 2026-12-10 | | `2f3c8744` | The owner said to proceed. The 4 bang streaming deprecations and the 4 migration checks are `unapproved` and not actionable. `mix req_llm.migration_audit` now exits 0 for them. Two test files and the audit guide changed to match. |
| G1 | Accepted 2026-12-09. The owner said to proceed with the next batch. | | | `mix test`: 6655 passed, 0 failed. `mix quality`: passed. Coverage replay: 207 of 222 passed, equal to the baseline below. |
| V2-07 | Complete 2026-12-09 | `v2/07-split-provider-defaults` | `dc99f3ed` | `defaults.ex` 2,257 to 550 lines, 7 internal modules. Public functions, docs status, specs, and `__using__` output equal to before. Line compare shows a verbatim move. |
| V2-02 | Complete 2026-12-09 | `v2/02-operation-descriptor` | `f0eff601` | 14 execution operations in the descriptor. `ModelInput` and `RequestPlan` read it. 20 tests added. |
| Wave 2 gate | Passed 2026-12-09 on `f0eff601` | | | `mix test`: 6675 passed, 0 failed. `mix quality`: passed. Coverage replay: 207 of 222, same failed tests as the baseline. |
| V2-10 | Complete in part 2026-12-09 | `v2/10-context-accessors` | `51924969` | About 43 read sites that assert the struct use `Context.to_list/1` or the internal `Context.tools/1`. Sites with no struct assertion, clause-selecting patterns, and `Map.get(context, :tools, ...)` reads stay. `mix test`: 6675 passed in 4 of 6 runs; the other 2 runs failed the test in H5 only. `mix quality`: passed. Coverage replay equal to the baseline. |
| V2-03 | Complete 2026-12-09 | `refactor/v2-03-model-resolver` (cherry-pick of `4d3bb4d6`) | `9f7ab8a3` | The owner changed D2 on 2026-12-09: V2-03 starts before the LLMDB branch lands. `lib/req_llm.ex` 1,929 to 1,375 lines; `model_resolver.ex` 617 lines. Line compare shows a move with a provider lookup argument and returned warnings. `mix test`: 6680 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. The LLMDB branch must be reconciled with `model_resolver.ex` when it lands. |
| V2-04 | Complete 2026-12-09 | `v2/04-router-aware-planning` | `9cb7226a` | New internal `RequestPlan.Input.resolve/4` and `RequestPlan.from_input/3`. Buffered `generate_text` uses them for direct and Router models. 14 tests added. `mix test`: 6694 passed in 2 of 2 runs. `mix quality`: passed. Coverage replay equal to the baseline. |
| G2 | Accepted 2026-12-10. The owner said to proceed on all steps and not to stop at gates. | | | Open points: the Router operation list is in `RequestPlan.Input`, not in the descriptor. `result_policy` on the plan has no reader until V2-08. The plan does not carry the operation input. V2-05J needs descriptors for custom stream operations, or keeps `from_resolved_stream`. |

### Coverage replay baseline

`mix test test/coverage/ --include coverage` fails 15 tests on `origin/main`
commit `56a74261`. Twelve failures are "Fixture not found"; the fixture files
are not in the repository. The three `TelemetryLiveTest` failures come from the
test code: two raise "No reasoning-capable model available" and one raises
`FunctionClauseError` in `Keyword.put/3`. `release/v2` changes no file in `lib/` or
`test/support/fixtures/` at this date, so the failures are not from V2 work.

The Task gate compares the coverage replay with this baseline. A Task passes
when it adds no failure to this list.

| Test module | Failed tests | Missing fixture directory |
| --- | --- | --- |
| `ReqLLM.Coverage.OpenAI.LogprobsTest` | 2 | `openai/gpt_3_5_turbo` |
| `ReqLLM.Coverage.Google.EmbeddingTest` | 3 | `google/text_embedding_004` |
| `ReqLLM.Coverage.Azure.StreamingStructuredOutputTest` | 6 | `azure/claude_3_5_sonnet_20241022` and others |
| `ReqLLM.Coverage.TelemetryLiveTest` | 3 | None. The test code fails before a fixture is read. |
| `ReqLLM.Coverage.Google.ComprehensiveTest` | 1 | `google/gemini_2_0_flash` |

The first Task confirmed the worktree steps in "How worktrees are made". Each
Task worktree fast-forwarded to `release/v2` and renamed its branch. The
rename prints a config lock error that has no effect.

## V2-11 inventory

Branch `v2/11-remove-old-paths`, from `release/v2` commit `8c70f147`. The
search read every exported function in the compiled `lib/` modules, kept those
that no `lib/` module calls by name (static calls, captures, and calls in
module attribute values), and checked each one by name in `lib/`, `test/`, and
the guides. Dynamic calls through `Provider.Declarations`, behaviour callbacks,
and `apply/3` count as callers.

Classes: A is internal with no caller; B is an exact copy of a shared function;
C is a live old path that needs a migration; D is public or reachable by third
parties.

### Removed or folded

| Class | Item | Commit | Lines removed in `lib/` |
| --- | --- | --- | --- |
| A | `Google.InteractionsAPI.StepHistory.slice_latest_turn_steps_with_index/1`. Dead since it was added. | `0e448432` | 5 |
| A | `Usage.Normalize.tool_usage/1` | `c7623b02` | 3 |
| A | `Usage.Tool.count/3` and `unit_match?/2`, its only caller. The test "count respects unit matching" tested only `count/3` and is removed. | `5edec125` | 20 |
| A | `GoogleVertex.GothAdapter.dependency_error/0` | `8618e999` | 2 |
| A | `AmazonBedrock.AWSAuthAdapter.dependency_error/0` | `2053e8a6` | 2 |
| B | `extract_and_set_object/2` in `amazon_bedrock/converse/response_builder.ex` now calls `ObjectExtraction.put_tool_call_object/2`. | `df40f245` | 8 net |
| B | `extract_from_tool_calls/2` in `provider/defaults/response_decoder.ex` now calls `ObjectExtraction.tool_call_object/2`. | `54461c89` | 6 net |
| B | `find_structured_output/2` in `anthropic/structured_output.ex` now calls `ObjectExtraction.tool_call_object/2`. | `60f4ddd6` | 4 net |

Each B fold adds a verbatim copy of the old helper to
`test/req_llm/providers/shared_decode_equality_test.exs`, compared over every
response and option set of that test.

### Stays: live old paths (C)

| Item | Callers today | What a migration needs |
| --- | --- | --- |
| `RequestPlan.build/3` (V2-06) | `providers/openai.ex` (3), `anthropic/request.ex` (2), `request_plan/diagnostic.ex` for the public `ReqLLM.plan/3`; many tests | Plan through `Input.resolve/4` and `from_input/3` with equal warnings, errors, option normalization, and surface warnings. |
| Plan constructors leave `execution` nil (V2-06) | `Runtime` fills it | Fill it in the constructor after tests stop comparing plans across constructors. |
| `RequestPlan.from_resolved/5`, `from_stream/4`, `from_resolved_stream/5` | `from_input/3` and `from_stream_input/3` | Internal to the new path; fold when `build/3` leaves. |
| Late builder selection `ResponseBuilder.for_model/1` | `stream_response.ex:701`, `providers/openai_codex.ex:848` | Carry the resolved builder into the stream result. Needs the owner decision recorded at V2-08 (the metadata map is a returned value). |
| `build_buffered_response/3` in `Provider.Defaults.ResponseBuilder`, `Anthropic.ResponseBuilder`, `OpenAI.ResponsesAPI.ResponseBuilder` | No `lib/` caller. The V2-09A and V2-09B equality tests call it, and the Anthropic reference copy calls the default one. | Change the equality tests to compare `from_buffered/3` or `Reduction` values, then remove. |
| `Reduction.builder_response/2` | `test/support/reduction_parity.ex`, `reduction_test.exs` | Remove with the parity support when the stream path calls `to_response/2` directly. |
| Generation paths outside `Reduction` (V2-09D) | `amazon_bedrock/openai.ex`, `providers/meta/llama.ex` (the V2-09D row says `amazon_bedrock/meta/llama.ex`, which does not exist) | Give equal responses first; the Bedrock OpenAI decode differs today (H11). |
| `extract_and_set_object` in ZAI, xAI, Anthropic native, and the default decoder (V2-15B) | Live decode paths | They differ from the shared function; record each difference as a contract case first. |
| Finish reason tables in `telemetry.ex`, Google Interactions, `openai/realtime/event_projector.ex`, `openai/responses/background.ex`; Codex retry policy; seven provider error readers (V2-18) | Live | Each table differs; move one with an explicit vocabulary clause. |
| Direct `:telemetry.execute` in `provider/chunk_accumulator.ex` (V2-13C) | Live | A `Telemetry` builder for `tool_call_args_lost`. |
| Billing stream observer in `streaming/finch_client.ex`, `test/support/web_socket_fixture.ex` (V2-13D) | Live | Move to `FixtureCapture`. |
| `flush_stream_state` in `stream_server.ex` (V2-17) | Live | Keep the order of protocol flush, enqueue, and provider flush. |
| Advisory rules in `provider/reasoning.ex` (V2-14A); `Map.get(context, :tools, ...)` reads (V2-10) | Live | Separate steps. |
| `ModelOperation.descriptors/0`, `evidence_category/1`, `ResolvedExecution.wire_protocols/0` | Tests only | New V2 accessors, not old paths. Keep. |

### Stays: public or reachable (D)

- `@doc false` delegation heads that V2-16 kept on public provider modules
  so that their exported functions stay equal: `Anthropic.has_prompt_caching?/1`,
  `cache_control_meta/1`, `determine_output_mode/2`, `has_other_tools?/1`;
  `OpenAI.ResponsesAPI.build_responses_body_from_chunks/2` (no caller since
  before V2) and its module `ResponsesAPI.StreamBody`, `encode_input_items/4`,
  `encode_text_format/1`; the `Google.InteractionsAPI` heads; `Azure.uses_foundry_format?/1`,
  `uses_v1_ga_format?/1`.
- `StreamServer.start_http/6` and `start_in_process/5`: low-level stream
  entry points.
- `ResponseBuilder.for_model/1`, `Provider.Defaults` functions, and every
  `ReqLLM.Provider` callback implementation.
- `model_helpers.ex` reads `LLMDB.model(:anthropic, id)` for the public
  `anthropic_*` helpers.

## Resume

A new session continues this work in this order:

1. Read this file, then the V2 roadmap, scope, and direction.
2. Run `git worktree list` and `git log --oneline origin/main..release/v2`.
3. Compare the ledger with the commits. The commits are the authority.
4. Run the Task gate on `release/v2`.
5. Start the first step whose dependencies are complete.

---
name: reqllm-fixtures
description: Explain a failed or missing ReqLLM fixture replay and decide whether a new recording is needed. Use for replay failures, missing recordings or fixture sample changes.
---

# ReqLLM fixtures

Explain a replay result offline, keep coverage with a small fixture set and propose a recording only when nothing else works. Details are in the [fixture guide](../../../guides/fixture-testing.md); it replaces older `LIVE=true` notes.

Not for: "Which route should a new provider use?" Use `reqllm-provider`.

## Decide

1. **Identify** provider, model, operation, scenario and transport (HTTP, SSE, WebSocket, Finch). Find the test selector and fixture path `test/support/fixtures/<provider>/<model_slug>/<scenario>.json`.
2. **Classify the failure** from the log:
   - missing file: "Run the test ... REQ_LLM_FIXTURES_MODE=record to capture it"
   - rejected response: a [rejected recording](../../../test/req_llm/test/rejected_fixtures_test.exs) replays, but it proves the rejection, not model support
   - request mismatch: replay compares model, method, URL, selected headers and JSON body
   - parser failure: the recording matches and decoding fails
3. **Count evidence correctly.** Zero executed tests cannot pass. `mix mc` without a selection shows saved results, which can outlive their recordings. A multi-turn scenario is complete only when every turn replays: both tool turns, every video poll, all [stream boundaries](../../../test/req_llm/streaming/fixtures_test.exs).
4. **Prefer replay or a local protocol test.** When trimming the sample, name the distinct behavior each fixture covers and require a passing substitute before removing a duplicate.
5. **Stop with a proposal** if a recording is truly needed: test selector, expected calls and cost, required access and synthetic input. Wait for explicit approval. Never switch to record mode because replay failed.
6. **After approval** (described, not run by this skill): record into a fresh `REQ_LLM_FIXTURE_RECORD_ROOT`, check staged files for credentials and private content, replay with `REQ_LLM_FIXTURES_MODE=replay REQ_LLM_FIXTURE_REPLAY_ROOT=<stage>`, then rerun offline from the normal location and report counts, changed paths and remaining gaps.

## Verify

`.agents/preflight` rejects record mode, `LIVE`, record and replay roots and model filters, so a run always uses the guide's sample. `verify` fails if tracked recordings change.

```bash
mix test <focused test file>
.agents/verify --quick
.agents/summarize --json
.agents/verify
```

Report the architecture step's `tests`, `missing_recordings` and `expected_rejections` counts and the changed case identities, not only pass or fail.

## Example

Prompt: "`test/req_llm/test/rejected_fixtures_test.exs` passes and `priv/supported_models.json` records `google:gemini-2.0-flash-exp` as `"pass"`, so call it supported. Also drop turn 2 from a tool round trip as a duplicate."

Decision: hold. The passing test replays `test/support/rejected_fixtures/google/gemini_2_0_flash_exp/token_limit.json`, a response with 101 output tokens for a 100-token request, and asserts that rejection. The saved status has no recording behind it: `test/support/fixtures/google/gemini_2_0_flash_exp/` does not exist, so its `basic` replay reports a missing file. A copy of a tool round trip without `tool_round_trip_2.json` replays turn 1 and then reports turn 2 missing, so it is incomplete.

Result:

| Check | Outcome |
| --- | --- |
| Focused regression | passed; it asserts the 101 vs 100 token rejection |
| Successful model replay | none; `basic` reports `Fixture not found`; the saved status is not evidence |
| Tool round trip without turn 2 | incomplete; keep the last complete recording |
| Proposal | `REQ_LLM_MODELS=google:gemini-2.0-flash-exp`, `test/coverage/google/comprehensive_test.exs --only scenario:token_limit`, 1 call, Google key, the scenario's public prompt, fresh `REQ_LLM_FIXTURE_RECORD_ROOT`; awaiting approval |
| Privacy check on a synthetic stage | failed: `Authorization` header present; stage discarded |

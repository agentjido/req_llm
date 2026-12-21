---
name: reqllm-compatibility
description: Review whether a ReqLLM change preserves observable 1.x behavior by comparing base and candidate revisions. Use for compatibility reviews, refactors of public paths and provider hook changes.
---

# ReqLLM 1.x compatibility review

Decide whether a change keeps the 1.x contract. Compare one caller-visible behavior on the base and candidate revisions. Policy is in [COMPATIBILITY.md](../../../COMPATIBILITY.md); the tagged tests are listed in the [contract inventory](../../../test/contracts/README.md).

Not for: "Record a new fixture for this model." Use `reqllm-fixtures`. Missing replay coverage goes there too.

## Decide

1. **Scope.** Release line, base and candidate SHAs, affected caller and the documented contract. Classify the surface as stable, experimental, deprecated or internal. Include third-party `ReqLLM.Provider` hooks and host expectations when they apply.
2. **Write the expected observation first**: values, errors, warnings, usage, deadlines, streaming or cancellation. Trace the real request path. A test double must exercise the transport or callback it claims to check.
3. **Watch for misleading greens.**
   - Streaming runs through Finch, so a `Req.Test` stub never sees it. Prove the transport from the built Finch request, the experimental `ReqLLM.plan/3` transport and `[:req_llm, :request, :start]` telemetry together.
   - For a fallback, compare the planned transport with telemetry and the actual request. Hold when they disagree or evidence is missing.
   - Caller-edited messages must reach the encoder as edited ([edited assistant turn](../../../test/req_llm/providers/anthropic/content_block_order_test.exs)).
4. **Compare like with like.** Same toolchain, `mix.lock` digest, fixture state, seed and selectors on both revisions. Record differences in inputs, executed counts and skipped cases. Separate a pre-existing failure from a regression. Mark an untested claim unknown.
5. **Return** a table: contract, evidence on each revision, difference and recommendation. Call out documented bug fixes separately from refactors. Escalate incompatible stable changes and unclear contracts to a maintainer. New baselines, lock updates and release decisions stay out of the review.

## Verify

Run on each revision and compare the saved summaries:

```bash
git switch --detach <candidate> && .agents/verify --seed 0; .agents/summarize --json > /tmp/candidate.json
git switch --detach <base> && .agents/verify --seed 0; .agents/summarize --json > /tmp/base.json
```

If the base predates `.agents/verify`, run the same `mix test` selectors with `--seed 0` there and compare the `Result:` counts.

Full `verify` covers the architecture sample, `contract:public_api`, `contract:provider_extension`, `host_contract:true`, `mix test`, `mix quality` and `mix plumbline.ci`. For a narrow review, `.agents/verify --quick` plus the relevant `mix test --only "contract:..."` selector is enough; state what you omitted. Check that `sha`, `lock_digest` and `tools` match your intent and that `dirty` is false. [Planning compatibility tests](../../../test/req_llm/request_plan/compatibility_test.exs) and the [provider replay check](../../../checks/provider_replay.exs) pin plans and recordings.

## Example

Prompt: "Review the #1366 baseline before the #1365 runtime refactor. Is anything caller-visible changing?"

Decision: record the unchanged base first. The candidate column below is simulated to show the format.

| Contract | Base (7819e79) | Candidate (simulated) | Difference | Recommendation |
| --- | --- | --- | --- | --- |
| Stable: OpenAI `stream_text/3` posts to `/responses` | plan says `:finch`; built Finch request and telemetry agree | same | none | keep; the planning compatibility test fails if the route or transport changes |
| Internal: request-plan module layout | n/a | modules split | internal only | accept |
| Stable: edited assistant turn encodes current fields | content block order test passes | test passes on a `Req.Test` stub only, stream unchecked | evidence gap | hold until the Finch request is asserted |
| Provider extension: third-party `encode_body/1` override | contract suite passes | unknown | not run | unknown; maintainer review before merge |

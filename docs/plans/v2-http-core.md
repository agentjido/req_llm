---
title: V2 HTTP core review
status: verified locally
last-reviewed: 2026-12-13
---

# V2 HTTP core review

This review compares the local changes on `release/v2` with checkpoint
`b9a41974`. It covers 100 rounds. Each round is one change or check.
Each group of 20 ends with a review. The upper limit is 120.

## What changed for each call

The [request plan](../../lib/req_llm/request_plan.ex) records the value that
passed [HTTP validation](../../lib/req_llm/provider/options.ex). A changed
value must pass validation again. The old `req_http_options` name warns
once. The application can use `http_options` with a map or a keyword list.
The stream callback still receives a keyword list.

The [provider builder](../../lib/req_llm/provider/http_request.ex) sets
common headers, options, hooks and private data. Providers still control
authentication, paths, protocol headers and payloads. The
[HTTP client](../../lib/req_llm/http/client.ex) reuses the prepared Finch
request and settings for the first stream attempt. Each retry runs its
own hooks and uses the remaining time.

[HTTP operation](../../lib/req_llm/http/operation.ex) starts telemetry and
handles dispatch, fixture selection and errors. [Runtime](../../lib/req_llm/runtime.ex)
keeps provider decoding, usage, pricing and result policy. A raw HTTP call
can return a non-success response for the caller to inspect. A generation
hook runs after provider decoding.

## Measurements

The [loopback check](../../scripts/compat/README.md#count-work-on-each-http-attempt)
counts calls to individual functions in an isolated VM. The first 96 cases
used default, V1 and V2 keyword options. The final run adds 32 map cases.
These are single-attempt calls on OpenAI Chat, OpenAI Responses, Anthropic
and Google. The counts give the range per call. They do not measure latency.

| Operation | Buffered before | Buffered after | Stream before | Stream after |
| --- | ---: | ---: | ---: | ---: |
| Validate supplied HTTP entries | 2–3 | 1 | 4–5 | 1 |
| Extract HTTP options | 1 | 1 | 2 | 1 |
| Merge transport options | 1 | 1 | 2 | 1 |
| Resolve Finch settings | 1 | 1 | 3 | 1 |
| Build the full URI | 2–3 | 1–2 | 1 | 1 |

No entry validation runs when the call has no HTTP options. Each final
case built one Finch request and ran each hook stage once. Telemetry
still resolves the endpoint. It no longer encodes query parameters.
A provider that calculates prices from the URL can still need a second
full URI. A hook can change the destination before the attempt.

A separate offline custom provider that calls `super/4` still validates
twice. Its stream still prepares two representations and extracts options
three times. Its Finch builds fell from two to one and its Finch settings
lookups fell from three to one. Keep validation at the provider boundary.
The callback can change the options, headers, query and body.

| Source measure | Checkpoint | Local result |
| --- | ---: | ---: |
| Elixir files in `lib/` | 344 | 344 |
| Library lines | 98,158 | 97,770 |
| Library bytes | 3,211,899 | 3,198,398 |
| Implementation lines | 65,712 | 65,388 |
| Core implementation lines | 32,866 | 32,706 |
| HTTP implementation lines | 3,425 | 3,350 |
| Function and macro clauses | 10,147 | 10,133 |
| Sum of clause complexity above one | 8,636 | 8,573 |
| Clauses above 10 | 0 | 0 |
| Maximum clause complexity | 10 | 10 |
| Unit coverage of `lib/` | 90.17% | 90.21% |

Implementation counts exclude comments, blank lines, documentation, types
and specifications. Core excludes `providers/` and `lib/mix/`. HTTP includes
`http/`, HTTP error mapping, Finch request adapter, provider HTTP request,
retry policy, timeout budget, streaming Finch client and streaming retry.
The complexity measure uses Credo for each clause and subtracts one from
each score. The HTTP maximum fell from 10 to 9.

The earlier size estimates of 31,500–32,000 core lines and 2,700–3,000
HTTP lines were too low. The largest reductions came from removing
duplicate code in Runtime and the providers. Both are outside the HTTP
file set. Moving code between directories would change the counts without
reducing the work.

## Work record

| Rounds | Changes and checks in order |
| --- | --- |
| 1–5 | Pin the checkpoint. Count source lines. Check the V1 contracts. Trace local requests. Save per-call counts. |
| 6–10 | Identify option owners. Share alias handling. Retain the checked input. Compare later values. Test invalid changes. |
| 11–15 | Trace OpenAI calls. Check Anthropic input. Reuse the Google plan. Remove duplicate stream normalization. Check fixture selection. |
| 16–20 | Exercise both option names. Check maps. Reject conflicting names. Check direct providers. Run the first comparison. |
| 21–25 | Retain the Finch name. Keep request options. Preserve pool defaults. Separate template options. Check deadline limits before dispatch. |
| 26–30 | Trace stream overrides. Compare top-level settings. Compare nested settings. Skip unchanged merges. Test transport precedence. |
| 31–35 | Trace custom delegation. Keep a Finch template. Compare hook output. Rebuild changed requests. Check private metadata and duplicate query keys. |
| 36–40 | Count custom builds. Check hook order. Check timeout overrides. Enforce per-attempt counts. Run stream and provider tests. |
| 41–45 | Compare raw and decoded results. Share telemetry start. Resolve one deadline. Share fixture selection. Share dispatch. |
| 46–50 | Keep generation hooks after decoding. Record once. Limit credential fallback. Share error handling. Investigate the short deadline test. |
| 51–55 | Share hook iteration. Preserve return rules. Simplify telemetry recovery. Resolve the endpoint separately. Check query handling. |
| 56–60 | Test raw HTTP failures. Check exception handling. Test decoder arities. Check expired requests. Measure unit coverage. |
| 61–65 | Find model lookups. Check key priority. Share 15 lookups. Check internal callers. Remove unused internal builder functions. |
| 66–70 | Share xAI construction. Check Vertex authentication order. Keep Google query parameters. Share OpenAI headers. Preserve evaluation metadata. |
| 71–75 | Check Anthropic header order. Preserve Codex retry defaults. Test the providers. Share Bedrock embedding construction. Keep signed generation bytes. |
| 76–80 | Check Interactions resume requests. Share stream filtering. Remove an extra defaults merge. Test signing and option priority. Run the provider suite. |
| 81–85 | Compare retry limits. Apply the lower explicit limit. Guard custom callbacks. Share delay and notification. Test failures after partial output. |
| 86–90 | Resolve the stream budget once. Share deadline handling. Keep dispatch checks. Simplify buffered results. Test deadlines and retries. |
| 91–95 | Inspect clause complexity. Restore callback and duplicate-key behavior. Expand the probe to maps. Compare the package and recordings. Inspect missed lines. |
| 96–100 | Test fixture recovery, timeout telemetry and model fallback. Rerun unit coverage. Run both offline suites. Check quality and documentation. Review the diff and stop decision. |

## Reassessments

| Round | Evidence and decision |
| --- | --- |
| 20 | 925 passed, 2 excluded. Supplied entries were checked once. Stream settings still resolved three times. Continue with stream preparation. |
| 40 | 1,049 passed, 2 excluded. Each measured stream resolved settings once. Share buffered dispatch next. |
| 60 | 6,338 unit tests passed, 10 excluded. Coverage was 90.18%. One short deadline test failed under high load. All 13 deadline tests and the combined run passed on repeat. Keep the deadline assertion. |
| 80 | 3,455 passed, 10 excluded. The 96 calls passed. Review retries and deadlines before the full comparison. |
| 100 | All 128 local calls passed. The compatibility and coverage checks passed. Stop at 100. The remaining duplicate work depends on callback behavior or provider pricing. No reserve rounds were necessary. |

## Final offline checks

Use the [compatibility commands](../../scripts/compat/README.md) and the
[unit coverage procedure](v2-unit-coverage.md). Keep live calls disabled.
Use replay mode for fixtures and billing.

| Check | Local result |
| --- | --- |
| Unit tests, seed 173 | 6,344 passed and 10 excluded. All 344 library files were present. Tests hit 23,132 of 25,642 executable lines. |
| Changed library lines | Tests hit all 257 added or modified lines with numeric coverage entries in the diff against the checkpoint. |
| Default tests, seed 0 | 7,090 passed and 68 excluded. |
| Provider replay, seed 0 | 206 passed and 19 skipped. |
| Local package | Both checkout runs passed 31 checks each. The production consumer passed 46 tests. Three API checks passed. |
| [V1 application contract](../../test/contracts/v1_application_api_test.exs) | 399 protected signatures and 25 deprecated exceptions. All 83 top-level exports match. |
| [Transport contract](../../test/contracts/v1_transport_test.exs) | 1,975 V1 declarations compared. The 194 missing declarations and 3 new required callbacks matched the existing list. No new or stale entries. |
| [Dependency contract](../../test/contracts/no_req_dependency_contract_test.exs) | No direct Req dependency or forbidden compiled references. The locked `llm_db` dependency still uses Req. |
| Recorded responses | 2,656 decoder responses and 455 public stream responses. No unexplained changes against V1 main. The existing six Google corrections still apply. |
| HTTP comparison | 64 requests per build for V1.32.0, V1 main and V2. No unexplained changes. |
| Static checks | `mix quality`, `mix docs --warnings-as-errors` and `git diff --check` passed. |

The aggregate coverage report includes support and maintenance code. Its
84.2% total uses a different denominator. The unit percentage above uses
only `lib/`. The package check emitted warnings from the locked TOML
dependency and unreachable branches in the consumer build. The default
tests include an intentional call with invalid stream options. These
checks cover local behavior. They do not establish live provider behavior
or the result of remote CI.

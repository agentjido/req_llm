---
title: Resolve provider options once in V2
status: verified locally
last-reviewed: 2026-12-13
---

# Resolve provider options once in V2

On `release/v2`, each of 75 offline request samples now resolves its provider
options once. The starting commit was `838d0693`. The plan called for 60 rounds,
a review every 20 rounds and a maximum of 100. A round is one change or check.
The review at 60 identified three more providers with repeated work.

## What the request keeps

[Operation](../../lib/req_llm/operation.ex) resolves the model and provider.
[Namespace](../../lib/req_llm/provider/options/namespace.ex) checks the caller's
options first. It shares the schema keys and provider names with both
[default layers](../../lib/req_llm/provider/options/defaults.ex).

- Model settings override application settings. Caller settings override both.
- When the caller supplies both a flat and a provider-specific value, the
  provider-specific value wins. Explicit top-level canonical options still win.
- A schema key that is also a provider name stays an option. Unknown string
  keys do not create atoms. Duplicate keys and foreign namespaces still fail.
- The warning policy applies before reuse. An unchanged request reports a
  namespace conflict once. Provider translation and validation still run.

For chat and object requests, 19 built-in providers have a planned request
callback. [Options](../../lib/req_llm/provider/options.ex) records the provider
module, operation, model provider, model ID, model extras and all occurrences of
`provider_options`. The [plan](../../lib/req_llm/request_plan.ex) carries this
record separately from the public options. Reuse requires an exact match.
A new request reads application defaults again.

Providers can add a response format or a tool after the original options
pass validation. The object preparation code checks the original record before
it records the generated options. A changed caller value has to pass the normal
checks. The record stays out of request metadata and callback keywords.

## Counts per request

| OpenAI chat with application, model and caller options | Buffered before | Buffered after | Stream before | Stream after |
| --- | ---: | ---: | ---: | ---: |
| Namespace passes | 2 | 1 | 3 | 1 |
| Defaults merges | 2 | 1 | 3 | 1 |
| Layers classified | 6 | 3 | 9 | 3 |
| Provider schema key lookups | 7 | 1 | 10 | 1 |
| Provider registry lookups | 6 | 1 | 9 | 1 |

The three classifications are for three distinct inputs. With no provider
options or defaults, the schema and registry counts are zero. These counts
measure the functions in the [request check](../../maintainer/request_work.exs).
They do not measure total latency or all provider callbacks.

The check compares 16 direct model requests with 16 router requests. All
32 encoded bodies kept their original SHA-256 hashes. It also checks 30
buffered and streamed text requests with three option shapes, nine object
requests, two direct provider calls and two requests with three layers.

A separate comparison at round 60 saved the URL, headers, JSON and wire
protocol as a hash for each of 60 requests. It covered chat and object
preparation with buffered and stream plans. All hashes and all 24 warning
messages matched after the changes. The two xAI modes and two OpenRouter
settings each went from two passes to one. GitHub Copilot went from three
to one. These checks used local adapters and dummy credentials.

## Compatibility limits

- Custom providers still receive `prepare_request/4` with the original flat
  map when no defaults require a merge. A custom callback that delegates
  to the standard processor still took two passes in a separate check.
  The callback can change the options. Keep validation at that boundary.
- Direct OpenAI and Anthropic chat preparation used one pass in ten samples.
  All ten JSON hashes matched. A direct object call can still need a second
  pass when applying defaults early would change how the provider selects
  its output mode. The [regression tests](../../test/req_llm/provider/options/namespace_test.exs)
  check that order and compare planned and direct requests.
- This result covers the measured generation paths. Other operations,
  providers without a planned callback and changed inputs may resolve again.
  These checks do not establish live provider behavior.

## Work record

| Rounds | Changes and checks in order |
| --- | --- |
| 1–5 | Pin the branch. Count source lines. Trace planning. Save 32 body hashes. Measure layered calls. |
| 6–10 | Test precedence. Test error order. Collect defaults. Share schema keys. Share registered names. |
| 11–15 | Classify each layer. Share canonical keys. Merge collisions. Normalize flat maps. Check duplicate names. |
| 16–20 | Check direct helpers. Extend the counters. Run provider tests. Compare bodies. Review remaining passes. |
| 21–25 | Identify eligible providers. Bind the input. Carry it into the plan. Check stream routing. Reuse the result in execution. |
| 26–30 | Change model defaults. Reject changed values. Check warnings and metadata. Bind generated object options. Check the default chat path. |
| 31–35 | Add default provider callbacks. Check Groq router inputs. Isolate model fields that affect resolution. Check Azure and Google. Share Bedrock routing and credential inputs. |
| 36–40 | Count keyword lists. Count maps and namespaces. Verify six object paths. Run quality checks. Review the 52 samples. |
| 41–45 | Measure direct calls. Keep object selection order. Share direct chat results. Simplify map conversion. Compare the ten direct payloads. |
| 46–50 | Merge the two fixed default layers. Exercise a registered custom callback. Check unit coverage. Compare eleven default providers. Check direct warnings. |
| 51–55 | Run the V1 API check. Build the consumer. Compare recordings. Check loopback traffic. Check HTTP work per attempt. |
| 56–60 | Review uncovered lines. Exercise changed inputs. Count clauses. Sample additional providers. Select three for more work. |
| 61–65 | Save the 60 comparison cases. Share xAI chat preparation. Build its schema format once. Check strict tools. Share OpenRouter object settings. |
| 66–70 | Keep attribution headers. Reuse Copilot options before authentication. Compare hashes and warnings. Extend direct comparisons. Check all 75 samples. |
| 71–75 | Check changed Copilot inputs. Test unsupported operations. Run the unit suite. Check coverage. Repeat static analysis. |
| 76–80 | Repeat API and recording comparisons. Check the default and replay suites. Recount source. Check documentation and the diff. Review the stopping point. |

| Review | Decision |
| --- | --- |
| 20 | 3,187 tests passed. All 32 hashes matched. Stream schema lookups fell from ten to three. Continue because defaults still merged three times. |
| 40 | The first 52 requests each had one pass. Continue with direct calls and compatibility checks. |
| 60 | Unit coverage was 90.29%. The additional sample found repeated passes in xAI, OpenRouter and GitHub Copilot. Use 20 reserve rounds for these paths. |
| 80 | Stop after the measured paths pass. Keep the custom callback and direct object checks. Do not use the last 20 rounds to bypass those checks. |

## Local verification

| Measure | Starting commit | Final working tree |
| --- | ---: | ---: |
| Implementation lines in the three provider option files | 1,329 | 1,269 |
| Core implementation lines | 32,715 | 32,674 |
| All library implementation lines | 65,393 | 65,380 |
| All library lines | 97,781 | 97,801 |
| Library bytes | 3,198,822 | 3,200,154 |
| Maximum clause complexity | 10 | 10 |
| Clauses above 10 | 0 | 0 |

Implementation counts exclude blank lines, comments, documentation, types
and specifications. Core excludes `providers/` and `lib/mix/`. The provider
declarations and reuse checks account for the small increase in total size.

- Unit and mocked tests passed 6,362 cases with 10 excluded. All 344 files
  under `lib/` were present. Tests covered 23,179 of 25,669 executable lines
  (90.30%) and all 218 changed executable lines. The overall report includes
  test support. Use the [library calculation](v2-unit-coverage.md#repeat-the-coverage-check)
  for the 90% requirement.
- The default suite passed 7,108 cases with 68 excluded. The separate replay
  run passed 206 cases and skipped 19.
- The package checks passed 31 cases on each checkout, 46 in the production
  consumer and three API checks. All 83 top-level exports and 399 protected
  signatures remain intact. The 25 deprecated exceptions and 197 known
  [transport changes](v2-provider-migration.md) are unchanged. The direct
  dependency and source checks still pass.
- The [compatibility checks](../../scripts/compat/README.md) found no
  unexplained differences in 2,656 decoder results, 455 public stream results
  and 64 local HTTP cases per build. All 128 HTTP work checks passed.
- Formatting, compilation, strict Credo, Dialyzer and documentation passed.
  The tests still exercise an invalid stream input that produces a compiler
  warning. The isolated consumer build reports warnings in dependencies.

Run these commands from the checkout with dependencies and reference
commits available locally. The request counter needs its own VM.

```sh
export LIVE=false HEX_OFFLINE=1 REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay
MIX_ENV=test mix compile
MIX_ENV=test elixir -pa '_build/test/lib/*/ebin' maintainer/request_work.exs --options
mkdir -p tmp/unit-check
MIX_ENV=test mix coveralls.json --output-dir tmp/unit-check test/req_llm/ --seed 173
mix test --seed 0
mix test test/coverage --include coverage --seed 0
bash scripts/compat/run.sh api
bash scripts/compat/run.sh recordings
bash scripts/compat/run.sh loopback
MIX_ENV=test elixir -pa '_build/test/lib/*/ebin' scripts/compat/loopback.exs --work
mix quality
mix docs --warnings-as-errors
```

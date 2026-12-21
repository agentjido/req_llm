# Planning baseline

Offline measurement of what ReqLLM does to plan a request before any bytes are sent. It supports the M1 request planning refactor (#1365): #1366 established the baseline and #1379 compares the final result against it. This directory keeps the harness, the metric definitions and the recorded numbers together so both comparisons use the same inputs.

The harness never leaves the process. It runs in replay mode with no provider keys, replays recorded fixtures through the public API, and runs inside a network namespace whose DNS sink fails the run on any lookup. It is not part of `mix test`: nothing here matches the `*_test.exs` pattern or lives under `test/`.

## Run it

```bash
bench/planning/run.sh [runs]        # counters and timing, default 20 runs, about 3 minutes
bench/planning/reference_metrics.sh # production size and compile graph, about 1 minute
bench/planning/arch_fixture_reads.sh [seed]  # architecture sample fixture reads (inotifywait)
MIX_ENV=dev mix run --no-start bench/planning/compare.exs before.json after.json
```

`run.sh` needs `unshare`, `python3` and `bc`, and refuses to run when it cannot create the network namespace. It runs in `MIX_ENV=test` because the scenarios live in `test/support`. Outputs go to `tmp/bench/planning/` (git-ignored): `planning_baseline.log`, `planning_baseline.json`, `planning_baseline.dns.log`. Use `PLAN_CASES=embed,openai_chat` to measure only cases whose label contains one of the fragments, and `PLAN_JSON=path` to choose the JSON path.

| File | Role |
| --- | --- |
| `run.sh` | Entry point: runs the baseline through `netlog.sh` and prints the report |
| `planning_baseline.exs` | The harness |
| `counters.exs` | Counter manifest: which functions count, successors, retired members, timing boundaries |
| `offline.sh` | Replay environment, key removal, loopback-only network namespace |
| `netlog.sh`, `dns_logger.py` | DNS sink that logs each lookup and answers NXDOMAIN; a lookup fails the run (exit 4) |
| `reference_metrics.sh` | Production code size and compile-graph references |
| `arch_fixture_reads.sh` | Which fixture files `mix test --only architecture` opens |
| `compare.exs` | Prints count and timing deltas between two `planning_baseline.json` files |
| `baselines/` | Recorded results with their provenance |

`.formatter.exs` does not list `bench/`, because Plumbline hashes that file into `test/plumbline/standard.lock`. Format changes here with `mix format bench/planning/*.exs`.

## Offline guarantees

- `planning_baseline.exs` stops with exit 2 unless the fixture mode is replay, `LIVE` is unset and no `*_API_KEY`, `AWS_*`, `AZURE_*` or `GOOGLE_*` variable is set. It installs the same fake keys as `test/test_helper.exs`.
- `offline.sh` unsets provider credentials, sets `REQ_LLM_FIXTURES_MODE=replay`, `REQ_LLM_BILLING_MODE=replay` and `REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK=0`, and runs the command in a network namespace with only loopback.
- `netlog.sh` points `/etc/resolv.conf` at a local sink. The run fails with exit 4 if the sink saw any hostname.

## Metric definitions

Compare two revisions only when the frozen inputs, the Elixir and OTP versions and the dependency lock match, and the timing runs came from the same machine.

### Inputs

Each case calls one public `ReqLLM` function with the exact arguments the architecture scenario passes, so the recorded fixture request matches. The harness captures the arguments by tracing the public function while the scenario runs once, then replays the call directly. A streamed case consumes the stream to completion with `ReqLLM.StreamResponse.to_response/1`.

The 31 frozen cases are:

| Family | Cases (label prefix, model) | Public call |
| --- | --- | --- |
| Text, buffered and streamed | `openai_responses` (openai:gpt-6-luna), `anthropic_messages` (anthropic:claude-haiku-4-5-20251001), `google` (google:gemini-3.5-flash-lite): `_basic`, `_streaming`, `_tool_multi`, `_object_basic`, `_object_streaming` | `generate_text/3`, `stream_text/3`, `generate_object/4`, `stream_object/4` |
| Text, sample subset | `openai_chat_basic`, `openai_chat_streaming` (openai:chat-latest), `azure_anthropic_streaming`, `azure_anthropic_object_streaming` (azure:claude-haiku-4-5), `bedrock_cohere_basic`, `bedrock_cohere_streaming` (amazon_bedrock:cohere.command-r-plus-v1:0), `llmapi_basic`, `llmapi_streaming` (llmapi:gpt-4o-mini) | as above |
| Other operations | `embed_single`, `embed_batch` (openai:text-embedding-3-small), `evaluate_openai` (openai:gpt-6-luna), `evaluate_google` (google:gemini-decision-1), `transcribe_openrouter` (openrouter:elevenlabs/scribe-v2), `speak_elevenlabs` (elevenlabs:eleven_flash_v2_5), `image_xai` (xai:grok-imagine-image), `rerank_cohere` (cohere:rerank-v3.5) | `embed/3`, `evaluate/4`, `transcribe/3`, `speak/3`, `generate_image/3`, `rerank/2` |

The scenarios and fixtures are those in `test/support/provider_test/` and `config/test.exs` (`sample_*_models`, `sample_text_scenarios`).

Not covered, and listed here so #1379 does not read them as compared: video (a submit-and-poll scenario with no single public call to capture), OCR, batch, image streaming, tool round trips, reasoning, token limits, WebSocket and in-process transports, third-party providers, `req_http_options`, deadlines and early stream cancellation. Provider coverage is limited to the models above. Add a case for any of these before it becomes a comparison claim.

A case may be added in later revisions. Do not remove or change an existing case, its scenario or its fixture.

### Counters

A counter group is a named set of functions that carry out one decision: `model_resolution`, `provider_selection`, `option_translation`, `route_selection`, `deadline` and `preparation`. `counters.exs` lists the members, which keep the #1366 definitions.

- **Call count.** The number of calls to a member, whatever its arity when the manifest says `:_`. It counts local and external calls from all processes, using `:erlang.trace_pattern/3` with `call_count`.
- **Whole request.** Calls from the public call through the end of the replayed response, including decode and stream consumption.
- **Pre-transport.** Calls from entry of the public function until the request is prepared (see the `prepared` boundary below), taken from a timestamped call trace. This is the figure that planning changes move.
- **Provider callbacks.** `pre_validate_options/3`, `translate_options/3`, `prepare_request/4` and `attach_stream/4` count for every provider module under `lib/`, so a case for a new provider needs no manifest change. #1366 listed only the OpenAI and Anthropic modules; for those providers the numbers are the same.
- **Member kinds.** Each count splits into `frozen` members (the #1366 list plus provider callbacks) and `successors` (added later, see below). Compare `frozen + successors` between revisions for the question "how many times is this decision made", and `frozen` alone for "did the old paths go quiet".
- **Stability.** The harness repeats a pass until two consecutive passes give identical named counts, up to six times, and fails with exit 3 if they never agree. It prints how many passes were needed.
- **Name-agnostic production calls.** The total number of function calls into every module of `:req_llm` and `:llm_db` under `lib/` or `deps/`, with the same pre-transport and whole-request windows. It does not depend on any function name, so renames and removals cannot hide work. It moves with how code is split into helpers, so read it as a coarse cost signal, not a decision count. The pre-transport figure is the minimum over the passes. The whole-request figure differed by a few calls between two invocations for three streamed or multi-event cases (observed, cause not isolated).

### Timing

All timestamps are Erlang monotonic time from `:erlang.trace/3` with `monotonic_timestamp`, reported in microseconds. Only the boundary functions are traced for timing.

| Span | From | To | Includes |
| --- | --- | --- | --- |
| `plan_built` | entry of the public call | first return of `RequestPlan.from_resolved/5` or `from_stream/4` | Model resolution and option normalization before the first plan |
| `pre_provider` | entry of the public call | first call of `Provider.Adapter.prepare_request/5` or `attach_stream/5` | Everything the core does before handing over to the provider |
| `provider` | that call | return of the `prepared` boundary | Provider `prepare_request` or `attach_stream`: re-resolution, a second plan, `Options.process`, `translate_options`, body encoding, request construction |
| `pre_transport` | entry of the public call | return of `Runtime.prepare/2` (buffered) or `Adapter.attach_stream/5` (streamed) | The sum of the two spans above. #1366 reported this span as "planning". |
| `end_to_end` | start of the public call | return after replay and decode, untraced | Planning, fixture replay, response decode and, for streams, consuming every event |
| `diagnostic_plan` | start of `ReqLLM.plan/3` | its return, untraced | Planner only, for OpenAI and Anthropic text and object cases; no provider preparation or stream start |

`pre_transport` includes provider preparation and, for streams, the Finch request build, so it is not planning alone. When a refactor moves work between the core and the provider, `plan_built`, `pre_provider` and `provider` shift while `pre_transport` stays comparable. Report `pre_transport` as the like-for-like figure and the others as diagnostics. `diagnostic_plan` is the only span that measures the planner without the provider; it exists only where `ReqLLM.plan/3` supports the case.

Each span reports median, minimum, 90th percentile and maximum over `runs` runs (default 20) after two warm-up runs. Medians moved by 5 to 20 percent between invocations in #1366, so compare timings only against an invocation on the same machine and read the exact counts as the reliable signal. If the `prepared` boundary or any other boundary event does not occur, the case is marked `boundary_missing` and the run fails with exit 3.

### Production size and compile graph

`reference_metrics.sh` reports, for the git-tracked `lib/**/*.ex` files:

- `total_lines`: every line. `nonblank_lines`: lines with content.
- `code_lines`: non-blank lines that are not `#` comments and not inside `"""` heredocs (docs and moduledocs).
- `defs`: lines starting with `def`, `defp`, `defmacro` or `defmacrop`. `modules`: `defmodule` lines.
- The same figures for the planning surface: `model_input`, `model_operation`, `provider/adapter`, `provider/options*`, `provider_dispatch`, `request_plan*`, `router*`, `runtime` and `timeout_budget`.
- `mix xref graph` in `MIX_ENV=dev`: tracked files, compile, export and runtime edges, the cycles over all edges, the cycles over `--label compile-connected`, and the edge count per label from the dot output. `mix plumbline.ci` enforces the compile-connected cycle check.

## Keep counters honest when functions move

The counters trace today's function names. A function that is removed or renamed no longer runs, so a naive count falls to zero and looks like a saving. The harness prevents this.

1. At start it checks that every `groups` member in `counters.exs` is defined. A member that is missing and not listed under `retired` stops the run with exit 2.
2. A group with no live member left also stops the run.
3. A `retired` entry must name successors, and each successor must exist and be listed under `successors`.

To consolidate a function:

1. In the pull request that introduces the new function, add it to `successors` in `counters.exs`, before any old path is removed:

   ```elixir
   successors: [
     %{
       group: :model_resolution,
       mfa: {ReqLLM.Resolver, :resolve, 3},
       replaces: [{ReqLLM, :model, 1}, {LLMDB, :model, :_}],
       pr: "#1368"
     }
   ]
   ```

2. Run `run.sh` and record `frozen` and `successors` counts. Both old and new members now report, so the effect of the change is visible before anything is deleted.
3. In the pull request that deletes the old function, move its entry from `groups` to `retired`, and keep the successor listed:

   ```elixir
   retired: [
     %{group: :model_resolution, mfa: {ReqLLM, :model, 1}, pr: "#1370", successors: [{ReqLLM.Resolver, :resolve, 3}]}
   ]
   ```

4. Do not edit the `groups` lists, `provider_callbacks` or `boundaries` for any other reason. They are the frozen part of the contract, and `frozen_sha256` in the JSON changes if they do. If a boundary function itself moves, add the new function to the candidate list in `boundaries` (the harness uses the first event among the candidates) and keep the old one until it is removed.

Counters never replace a behavior check. A function that is consolidated into several helpers still shows up in the name-agnostic totals.

## Comparing two revisions for #1379

1. Run `run.sh 20` and `reference_metrics.sh` on the baseline revision and on the revision under test, on the same machine and with the same Elixir and OTP versions. Check that `mix.lock` and `frozen_sha256` match.
2. Run `compare.exs` on the two JSON files. Explain every count difference, and keep unrelated changes on `main` out by rebasing or by comparing against the merge base.
3. Report each number with its source revision and say whether it was measured or taken from an earlier report.
4. Pair this with the checks #1379 lists: architecture cases and fixture reads (`arch_fixture_reads.sh`), full offline suite, contract tests, `mix quality` and `mix plumbline.ci`.

## Recorded results

See `baselines/`. Each file states the revision, the toolchain and which figures were measured and which were taken from the #1366 report.

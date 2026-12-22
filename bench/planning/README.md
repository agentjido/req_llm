# Planning baseline

Offline measurement of what ReqLLM does to plan a request before any bytes are sent. It supports the M1 request planning refactor (#1365): #1366 established the baseline and #1379 compares the final result against it. This directory keeps the harness, the metric definitions and the recorded numbers together so both comparisons use the same inputs.

The harness never leaves the process. It runs in replay mode with no provider keys, replays recorded fixtures through the public API, and runs inside a network namespace whose DNS sink fails the run on any lookup. It is not part of `mix test`: nothing here matches the `*_test.exs` pattern or lives under `test/`.

## Run it

```bash
bench/planning/run.sh [runs]        # counters, timing and stream lifecycle, default 20 runs, about 4 minutes
bench/planning/reference_metrics.sh # production size and compile graph, about 1 minute
bench/planning/arch_fixture_reads.sh [seed]  # architecture sample fixture reads (inotifywait)
MIX_ENV=dev mix run --no-start bench/planning/compare.exs before.json after.json
```

`run.sh` needs a Linux host where an unprivileged user can create user, network and mount namespaces (`unshare -rnm`, no `sudo`), plus `ip`, `mount`, `python3` and `bc`. It refuses to run when it cannot create the namespace. `arch_fixture_reads.sh` also needs `inotifywait` (`inotify-tools`). `run.sh` runs in `MIX_ENV=test` because the scenarios live in `test/support`. Outputs go to `tmp/bench/planning/` (git-ignored): `planning_baseline.log`, `planning_baseline.json`, `planning_baseline.dns.log`. Use `PLAN_CASES=embed,openai_chat` to measure only cases whose label contains one of the fragments, and `PLAN_JSON=path` to choose the JSON path.

Exit codes: `2` when the environment or counter manifest is wrong, `3` when a required timing boundary was not reached, the counts did not stabilize or a stream lifecycle variant did not release, `4` when the run made a DNS lookup, `5` when the DNS sink or the fixture watcher did not start or died, `6` when the fixture watcher saw no opens.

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
- `netlog.sh` points `/etc/resolv.conf` at a local sink. The run fails with exit 4 if the sink saw any hostname. It also fails closed: loopback and mount setup must succeed, the sink must signal that it is listening before the command starts, and the sink must still be alive when the command ends (exit 5 otherwise). The temporary resolver files are removed on exit.
- `reference_metrics.sh` and `arch_fixture_reads.sh` exit non-zero when `mix` or `inotifywait` fail. `reference_metrics.sh` deletes old graph files before it builds new ones.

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

Not covered, and listed here so #1379 does not read them as compared: video (a submit-and-poll scenario with no single public call to capture), OCR, batch, image streaming, tool round trips, reasoning, token limits, WebSocket and in-process transports, third-party providers, `req_http_options` and deadlines. Stream lifecycle (early exit, cancellation and owner exit) is measured only on replayed fixtures, which arrive before the trigger, so it does not cover a stream cancelled while the server is still sending or a dropped connection; #1383's `streaming_http_cleanup_test.exs` checks those against a local HTTP endpoint. Provider coverage is limited to the models above. Add a case for any of these before it becomes a comparison claim.

A case may be added in later revisions. Do not remove or change an existing case, its scenario or its fixture.

### Counters

A counter group is a named set of functions that carry out one decision: `model_resolution`, `provider_selection`, `option_translation`, `route_selection`, `deadline` and `preparation`. `counters.exs` lists the members, which keep the #1366 definitions. Members stay in `groups` for good, even after the function is removed (see below).

- **Call count.** The number of calls to a member, whatever its arity when the manifest says `:_`. It counts local and external calls from all processes, using `:erlang.trace_pattern/3` with `call_count`.
- **Whole request.** Calls from the public call through the end of the replayed response, including decode and stream consumption.
- **Pre-transport.** Calls from entry of the public function until the request is prepared (see the `prepared` boundary below), taken from a timestamped call trace. This is the figure that planning changes move.
- **Provider callbacks.** `pre_validate_options/3`, `translate_options/3`, `prepare_request/4` and `attach_stream/4` count for every provider module under `lib/`, so a case for a new provider needs no manifest change. #1366 listed only the OpenAI and Anthropic modules; for those providers the numbers are the same.
- **Member kinds.** Each count splits into `frozen` members (the #1366 list plus provider callbacks) and `successors` (added later, see below). Compare `frozen + successors` between revisions for the question "how many times is this decision made", and `frozen` alone for "did the old paths go quiet".
- **Stability.** The harness repeats a pass until two consecutive passes give identical named counts, up to six times, and fails with exit 3 if they never agree. It prints how many passes were needed. A pass that disagreed before the last two still counts in the whole-request ranges, so a case can report `deterministic: true` with a wider `whole_request` or `excluding_stream_delivery` range. `deterministic` and `attempts.whole` say only that the last two passes agreed. `whole_request_capture` and `drain` say whether each pass started clean and saw the whole request, and `named_count_agreement` says whether any passes disagreed (see below).
- **Name-agnostic production calls.** The total number of function calls into every module of `:req_llm` and `:llm_db` under `lib/` or `deps/`, with the same pre-transport and whole-request windows. It does not depend on any function name, so renames and removals cannot hide work. It moves with how code is split into helpers, so read it as a coarse cost signal, not a decision count. The pre-transport figure is the minimum over the passes.
- **Whole-request range and stream delivery.** `whole_request` is the raw total from the last call-count pass, kept so older results stay comparable. `whole_request_min`, `whole_request_max` and `whole_request_passes` give the range over every call-count pass in the invocation. Each pass also splits the total into `stream_delivery` (calls into `ReqLLM.StreamServer` and its `Chunks`, `Metadata` and `Timers` modules) and `excluding_stream_delivery` (everything else), each with its own range. A range covers only the passes that ran, usually two, so it is an observation, not a bound; repeat invocations before reading a difference in the raw or delivery totals.

### Why whole-request totals of streamed cases move

Earlier baselines counted the same delivery functions in `ReqLLM.StreamServer` before the split. The whole-request and lifecycle counts use the same module list.

Streamed whole-request totals can differ between passes with identical inputs. In most recorded passes the difference sits entirely in `ReqLLM.StreamServer` (for an exception see "Completeness is not repeatability"), which queues chunks from the HTTP process and answers the consumer's `next` calls. When a call arrives before the next event, the server registers a waiting caller, arms its timer and replies later. When it arrives after, the server dequeues at once. How many events one drain handles depends on the same timing. The scheduler decides the interleaving, so the delivery bookkeeping (`register_waiting_caller/4`, `dequeue_chunk/1`, `drain_pending_http_calls/1`, `reply_to_waiting_callers/1`, the waiting-caller timers and similar) takes one of a few values.

Observed with per-function call counts over eight passes in four invocations of `openai_responses_streaming` and `openai_chat_streaming` (`lib/` identical to 7819e79): the totals took two values each (5,713 or 5,723; 5,558 or 5,561), the `ReqLLM.StreamServer` share took two values with them (613 or 623; 940 or 943), and the rest was exactly 5,100 and 4,618 calls in every pass. One earlier invocation also gave 5,566 for Chat; that run recorded no split. Pre-transport totals and every named count were identical in every pass. `baselines/main-7819e79.md` records the split for all eleven streamed cases over three more invocations (six passes), where the delivery share moved for five cases and the rest did not move. An independent review run of four more passes also saw the delivery share of `anthropic_messages_object_streaming` move (2,426 to 2,445), a case that had not moved in those six passes. These are observations from a limited number of passes, not proof that a count cannot move.

So compare the pre-transport figures as exact counts. Compare `excluding_stream_delivery` as an exact count only between passes that captured the whole request (see "Counted passes must start clean and finish") and whose `other_count_agreement` agreed, and treat any other difference in it as a finding to explain, not as noise. Some streamed cases do not repeat it even then (see "Completeness is not repeatability"). Read `stream_delivery` and the raw whole-request total as ranges for every streamed case, including cases where the observed range is a single value. A change to stream delivery itself must be measured over several invocations, because one pass can land on either side of the interleaving.

### Counted passes must start clean and finish

Work can continue after the public call returns (for a stream, after `ReqLLM.StreamResponse.to_response/1`), in processes the call started. Work left over from warm-up, an earlier run or an earlier case can also land in the next pass after its counters reset. A pass that misses the first kind reports too few calls and a pass that receives the second reports too many, and in both cases two passes can still agree. The controls below show both.

So a counted pass neither opens nor closes on a timer:

- **Drain.** Before it resets its counters, every counted pass (whole-request, pre-transport and lifecycle) waits until every process started since the case began has exited, and then until no process is running, runnable or holding queued messages. The second wait covers processes older than the case, such as work an earlier case left running.
- **Capture.** After the call returns, a whole-request pass waits until every process started since the pass began has exited, and then until no process is running, runnable or holding queued messages.
- A drain or capture that has not finished 5 seconds later fails the run with exit 3.

Each case reports `whole_request_capture` (`complete`, `incomplete_passes`, `wait_us_max`, `processes_awaited_max`, `unfinished`, `reasons`: `processes_running` or `processes_busy`) and `drain` (`complete`, `passes`, `failed_passes`, `wait_us_max`, `processes_awaited_max`, `unfinished`, `reasons`: `earlier_processes_running` or `processes_busy`). The output prints `whole-request capture: complete in 2/2 passes` and `earlier work drained before all N counted passes`, or `INCOMPLETE` and `NOT drained` with what was still running.

These checks look at process states at one moment. They cannot see work that a process older than the pass defers with a timer, or a process that is waiting at the moment of the check and starts working inside the pass, so such work is still counted without a warning. A pass that fails the drain still runs and is reported; the run then exits 3, so its counts are not accepted as a baseline. The earlier settling check, two back-to-back reads of the production total, did not cover that either: one read of every traced function's count took about 1.3 ms on the orb, so the second read only saw calls made during that time. The idle check, which took about 0.7 ms over some 200 processes, replaced it.

The meta field `whole_request_capture: "await_exit"` marks results that record capture completeness, and `drain` in a case marks results that also drained. Results without the field, including the 7819e79 baselines, closed the window 50 ms after the call and cannot show whether a pass was complete or clean. `compare.exs` warns when either side lacks the field, has an incomplete or undrained case, has named counts that disagreed, or is a control run.

**Controls.** The two delay controls resolve the case's model in a new process N ms after a point, then exit. A control run prints `CONTROL RUN`, records its setting in meta and is not a baseline.

- `PLAN_DELAY_COMPLETION_MS=N` starts that process when each whole-request pass begins. With N = 200, the capture waits for it and counts it (3,297 to 3,384 calls for `openai_chat_basic`), while a fixed 50 ms window missed it and still exited 0 with `deterministic: true`. With N = 6000 every pass is incomplete and the run exits 3.
- `PLAN_DELAY_WARMUP_MS=N` starts it after warm-up. Without the drain, N = 250 put the model resolution into one whole-request pass of `openai_chat_basic` (3,309 instead of 3,297 calls); the stability check ran a third pass, capture was complete and the run exited 0. With the drain, N = 1, 200 and 250 wait for it and every pass counts 3,297; N = 6000 fails the drain and the run exits 3.
- `PLAN_PRECEDING_WORK_MS=N` is a third control. It starts, before each case takes its process snapshot, a process that resolves the case's model in a loop for N ms without waiting. It stands in for work an earlier case left running. Before the drain waited for quiet, `openai_chat_basic` counted 3,297..12,901,546 whole-request calls with N = 5000 and 3,297..30,662,689 with N = 8000, every pass reported complete and drained, and the run exited 0. With the quiet wait, N = 5000 made the drain wait 4.8 s and every pass counted 3,297 (exit 0); N = 6000, 8000 and 20000 failed the drain with `processes_busy` and exited 3. Where N switches from a wait to a failure depends on how long warm-up takes.

### Completeness is not repeatability

A complete, drained pass saw all the work its call started, but two such passes can still count different calls, because a streamed call does not always do the same work. Two cases show it in the whole-request "other" count:

| Case | Usual "other" | Short pass | Named counts in the short pass |
| --- | --- | --- | --- |
| `azure_anthropic_streaming` | 9,666 | 9,172 (−494) | `model_resolution` 2 lower |
| `anthropic_messages_object_streaming` | 8,904 | 8,788 (−116) | equal |

Earlier records of the Azure value: the 7819e79 baseline records 9,666, and one unrecorded invocation on that checkout had 9,172. Independent reviews saw 9,172 with every pass complete at e647fdeb, and 8,788 in a complete, drained pass with equal named counts while reviewing #1412. On 31160d66 and on the drained harness, one of eight invocations each gave 9,172..9,666, with exit 0.

**What the per-function counts show.** A scratch probe recorded every traced function's count in each whole-request pass of both cases, 40 passes each over 10 invocations at 4eb05d1a, every pass complete and drained. Each short value appeared once. Compared with a usual pass, the short pass:

- ran `StreamServer.finalize_stream/1` once instead of twice (object streaming) or three times (Azure), and with it `flush_stream_state/1`, `ChunkAccumulator.finalize_message/1` and `Telemetry.stop_request/3`. Each finalization walks the content again, which accounts for most of the difference: `prepend_content_event/3` ran 47 times instead of 94, and 79 times instead of 237;
- for Azure, also skipped two `LLMDB.Model.new/1` calls. That function is a `model_resolution` member, which explains the named difference;
- handled one fewer producer event than the producer sent: `http_event/2` was called 49 times and `process_http_event/2` ran 48 times for object streaming (49 in usual passes); for Azure 84 and 83 (85 and 85 in usual passes).

**What the code shows.** `finalize_stream/1` has no guard for a stream that is already `:done`. It runs on a terminal chunk or termination event and again on the producer's `:done`, and each run repeats the flush, message finalization and the `stop_request` call. Telemetry still emits one stop event, because `Telemetry.stop_request/3` returns early for a stopped context. The server stops itself once it is `:done`, has delivered the terminal and the metadata, and its queue is empty (`ready_to_stop?/1`).

**Hypothesis, not shown.** In the short pass the consumer took the terminal chunk and the metadata after the first finalization, and the server stopped before the producer's last events reached it, so the repeated finalizations never ran. Which side gets there first depends on scheduling; that ordering has not been observed directly. No difference in the returned response was looked for or found. Guarding the repeated finalization would change `StreamServer`, which belongs with the stream planning work in #1373 and #1378, not with this harness.

So completeness does not make the "other" count repeatable for these streams. 9,172, 9,666, 8,788 and 8,904 are observed values, not bounds.

`deterministic` only says that the last two passes agreed. Each case therefore also reports:

- `named_count_agreement` for the whole-request and pre-transport passes: `passes`, `distinct` (how many different named results they gave) and `groups_differing`. The output prints `named counts: ... agreed in 2/2 passes`, or `DISAGREED` with the groups, even when a later pair of passes agreed.
- `other_count_agreement` for the complete, drained whole-request passes: `passes`, `distinct`, `values` and `named_counts_agreed`. The output prints `other (non-delivery) counts: agreed in N complete, drained passes`, or `DISAGREED` with the values and whether the named counts agreed. The stability check compares named counts only, so this line is the one that shows a short pass like the ones above.

Neither fails the run, and no tolerance applies: read a case with disagreement as unrepeatable in that invocation. `compare.exs` warns about both.

`PLAN_EXTRA_OTHER_CALLS=N` is a control for the second report. It adds N calls of `ReqLLM.Debug.enabled?/0`, which no counter group names, to the first whole-request pass of each case. With N = 7, `openai_chat_basic` prints `DISAGREED: 3297, 3304 over 2 complete, drained passes; named counts agreed` and `anthropic_messages_object_streaming` prints 8904 and 8911; the run exits 0 as before and `compare.exs` warns.

### Stream lifecycle

Every streamed case also runs four lifecycle variants with the same captured arguments. Each opens the stream, records the new `ReqLLM.StreamServer`, its HTTP producer and the `MetadataHandle`, monitors them, then triggers:

| Variant | Trigger | Expected release (as `test/req_llm/streaming_http_cleanup_test.exs` checks) |
| --- | --- | --- |
| `early_exit` | `Enum.take(stream, 1)` halts the stream after one chunk | server, producer and handle |
| `cancel` | `StreamResponse.close/1` before any read | server, producer and handle |
| `owner_kill` | the process that opened the stream is killed before reading | server, producer and handle |
| `owner_return` | that process returns normally before reading | server and producer; the handle stays until `close/1`, which the harness then calls |

- **Release time.** Microseconds from the trigger until every monitored process is down, for the transport (server and producer) and the handle, over `runs` untraced runs. For `owner_return` the handle time includes the `close/1` call.
- **Lifecycle calls.** Name-agnostic production calls from opening the stream until every monitored process has exited, over three call-count passes, split into `stream_delivery` and the rest like the whole-request figure. The capture waits for those exits instead of a fixed window, so it cannot miss work done before release. Work in processes the harness does not monitor is counted only until the last monitored process exits. Read both splits as ranges.
- **Failure.** The run fails with exit 3 when a process is still alive 5 seconds after its trigger, or when a run does not find exactly one server, producer and handle. `handle_held_until_close` counts the `owner_return` runs whose handle was still alive at the transport release; it is reported, not enforced.

Replay is local, so the producer can deliver the whole recording before the trigger fires. The variants measure release after the consumer stops or its owner exits, not a stream interrupted mid-transfer. Logging is turned off during the lifecycle runs, because a killed owner makes the linked server log its full state.

### Timing

All timestamps are Erlang monotonic time from `:erlang.trace/3` with `monotonic_timestamp`, reported in microseconds. Only the boundary functions are traced for timing.

| Span | From | To | Includes |
| --- | --- | --- | --- |
| `plan_built` | entry of the public call | first return of `RequestPlan.from_resolved/5` or `from_stream/4` | Model resolution and option normalization before the first plan |
| `provider_prepare` | first call of `Provider.Adapter.prepare_request/5` | its return | The provider's `prepare_request`: re-resolution, a second plan, `Options.process`, `translate_options`, body encoding. Buffered cases, and the preparation step of object streams. Absent for text streams. |
| `stream_start` | call of `Streaming.start_planned_stream/2` | first call of `Provider.Adapter.attach_stream/5` | Streamed cases only: validation, deadline, stream server start and everything else the core does before it asks the provider for the Finch request. |
| `provider_attach` | first call of `Provider.Adapter.attach_stream/5` | its return | Streamed cases only: the provider's `attach_stream` and the Finch request build. |
| `core` | none | none | `pre_transport` minus the three spans above: resolution, normalization, planning and glue that belongs to neither the provider nor stream start. |
| `pre_transport` | entry of the public call | return of `Runtime.prepare/2` (buffered) or `Adapter.attach_stream/5` (streamed) | Everything above. #1366 reported this span as "planning". |
| `end_to_end` | start of the public call | return after replay and decode, untraced | Planning, fixture replay, response decode and, for streams, consuming every event |
| `diagnostic_plan` | start of `ReqLLM.plan/3` | its return, untraced | Planner only, for OpenAI and Anthropic text and object cases; no provider preparation or stream start |

The spans are measured at the boundaries in `counters.exs` and do not overlap, so a delay lands in the span that owns it wherever it occurs: a delay in `start_planned_stream` appears in `stream_start` for text and object streams alike. The `stream_start` span ends at the provider's `attach_stream` call, so it never absorbs provider time. Required spans are `plan_built`, `provider_prepare` and `pre_transport` for buffered cases, and `plan_built`, `stream_start`, `provider_attach` and `pre_transport` for streamed cases. The run fails with exit 3 if a required boundary event is missing.

`pre_transport` includes provider preparation and, for streams, the Finch request build, so it is not planning alone. When a refactor moves work between the core and the provider, `plan_built`, `provider_prepare`, `provider_attach` and `core` shift while `pre_transport` stays comparable. Report `pre_transport` as the like-for-like figure and the others as diagnostics. `diagnostic_plan` is the only span that measures the planner without the provider; it exists only where `ReqLLM.plan/3` supports the case.

Each span reports median, minimum, 90th percentile and maximum over `runs` runs (default 20) after two warm-up runs. Medians moved by 5 to 20 percent between invocations in #1366, so compare timings only against an invocation on the same machine and read the exact counts as the reliable signal.

### Production size and compile graph

`reference_metrics.sh` reports, for the git-tracked `lib/**/*.ex` files:

- `total_lines`: every line. `nonblank_lines`: lines with content.
- `code_lines`: non-blank lines that are not `#` comments and not inside `"""` heredocs (docs and moduledocs).
- `defs`: lines starting with `def`, `defp`, `defmacro` or `defmacrop`. `modules`: `defmodule` lines.
- The same figures for the planning surface: `model_input`, `model_operation`, `provider/adapter`, `provider/options*`, `provider_dispatch`, `request_plan*`, `router*`, `runtime` and `timeout_budget`.
- `mix xref graph` in `MIX_ENV=dev`: tracked files, compile, export and runtime edges, the cycles over all edges, the cycles over `--label compile-connected`, and the edge count per label from the dot output. `mix plumbline.ci` enforces the compile-connected cycle check.

The planning surface list in `reference_metrics.sh` is fixed so that numbers stay comparable. A refactor that moves planning work into a new module, for example a table of operation definitions, must report that module separately, and say whether its dependencies are compile-time reads of a table or runtime decisions. Compare compile and compile-connected edge counts against the baseline rather than assuming they are unchanged.

## Keep counters honest when functions move

The counters trace today's function names. A function that is removed or renamed no longer runs, so a naive count falls to zero and looks like a saving. The harness prevents this. It checks the manifest at start and stops with exit 2 when:

1. a `groups` member is not defined and is not listed under `retired`;
2. a `retired` entry is not a member of `groups` (retired members stay in `groups`), is listed twice, or names no successor;
3. a successor named by a `retired` entry is not listed under `successors` in the same group, or does not list the retired member under `replaces`;
4. a `successors` entry names an unknown group, is not defined, replaces nothing, or replaces something that is not a member of its group;
5. a group has no live member left.

To consolidate a function:

1. In the pull request that introduces the new function, add it to `successors` in `counters.exs`, even while the old function still exists:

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

   For a provider callback, name the concrete provider module in `replaces`. The harness checks the callback against the registered production modules and the frozen `provider_callbacks` for that group. Keep the v1 callback available.

2. Run `run.sh` and record `frozen` and `successors` counts. Both old and new members now report, so the effect of the change is visible before anything is deleted.
3. In the pull request that deletes the old function, leave it in `groups` and add it to `retired`, naming the successors that took over its work:

   ```elixir
   retired: [
     %{group: :model_resolution, mfa: {ReqLLM, :model, 1}, pr: "#1370", successors: [{ReqLLM.Resolver, :resolve, 3}]}
   ]
   ```

4. Do not edit the `groups` lists or `provider_callbacks` for any other reason. They are the frozen counter definitions: `frozen_sha256` in the JSON covers them, and #1379 must see the same value as the baseline. Adding a successor or retiring a member changes only `manifest_sha256`.
5. The timing boundaries have their own `boundaries_sha256`. If a boundary function moves, add the new function to its candidate list in `boundaries` (the harness uses the first event among the candidates) and keep the old one until it is removed. `compare.exs` warns when the boundaries differ; compare `pre_transport` and `end_to_end` only in that case.

Counters never replace a behavior check. A function that is consolidated into several helpers still shows up in the name-agnostic totals.

## Comparing two revisions for #1379

1. Run `run.sh 20` and `reference_metrics.sh` on the baseline revision and on the revision under test, on the same machine and with the same Elixir and OTP versions. Check that `mix.lock` and `frozen_sha256` match, and that `boundaries_sha256` matches or that you restrict the timing comparison as described above.
2. Run `compare.exs` on the two JSON files. Explain every count difference, and keep unrelated changes on `main` out by rebasing or by comparing against the merge base. `main-7819e79.json` predates the whole-request ranges, so `compare.exs` prints `n/a` for them. For ranges, also compare against `baselines/main-7819e79-ranges.json`, read "Later measurements at 7819e79" in `baselines/main-7819e79.md`, and run several invocations on the revision under test. For stream lifecycle, compare against `baselines/main-7819e79-lifecycle.json`; `compare.exs` prints its table only when both files have lifecycle results.
3. Report each number with its source revision and say whether it was measured or taken from an earlier report.
4. Pair this with the checks #1379 lists: architecture cases and fixture reads (`arch_fixture_reads.sh`), full offline suite, contract tests, `mix quality` and `mix plumbline.ci`.

## Recorded results

The [M1 comparison](baselines/m1-comparison.md) covers 1.x compatibility, request cost, stream cleanup and the measured changes from the pre-refactor control. It links to a pair of benchmark results for `compare.exs`.

See `baselines/`. Each file states the revision, the toolchain and which figures were measured and which were taken from the #1366 report.

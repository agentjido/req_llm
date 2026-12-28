# Fixture Testing Guide

## Review an architecture change

Run the same offline sample before and after a change. Leave
`REQ_LLM_MODELS`, `REQ_LLM_SAMPLE`, `REQ_LLM_EXCLUDE` and fixture root
overrides unset.

```bash
mix test --only architecture
mix test
```

The first command selects existing tests by tag. The second runs the full
offline suite, including focused provider tests. Integration tests need an
explicit selection. Neither command needs provider credentials in replay mode.

The architecture sample includes the routes below. Select a
model for each distinct request or response path. Add a second model when it
exercises a different behavior. Keep the same inputs for each comparison.

| Path | Examples in the sample |
| --- | --- |
| Text, tools, objects, usage and reasoning | Anthropic Haiku, Gemini Flash Lite, OpenAI Luna, DeepSeek and Gemini through TrustedRouter |
| Other routes and encoders | OpenAI Chat Completions, Bedrock Converse, Azure Anthropic, LLM API |
| Decisions | Jev through OpenRouter, OpenAI, Google, TrustedRouter Trev |
| Vectors and ranking | OpenAI single and batch embeddings, Cohere reranking |
| Media | ElevenLabs speech, Scribe through OpenRouter, xAI images, MiniMax video polling |
| Transport and failure checks | HTTP, SSE, local WebSocket, unsigned HTTP/2 frames, split audio, stream errors, rejected Gemini responses |

The text selection is in `config/test.exs`. The shared tests in
`test/support/provider_test/` apply the `:architecture` tag. The wire and
rejection tests add local protocol checks. An explicit model selection can
change which tests ExUnit defines. Check the number of tests that ran.

Keep focused regressions outside the sample when the same request path
already has a representative. Examples include Astra steering, web citations,
image edits and billing. Keep both turns of a tool call and all polls for a
video. Remove a duplicate only after its remaining test passes offline.

## Check one model

```bash
mix mc
mix mc "google:gemini-pro-latest" --scenario basic
mix test test/coverage/cross_provider/tool_call_id_compat_integration_test.exs --include integration
```

`mix mc` shows saved results. An exact model and scenario require a matching
recording. The last command replays the OpenAI and Anthropic tool ID checks.
The compatibility task excludes these cross-provider checks from per-model
evidence.

The model catalog describes which models ReqLLM can resolve. A fixture
demonstrates only the behavior under test. A saved result can outlive its
recording. A missing file is a gap in offline coverage. Use a live check
to confirm current access.

### Historical Google fixtures

The Google text suite excludes Gemini 2.0 Flash, Flash Experimental, Flash
Lite, Gemini 2.5 Flash and Gemini 2.5 Pro from default discovery and bulk
recording. Exact model IDs still resolve independently. The rejected Flash
response is a regression case. It does not count as a successful replay.

## Fixture storage

Model recordings live under
`test/support/fixtures/<provider>/<model_slug>/<scenario>.json`. Use
`reqllm-wire-2` for model recordings and rejected examples. The wire tests
check the format, paths, response digests and chunk lengths. Static test
data for STS, Bedrock batch control and OpenAI background polling have
separate contracts.

A new recording saves the response bytes at the client transport boundary.
The request stores the method, URL, selected headers and typed input. A
multipart digest ignores boundary changes. Replay still checks the file
bytes and form fields. Never record credentials or private input.

An imported response has a `source` field. Its request describes the input
checked by the current adapter. Some routes and options have changed since
the original capture. Replay of an import cannot show that the provider
accepts the current request.

| Source | What the recording preserves |
| --- | --- |
| `archived_bytes`, `archived_chunks` | Stored response bytes and available chunk boundaries |
| `reencoded_json` | The saved JSON values. The original wire encoding was unavailable. Some image bodies contain reduced test images. |
| `reencoded_events` | Ordered WebSocket events encoded again as text |
| `test_response` | A constructed response for a focused test |

### Refresh one raw fixture

Use public test inputs. Set a cost limit before you start. The next command
makes a paid request. Use a new directory for each attempt. The recorder
refuses to overwrite a file or write into the checked-in fixture directory.

```bash
stage=$(mktemp -d)
REQ_LLM_MODELS=openai:tts-1 \
REQ_LLM_FIXTURES_MODE=record \
REQ_LLM_FIXTURE_RECORD_ROOT="$stage" \
mix test test/coverage/openai/speech_test.exs --exclude fixture_reuse
```

The `fixture_reuse` tests read the same recording with different return
options. Run them during replay. Check the number of tests that ran.

For Google embeddings, select `--only scenario:embed_basic --only scenario:embed_batch`
when you record. Use `--include integration` during replay to test usage with
the same recording. If you use this flag during recording, ExUnit can run the
usage test and try to write the same file twice.

```bash
REQ_LLM_MODELS=openai:tts-1 REQ_LLM_FIXTURES_MODE=replay \
REQ_LLM_FIXTURE_REPLAY_ROOT="$stage" \
mix test test/coverage/openai/speech_test.exs
```

Review the request, response, and finish reason before you copy the selected
file to the same relative path under `test/support/fixtures/`. Check for
credentials and private content. The recorder keeps only selected headers
and rejects common secret patterns. Run the replay again without the staging
directory. Keep a result for each model, operation, and transport you tested.
A passing chat test gives no evidence for other operations.

| Test path | What the fixture preserves |
| --- | --- |
| `test/coverage/openai/image_generation_test.exs` | JPEG output, partial frames and a multipart PNG edit |
| `test/coverage/openai/image_options_test.exs` | PNG dimensions and alpha channel for a transparent background |
| `test/coverage/openai/speech_test.exs` | Binary audio response, stored once as Base64 |
| `test/coverage/openai/transcription_test.exs` | Multipart request digest and transcription response |
| `test/coverage/openai/embedding_test.exs` | Single and batch responses, including usage when available |
| `test/coverage/google/comprehensive_test.exs` | Gemini JSON responses and SSE chunks. Use `--include integration` for the two conversation turns. |
| `test/coverage/google/embedding_test.exs` | Single and batch vectors with provider usage when available |
| `test/coverage/google/evaluation_test.exs` | Gemini Decisions answers, image input, and token counts |
| `test/coverage/openai/evaluation_test.exs` | OpenAI Decisions answers for text, structured data, and an image |
| `test/coverage/openrouter/evaluation_test.exs` | Jev decision and probability |
| `test/coverage/trustedrouter/` | [TrustedRouter recordings](trustedrouter.md#recorded-coverage) for chat, tools, structured output, confidential routing, embeddings, ranking, speech, transcription, images, video and decisions. |
| `test/coverage/minimax/video_generation_test.exs` | Submission and ordered polls through completion. A placeholder replaces the signed media URL. No media download is required. |
| `test/req_llm/test/wire_test.exs` | Offline HTTP, SSE, WebSocket, unsigned HTTP/2 frames, and in-process stream checks |

HTTP replay checks the model, method, URL, selected headers, and typed JSON
input. The streaming HTTP context omits the query string. A multipart
boundary may change. The file bytes and form fields must still match.
A recording keeps response IDs, timestamps, and hashes as received. Compare
the result of the operation across runs. The SHA-256 digest checks each saved
payload for changes. It can differ between two valid recordings.

Keep responses that fail the scenario checks in `test/support/rejected_fixtures/`
if they show a useful failure. Keep the original bytes and relative path.
The regression tests replay two truncated Gemini Pro responses and a Gemini
Flash response that exceeded its token limit. They check the cause of each
failure. These files do not count as successful model coverage.

By default, `mix mc "google:gemini-pro-latest"` selects scenarios with all
required files in the regular fixture directory. Use `--scenario basic` to
require a specific recording. A missing recording fails that check. To
restore coverage, record and verify a successful response for the same model
and scenario. Keep the rejected example for the regression test.

The offline wire tests parse every fixture file. They check the model path,
payload digest and chunk sizes of raw recordings. Gemini content streams
must include a finish reason. A usage event can follow the final candidate.
The video tests use the same model selection, sampling and exclusions as
the other coverage tests.

Finch replay restores the recorded chunk boundaries. Responses WebSocket
replay compares client JSON and sends the original server text messages
through a local socket. `ReqLLM.Test.WireSession` also accepts unsigned
Bedrock frames and canonical `StreamChunk` values. These last two checks
use local inputs. The Bedrock test sends audio through Nova Sonic and
reassembles a split reply without an AWS connection. The recorder
rejects a chunk if replay would change its fields.

### Catalog community providers

The shared coverage suite can test a provider without a registered provider
module. The model must have an LLMDB execution contract. The provider must have
a base URL and bearer authentication metadata. Registered modules take priority.

LLM API uses this path with `llm_db` 2026.10.2 or later. Set `LLMAPI_API_KEY`
or `LLM_API_KEY` in the local `.env` file. The development catalog filter includes
`llmapi`. Use one exact model to keep a live run small.

```bash
mix mc "llmapi:gpt-4o-mini" --scenario basic --record --max-concurrency 1
mix mc "llmapi:gpt-4o-mini" \
  --scenario basic,streaming,usage,token_limit,context_append,tool_multi,tool_none,tool_round_trip,object_basic \
  --max-concurrency 1
```

The second command replays the committed fixtures. To record those scenarios,
add `--record`. Do not use `llmapi:* --record` for a small validation run.
Catalog entries can describe an API contract before the provider accepts the
model. On 2026-10-09, all nine listed GPT-4o mini scenarios passed live. The
published ID `qwen/qwen3.8-flash` returned `404 model_not_found`. Its unprefixed
ID also failed. The adapter keeps the declared wire ID and reports the error.
It does not infer another model ID from an upstream route.

The tests in `test/req_llm/billing/llmapi_catalog_test.exs` run without API calls.
They compare buffered and streamed usage, provider identity in telemetry,
independent decimal rates, and the provider's cost fields. Text streaming needs
a streaming contract. Object tests need a separate object execution contract.

### GPT-6 Astra Launch Fixtures

Keep the focused cases for async tools, steering and reasoning updates.
Run the request and replay tests without credentials.

```bash
mix test test/req_llm/providers/openai_astra_test.exs test/coverage/openai/astra_test.exs
```

The [OpenAI Astra guide](https://developers.openai.com/api/docs/guides/latest-model?model=gpt-6-astra)
listed the following requirements on 2026-09-03.

- Use Responses for tool calls.
- Use `low`, `medium`, `high`, `xhigh`, or `max` reasoning effort. `none` and
  `minimal` are not supported. The shared coverage tests use `low`.
- Omit `temperature`, `top_p`, `top_logprobs`, and
  `include: ["message.output_text.logprobs"]`.
- Use `prompt_cache_options: %{ttl: "30m"}` instead of `prompt_cache_retention`.

For WebSocket requests, `response.create` carries the request fields at the
top level. It does not wrap them in `response`. Omit `stream` and `background`.
See the [WebSocket event reference](https://developers.openai.com/api/reference/resources/responses/websocket-events).

The focused `astra` capability routes to `test/coverage/openai/astra_test.exs`.
It checks async HTTP and SSE calls, delayed results across an intervening turn,
reasoning updates across three turns, automatic steering continuation, and
steering that requires a tool result on the same connection. See the
[Astra usage guide](openai.md#gpt-6-astra-experimental).

Record and replay these scenarios with the normal compatibility task. The first command makes paid calls.

```bash
mix mc "openai:gpt-6-astra" --capability astra --record --max-concurrency 1
mix mc "openai:gpt-6-astra" --capability astra --max-concurrency 1
```

HTTP and SSE use the standard fixture recorder. Persistent WebSocket sessions
use `ReqLLM.Test.WebSocketFixture`: a JSON transcript stores client calls and
raw server events in order. Replay uses a local WebSocket server and checks
every client frame against the saved transcript. It exercises the public
Responses session API across response boundaries. No connection headers or
credentials enter these transcripts. Recording uses the compatibility task's
staging directory. Only passing scenarios replace fixtures.

### Live results from 2026-09-04

The initial Astra fixture run recorded and replayed all 14 files for the 11
standard scenarios. HTTP, SSE, two-turn context, function tools, structured
objects, reasoning, usage, and the output limit all passed. The support evidence
classifies `openai:gpt-6-astra` on `openai.responses` as first-class for the
standard text baseline.

Five focused scenarios added nine files. Only the focused files remain in the
archive. They cover the following cases.

- HTTP async calls with text, an intervening turn while the result is pending,
  and a delayed result with the original call ID.
- SSE async calls with text and retained async metadata.
- A reasoning update requesting `high`, with the request effort fixed at `low`
  across three turns. Manual history retains the earlier input prefix. The API
  accepts `prompt_cache_options.ttl` set to `30m`. These checks do not measure
  effective reasoning effort, cache hits, or cache cost savings.
- An accepted WebSocket steer, normal completion of the original response, and
  an automatic successor on the same connection.
- A pending steer that identifies a required tool result, then accepts that
  result with the original call ID on the same connection and completes.

The focused JSON files use the `astra_` prefix. They are part of the scenario
catalog, compatibility evidence, and local replay. Failure events, disconnects,
interrupted responses, and validation of incompatible settings have local mock
tests. Live fixtures do not yet cover multiple simultaneous async jobs, stored
HTTP continuation with `previous_response_id`, async custom tools, or
multi-agent orchestration. The first-class classification applies to the
standard text baseline, not every optional Astra API feature.

One steering edge case was also observed. A steer can be accepted and later
fail with `response_not_active` if the original response reaches
`max_output_tokens` before the update is applied. Consumers must keep the steer
ID and process later failure events instead of treating acceptance as success.

## Support evidence

The versioned `priv/model_compat_scenarios.json` artifact preserves finer-grained
evidence keyed by model, execution surface, and scenario. Each scenario keeps
its proof level and observation history, including timestamps, fixture names,
mode, status, errors, and the classified failure layer. The exact surface comes
from the recorded fixture request URL, so a replay cannot silently move to a
different provider API surface.

Run `mix req_llm.model_support --generate` to regenerate the deterministic
[`model support evidence reference`](model-support.md), and run
`mix req_llm.model_support --check` to verify both generated files. Support tiers
are descriptive compatibility-tool output only. ReqLLM continues to resolve
models independently of this evidence.

### Sparse Live Provider Drift Verification

The offline suite requires no provider credentials. The `Provider Drift` workflow
adds a separate live lane that runs
manually or every Tuesday at 09:17 UTC. Its checked-in matrix lives in
`priv/provider_drift_anchors.json`.

| Provider | Model | Expected surface | Scenario |
| --- | --- | --- | --- |
| Anthropic | `claude-sonnet-4-5-20250929` | `anthropic.messages` | `basic` |
| Google | `gemini-2.0-flash` | `google.generate_content` | `basic` |
| OpenAI | `gpt-4o-mini` | `openai.responses` | `basic` |
| OpenAI | `chat-latest` | `openai.chat_completions` | `basic` |

The lane is bounded to four anchors, one concurrent request, 180 seconds and 64
output tokens per anchor, and an estimated maximum provider cost of $0.03 per
complete run. Missing credentials skip only their anchors. Failures report the
provider, model, expected or observed surface, scenario, classified failure
layer, remediation, and GitHub run correlation. Prompt and response bodies,
credential values, and staged fixtures are never included in its artifacts.

Validate the matrix without making provider requests.

```bash
mix req_llm.provider_drift --dry-run
```

Run the available anchors, or select one provider. These commands make live requests.

```bash
mix req_llm.provider_drift
mix req_llm.provider_drift --provider openai
```

Live probes capture fixtures only in a temporary directory long enough to
derive the actual execution surface, then delete them. They do not update
`priv/model_compat_scenarios.json`, support tiers, or checked-in fixtures. A
maintainer who deliberately wants new fixtures uses the separate existing
recording command.

```bash
mix req_llm.model_compat openai:gpt-4o-mini --scenario basic --record
```

## Billing evidence recording

Approved billing transcripts and their matching evidence files live under
`test/support/billing/baselines/`. Each evidence file identifies its transcript
by digest. Keep these pairs separate from model recordings.

Use `mix req_llm.billing record` for bounded billing-specific live work.
It runs ExUnit cases, writes JSONL evidence to a new run directory, and retains
failures for review. `mix req_llm.billing audit --run ...` checks saved data
offline. `promote` is a separate action after manual review. See the
[Usage and Billing guide](usage-and-billing.md#billing-validation-suite) for
commands, artifact fields, and reference calculations.

`REQ_LLM_FIXTURE_REPLAY_ROOT` is an explicit test-only override for buffered
and streamed fixture lookup. It permits review of a staged run without copying
it into the committed fixture tree. Missing staged files fail. They do not
start a provider request. Existing replay requests still have to match their
recorded method, URL, and canonical JSON.

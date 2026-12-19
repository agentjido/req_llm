# Fixture Testing Guide

ReqLLM uses a comprehensive fixture-based testing system to ensure reliability across all supported models and providers. This guide explains how we validate "Supported Models" and the testing infrastructure.

## Overview

The testing system validates models through the `mix req_llm.model_compat` task, which runs capability-focused tests against models selected from the registry.

## The Model Compatibility Task

### Basic Usage

```bash
# Validate all models with passing fixtures (fastest)
mix req_llm.model_compat

# Alias
mix mc
```

This runs tests using cached fixtures - no API calls are made. It validates models that have previously passing test results stored in `priv/supported_models.json`.

### Validating Specific Models

```bash
# Validate all Anthropic models
mix mc anthropic

# Validate specific model
mix mc "openai:gpt-4o"

# Validate all models for a provider
mix mc "xai:*"

# List all available models from registry
mix mc --available
```

### Historical Google fixtures

The Google text suite keeps five model IDs for regression tests only.

- `gemini-2.0-flash`, `gemini-2.0-flash-exp`, `gemini-2.0-flash-lite`
- `gemini-2.5-flash`, `gemini-2.5-pro`

Defaults, wildcards and bulk recording omit these IDs. The provider report
lists them under `HISTORICAL` and excludes them from active coverage.
`gemini-2.5-flash-lite` remains in the suite. This selection applies only
to the named Google IDs. It does not change model resolution or Vertex AI.

Use an exact ID for an offline regression check.

```bash
mix mc "google:gemini-2.5-pro" --scenario basic
```

An explicit `REQ_LLM_MODELS` list also selects any historical IDs it names.
Missing recordings still fail a requested scenario. Keep these recordings
separate from evidence of current provider access.

### Recording New Fixtures

To test against live APIs and (re)generate fixtures:

```bash
# Re-record fixtures for xAI models
mix mc "xai:*" --record

# Re-record all models (not recommended, expensive)
mix mc "*:*" --record
```

### Refresh one raw fixture

The `reqllm-wire-2` format is optional for recording. Replay detects the
format in each file. You can keep the older recordings alongside new ones.
The default tests use no live provider calls.

Use public test inputs. Set a cost limit before you start. The next command
makes a paid request. Use a new directory for each attempt. The recorder
refuses to overwrite a file or write into the checked-in fixture directory.

```bash
stage=$(mktemp -d)
REQ_LLM_MODELS=openai:tts-1 \
REQ_LLM_FIXTURES_MODE=record REQ_LLM_FIXTURE_FORMAT=wire \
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
| `test/coverage/openai/speech_test.exs` | Binary audio response, stored once as Base64 |
| `test/coverage/openai/transcription_test.exs` | Multipart request digest and transcription response |
| `test/coverage/openai/embedding_test.exs` | Single and batch responses, including usage when available |
| `test/coverage/google/comprehensive_test.exs` | Gemini JSON responses and SSE chunks. Use `--include integration` for the two conversation turns. |
| `test/coverage/google/embedding_test.exs` | Single and batch vectors with provider usage when available |
| `test/coverage/google/evaluation_test.exs` | Gemini Decisions answers, image input, and token counts |
| `test/coverage/openai/evaluation_test.exs` | OpenAI Decisions answers for text, structured data, and an image |
| `test/coverage/openrouter/evaluation_test.exs` | Jev decision and probability |
| `test/coverage/minimax/video_generation_test.exs` | Submission and ordered polls through completion. A placeholder replaces the signed media URL. No media download is required. |
| `test/req_llm/test/wire_test.exs` | Offline HTTP, SSE, WebSocket, unsigned HTTP/2 frames, and in-process stream checks |

HTTP replay checks the model, method, URL, selected headers, and typed JSON
input. The streaming HTTP context omits the query string. A multipart
boundary may change. The file bytes and form fields must still match.
A recording keeps response IDs, timestamps, and hashes as received. Compare
the result of the operation across runs. The SHA-256 digest checks each saved
payload for changes. It can differ between two valid recordings.

Some older fixtures have separate request fields. `body.b64` keeps
the original stored request. `canonical_json` specifies what the current
encoder must send. The legacy tool tests expect the signature from the
first response and the declared parameter order. Gemini 3 grounding tests
omit the obsolete candidate count. Grok 4 and Grok 3 Mini pass the tool
result in `content` and omit the duplicate `metadata.tool_output` field.
These changes preserve the original request bytes and responses. A new
live recording is necessary to confirm that a provider accepts the updated request.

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

### Testing Model Subsets

```bash
# Test sample models per provider (uses config/config.exs sample list)
mix mc --sample

# Test specific provider samples
mix mc --sample anthropic
```

### Catalog community providers

The shared coverage suite can test a provider without a registered provider
module. The model must have an LLMDB execution contract. The provider must have
a base URL and bearer authentication metadata. Registered modules take priority.

LLM API uses this path with `llm_db` 2026.10.2 or later. Set `LLMAPI_API_KEY`
or `LLM_API_KEY` in the local `.env` file. The development catalog filter includes
`llmapi`. Use one exact model to keep a live run small:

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
published ID `qwen/qwen3.8-flash` returned `404 model_not_found`; its unprefixed
ID also failed. The adapter keeps the declared wire ID and reports the error.
It does not infer another model ID from an upstream route.

The tests in `test/req_llm/billing/llmapi_catalog_test.exs` run without API calls.
They compare buffered and streamed usage, provider identity in telemetry,
independent decimal rates, and the provider's cost fields. Text streaming needs
a streaming contract. Object tests need a separate object execution contract.

### GPT-6 Astra Launch Fixtures

Use `llm_db` 2026.9.1 or later to resolve `openai:gpt-6-astra`. Run the standard
Astra fixtures and focused feature fixtures locally. The request tests in
`test/req_llm/providers/openai_astra_test.exs` run without API calls:

```bash
mix test test/req_llm/providers/openai_astra_test.exs
```

The [OpenAI Astra guide](https://developers.openai.com/api/docs/guides/latest-model?model=gpt-6-astra)
lists these requirements as of 2026-09-03:

- Use Responses for tool calls.
- Use `low`, `medium`, `high`, `xhigh`, or `max` reasoning effort. `none` and
  `minimal` are not supported. The shared coverage tests use `low`.
- Omit `temperature`, `top_p`, `top_logprobs`, and
  `include: ["message.output_text.logprobs"]`.
- Use `prompt_cache_options: %{ttl: "30m"}` instead of `prompt_cache_retention`.

For WebSocket requests, `response.create` carries the request fields at the
top level. It does not wrap them in `response`. Omit `stream` and `background`.
See the [WebSocket event reference](https://developers.openai.com/api/reference/resources/responses/websocket-events).

Configure `OPENAI_API_KEY` in the environment or the local `.env` file. Start
with one recorded request:

```bash
mix mc "openai:gpt-6-astra" --scenario basic --record --max-concurrency 1
```

Check the result before recording more scenarios. A model access error does
not prove an API format change. After the basic request passes, record the
remaining standard scenarios:

```bash
mix mc "openai:gpt-6-astra" \
  --scenario streaming,usage,token_limit,context_append,tool_multi,tool_none,tool_round_trip,object_basic,object_streaming,reasoning \
  --record --max-concurrency 1
```

Each scenario uses the existing output limits and test timeouts. The `reasoning`
scenario records both HTTP and SSE responses. Review the captured request URLs,
response items, tool call IDs, reasoning data, and usage fields in
`test/support/fixtures/openai/gpt_6_astra/`. The expected URL ends in
`/v1/responses`. The recorder updates compatibility evidence from the results.

Replay the full set, then update and check the generated support reference:

```bash
mix mc "openai:gpt-6-astra" \
  --scenario basic,streaming,usage,token_limit,context_append,tool_multi,tool_none,tool_round_trip,object_basic,object_streaming,reasoning
mix req_llm.model_support --generate
mix req_llm.model_support --check
```

The focused `astra` capability routes to `test/coverage/openai/astra_test.exs`.
It checks async HTTP and SSE calls, delayed results across an intervening turn,
reasoning updates across three turns, automatic steering continuation, and
steering that requires a tool result on the same connection. See the
[Astra usage guide](openai.md#gpt-6-astra-experimental).

Record and replay these scenarios with the normal compatibility task:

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
staging directory; only passing scenarios replace fixtures.

Replay both suites locally without API credentials:

```bash
REQ_LLM_FIXTURES_MODE=replay REQ_LLM_MODELS=openai:gpt-6-astra REQ_LLM_INCLUDE_RESPONSES=1 \
mix test test/coverage/openai/comprehensive_test.exs test/coverage/openai/astra_test.exs --include coverage
```

### Live results from 2026-09-04

The initial Astra fixture run recorded and replayed all 14 files for the 11
standard scenarios. HTTP, SSE, two-turn context, function tools, structured
objects, reasoning, usage, and the output limit all passed. The support evidence
classifies `openai:gpt-6-astra` on `openai.responses` as first-class for the
standard text baseline.

Five focused scenarios add nine live JSON files, for 23 files and 16 scenarios
in total. The focused checks cover:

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

## Architecture

### Model Registry

Model metadata is provided by the `llm_db` dependency, which sources data from [models.dev](https://models.dev). No manual sync is needed.

Each model entry includes:
- Capabilities (`tool_call`, `reasoning`, `attachment`, `temperature`)
- Modalities (`input: [:text, :image]`, `output: [:text]`)
- Limits (`context`, `output` token limits)
- Costs (`input`, `output` per 1M tokens)
- API-specific metadata

### Fixture State

The `priv/supported_models.json` file tracks which models have passing fixtures. This file is auto-generated and should not be manually edited.

The versioned `priv/model_compat_scenarios.json` artifact preserves finer-grained
evidence keyed by model, execution surface, and scenario. Each scenario keeps
its proof level and observation history, including timestamps, fixture names,
mode, status, errors, and the classified failure layer. The exact surface comes
from the recorded fixture request URL, so a replay cannot silently move to a
different provider API surface.

Run `mix req_llm.model_support --generate` to regenerate the deterministic
[`model support evidence reference`](model-support.md), and run
`mix req_llm.model_support --check` to verify both generated files. Support tiers
are descriptive compatibility-tool output only; ReqLLM continues to resolve
models independently of this evidence.

### Sparse Live Provider Drift Verification

Normal pull-request CI runs `mix test`, which excludes the provider coverage
suites, and requires no provider credentials. The `Provider Drift` workflow
adds a separate live lane that runs
manually or every Tuesday at 09:17 UTC. Its checked-in matrix lives in
`priv/provider_drift_anchors.json`:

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

Validate the matrix without making provider requests:

```bash
mix req_llm.provider_drift --dry-run
```

Run the available anchors, or select one provider:

```bash
mix req_llm.provider_drift
mix req_llm.provider_drift --provider openai
```

Live probes capture fixtures only in a temporary directory long enough to
derive the actual execution surface, then delete them. They do not update
`priv/model_compat_scenarios.json`, support tiers, or checked-in fixtures. A
maintainer who deliberately wants new fixtures uses the separate existing
recording command:

```bash
mix req_llm.model_compat openai:gpt-4o-mini --scenario basic --record
```

### Comprehensive Test Macro

Tests use the `ReqLLM.ProviderTest.Comprehensive` macro (in `test/support/provider_test/comprehensive.ex`), which generates up to 9 focused tests per model based on capabilities:

1. **Basic generate_text** (non-streaming) - All models
2. **Streaming** with system context + creative params - Models with streaming support
3. **Token limit constraints** - All models
4. **Usage metrics and cost calculations** - All models
5. **Tool calling - multi-tool selection** - Models with `:tool_call` capability
6. **Tool calling - no tool when inappropriate** - Models with `:tool_call` capability
7. **Object generation (non-streaming)** - Models with object generation support
8. **Object generation (streaming)** - Models with object generation support
9. **Reasoning/thinking tokens** - Models with `:reasoning` capability

### Test Organization

```
test/coverage/
├── anthropic/
│   └── comprehensive_test.exs
├── openai/
│   └── comprehensive_test.exs
├── google/
│   └── comprehensive_test.exs
└── ...
```

Each provider has a single comprehensive test file:

```elixir
defmodule ReqLLM.Coverage.Anthropic.ComprehensiveTest do
  use ReqLLM.ProviderTest.Comprehensive, provider: :anthropic
end
```

The macro automatically:
- Selects models from `ModelMatrix` based on provider and operation type
- Generates tests for each model based on capabilities
- Handles fixture recording and replay
- Tags tests with provider, model, and scenario

## How "Supported Models" is Defined

A model is considered "supported" when it:

1. **Has metadata** in `priv/models_dev/<provider>.json`
2. **Passes comprehensive tests** for its advertised capabilities
3. **Has fixture** evidence stored for validation

The count you see in documentation ("135+ models currently pass our comprehensive fixture-based test suite") comes from models in `priv/supported_models.json`.

## Semantic Tags

Tests use structured tags for precise filtering:

```elixir
@moduletag :coverage                     # All coverage tests
@moduletag provider: "anthropic"         # Provider filter
@describetag model: "claude-3-5-sonnet"  # Model filter (without provider prefix)
@tag scenario: :basic                    # Scenario filter
```

Run specific subsets:

```bash
# All coverage tests
mix test --only coverage

# Specific provider
mix test --only "provider:anthropic"

# Specific scenario
mix test --only "scenario:basic"
mix test --only "scenario:streaming"
mix test --only "scenario:tool_multi"

# Specific model
mix test --only "model:claude-3-5-haiku-20241022"

# Combine filters
mix test --only "provider:openai" --only "scenario:basic"
```

## Environment Variables

### Fixture Mode Control

```bash
# Use cached fixtures (default, no API calls)
mix mc

# Record new fixtures (makes live API calls)
REQ_LLM_FIXTURES_MODE=record mix mc
# OR
mix mc --record
```

### Model Selection

```bash
# Test all available models
REQ_LLM_MODELS="all" mix mc

# Test all models from a provider
REQ_LLM_MODELS="anthropic:*" mix mc

# Test specific models (comma-separated)
REQ_LLM_MODELS="openai:gpt-4o,anthropic:claude-3-5-sonnet" mix mc

# Sample N models per provider
REQ_LLM_SAMPLE=2 mix mc

# Exclude specific models
REQ_LLM_EXCLUDE="gpt-4o-mini,gpt-3.5-turbo" mix mc
```

### Debug Output

```bash
# Verbose fixture debugging
REQ_LLM_DEBUG=1 mix mc
```

## Fixture System Details

### Fixture Storage

Fixtures are stored next to test files:

```
test/coverage/<provider>/fixtures/
├── basic.json
├── streaming.json
├── token_limit.json
├── usage.json
├── tool_multi.json
├── no_tool.json
├── object_basic.json
├── object_streaming.json
└── reasoning_basic.json
```

### Fixture Format

Fixtures capture the complete API response:

```json
{
  "captured_at": "2025-01-15T10:30:00Z",
  "model_spec": "anthropic:claude-3-5-sonnet-20241022",
  "scenario": "basic",
  "result": {
    "ok": true,
    "response": {
      "id": "msg_123",
      "model": "claude-3-5-sonnet-20241022",
      "message": {...},
      "usage": {...}
    }
  }
}
```

### Parallel Execution

The fixture system supports parallel test execution:

- Tests run concurrently for speed
- State tracking skips models with passing fixtures
- Use `--record` or `--record-all` to regenerate

## Development Workflow

### Adding a New Provider

1. Implement provider module and metadata
2. Create test file using `Comprehensive` macro
3. Record initial fixtures:
   ```bash
   mix mc "<provider>:*" --record
   ```
4. Verify all tests pass:
   ```bash
   mix mc "<provider>"
   ```

### Updating Model Coverage

1. Update your deps to get the latest model metadata from `llm_db`:
   ```bash
   mix deps.update llm_db
   ```
2. Record fixtures for new models:
   ```bash
   mix mc "<provider>:new-model" --record
   ```
3. Validate updated coverage:
   ```bash
   mix mc "<provider>"
   ```

### Refreshing Fixtures

Periodically refresh fixtures to catch API changes:

```bash
# Refresh specific provider
mix mc "anthropic:*" --record

# Refresh specific capability
REQ_LLM_FIXTURES_MODE=record mix test --only "scenario:streaming"

# Refresh all (expensive, requires all API keys)
mix mc "*:*" --record
```

## Quality Commitments

We guarantee that all "supported models" (those counted in our documentation):

1. **Have passing fixtures** for basic functionality
2. **Are tested against live APIs** before fixture capture
3. **Pass capability-focused tests** for advertised features
4. **Are regularly refreshed** to catch provider-side changes

### What's Tested

For each supported model:

- ✅ Text generation (streaming and non-streaming)
- ✅ Token limits and truncation behavior
- ✅ Usage metrics and best-effort cost calculation
- ✅ Tool calling (if advertised)
- ✅ Object generation (if advertised)
- ✅ Reasoning tokens (if advertised)

### What's NOT Guaranteed

- Complex edge cases beyond basic capabilities
- Provider-specific features not in model metadata
- Real-time behavior (fixtures may be cached)
- Exact API response formats (providers may change)
- Exact provider billing or invoice parity

## Troubleshooting

### Fixture Mismatch

If tests fail with fixture mismatches:

```bash
# Re-record the specific scenario
mix mc "provider:model" --record
```

### Missing API Key

Tests skip if API key is unavailable:

```bash
# Set in .env file
ANTHROPIC_API_KEY=sk-ant-...
OPENAI_API_KEY=sk-...
```

### Debugging Fixture Issues

Enable verbose output:

```bash
REQ_LLM_DEBUG=1 mix test --only "provider:anthropic" --only "scenario:basic"
```

## Best Practices

1. **Run locally before CI**: `mix mc` before committing
2. **Record incrementally**: Don't re-record all fixtures at once
3. **Use samples for development**: `mix mc --sample` for quick validation
4. **Keep fixtures fresh**: Refresh fixtures when providers update APIs
5. **Tag tests appropriately**: Use semantic tags for precise test selection

## Commands Reference

```bash
# Validation (using fixtures)
mix mc                          # All models with passing fixtures
mix mc anthropic                # All Anthropic models
mix mc "openai:gpt-4o"          # Specific model
mix mc --sample                 # Sample models per provider
mix mc --available              # List all registry models

# Recording (live API calls)
mix mc --record                 # Re-record passing models
mix mc "xai:*" --record         # Re-record xAI models
mix mc "<provider>:*" --record  # Re-record specific provider

# Environment variables
REQ_LLM_FIXTURES_MODE=record    # Force recording
REQ_LLM_MODELS="pattern"        # Model selection pattern
REQ_LLM_SAMPLE=N                # Sample N per provider
REQ_LLM_EXCLUDE="model1,model2" # Exclude models
REQ_LLM_DEBUG=1                 # Verbose output
```

## Summary

The fixture-based testing system provides:

- **Fast local validation** with cached fixtures
- **Comprehensive coverage** across capabilities
- **Parallel execution** for speed
- **Clear model support guarantees** backed by test evidence
- **Easy provider addition** with minimal boilerplate

This system is how ReqLLM backs up the claim of "135+ supported models" - each one has fixture evidence of passing comprehensive capability tests.

## Billing evidence recording

Use `mix req_llm.billing record` for bounded billing-specific live work.
It runs ExUnit cases, writes JSONL evidence to a new run directory, and retains
failures for review. `mix req_llm.billing audit --run ...` checks saved data
offline. `promote` is a separate action after manual review. See the
[Usage and Billing guide](usage-and-billing.md#billing-validation-suite) for
commands, artifact fields, and reference calculations.

`REQ_LLM_FIXTURE_REPLAY_ROOT` is an explicit test-only override for buffered
and streamed fixture lookup. It permits review of a staged run without copying
it into the committed fixture tree. Missing staged files fail; they do not
start a provider request. Existing replay requests still have to match their
recorded method, URL, and canonical JSON.

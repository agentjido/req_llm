# Testing Guide - ReqLLM

## Canonical Test Layout

- `test/req_llm/`: normal unit and mocked tests, mirroring `lib/req_llm/`; provider tests live in `test/req_llm/providers/`.
- `test/integration/`: opt-in integration tests, excluded by default; run with `mix test test/integration/ --include integration`.
- `test/coverage/`: offline replay and opt-in live cases. Only the `:integration` tag is excluded by default.
- `test/contracts/`: public API, provider extension and compatibility tests.
- `test/mix/`: Mix command tests.
- `test/support/`: shared test code and fixtures.

Run `mix test` to include existing top-level tests and Mix task tests in `test/mix/`.

Normal unit and mocked tests make no live API calls. Provider tests cover
parameter translation, response parsing, and codecs alongside other library tests.
Coverage tests exercise the high-level API with recorded fixtures by default and
live APIs when recording. They use the shared provider test macros.

`mix test` runs the full offline suite, including recorded provider tests.
[The runner](test_helper.exs) excludes only `:integration` by default.
An explicit `--include coverage` also selects cases tagged with both
`:coverage` and `:integration`. Keep replay mode active. Skipped cases and
the live billing placeholder do not verify a provider. ExUnit now reports
the placeholder as skipped during replay.

## Test Commands

### Path-Based Testing (Intentional)
```bash
# Normal unit and mocked tests, including providers
mix test test/req_llm/

# Provider mocked tests only  
mix test test/req_llm/providers/

# Opt-in integration tests
mix test test/integration/ --include integration

# Recorded provider coverage only
LIVE=false REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay mix test test/coverage/ --include coverage

# Library line coverage and offline cases
MIX_ENV=test mix coveralls.json
```

### Tag-Based Testing
```bash
# All coverage tests globally
mix test --only coverage

# By provider
mix test --only "provider:anthropic"
mix test --only "provider:openai"

# By scenario (test type)
mix test --only "scenario:basic"
mix test --only "scenario:streaming"
mix test --only "scenario:usage"
mix test --only "scenario:tool_multi"

# By model (without provider prefix)
mix test --only "model:claude-haiku-4-5"
mix test --only "model:gpt-4o-mini"

# Combine filters for precise targeting
mix test --only "provider:anthropic" --only "scenario:basic"
mix test --only "model:claude-3-5-haiku-20241022" --only "scenario:streaming"
```

### Fixture Recording (Live API Testing)
```bash
# Re-record all fixtures
REQ_LLM_FIXTURES_MODE=record mix test

# Re-record specific provider fixtures
REQ_LLM_FIXTURES_MODE=record mix test --only "provider:anthropic"

# Re-record specific scenario
REQ_LLM_FIXTURES_MODE=record mix test --only "scenario:basic"
REQ_LLM_FIXTURES_MODE=record mix test --only "scenario:streaming"

# Re-record for specific models only
REQ_LLM_FIXTURES_MODE=record REQ_LLM_MODELS="anthropic:claude-3-5-haiku-20241022" mix test --only "provider:anthropic"

# Re-record specific model + scenario combination
REQ_LLM_FIXTURES_MODE=record mix test --only "model:claude-3-5-haiku-20241022" --only "scenario:basic"
```

## Fixture System

Coverage tests use shared provider test macros with automatic fixture handling:

```elixir
defmodule ReqLLM.Coverage.Anthropic.ComprehensiveTest do
  use ReqLLM.ProviderTest.Comprehensive, provider: :anthropic
end
```

The [matrix](support/model_matrix.ex) uses the configured samples for
each operation. It checks catalog support and provider availability before
it applies sampling and exclusions. A generated suite can have no matching
models. The [Inference suites](coverage/inference/) specify their own models.
Use [the V2 test plan](../docs/plans/v2-test-consolidation.md#offline-checks) to compare
ordinary runs, replay selections and library coverage.

## Environment Variables

### Test Configuration
- `REQ_LLM_FIXTURES_MODE` - Controls fixture behavior (default: `replay`)
  - `record` - Record new fixtures from live API calls
  - `replay` - Use cached fixtures (default, no API calls)

### Model Selection
- `REQ_LLM_MODELS` - Model selection pattern (default: from config)
  - `"all"` - All available models
  - `"anthropic:*"` - All models from a provider
  - `"openai:gpt-4o,anthropic:claude-3-5-sonnet"` - Specific models (comma-separated)
- `REQ_LLM_SAMPLE` - Number of models to sample per provider
- `REQ_LLM_EXCLUDE` - Models to exclude (space or comma separated)

### Examples
```bash
# Test the selected Haiku model in the Anthropic suite
REQ_LLM_MODELS="anthropic:claude-haiku-4-5" mix test test/coverage/anthropic/comprehensive_test.exs

# Test all OpenAI models
REQ_LLM_MODELS="openai:*" mix test --only "provider:openai"

# Sample 1 model per provider
REQ_LLM_SAMPLE=1 mix test --only coverage
```

## Semantic Tags

Tests are organized by Provider → Model → Scenario hierarchy.

**Tag Dimensions:**
- `provider` - `:anthropic`, `:openai`, `:google`, `:groq`, `:openrouter`, `:xai`
- `model` - Model identifier without provider prefix (e.g., `claude-3-5-haiku-20241022`, `gpt-4o-mini`)
- `scenario` - Test scenario type:
  - `:basic` - Basic generate_text (non-streaming)
  - `:streaming` - Streaming with system context
  - `:token_limit` - Token limit constraints
  - `:usage` - Usage metrics and costs
  - `:tool_multi` - Tool calling with multiple tools
  - `:tool_none` - Tool avoidance
  - `:object_basic` - Object generation (non-streaming)
  - `:object_streaming` - Object generation (streaming)
  - `:reasoning` - Reasoning/thinking tokens
- `coverage` - Mark coverage tests with `coverage: true`

## HTTP Mocking

- Custom HTTP mocks use `ReqLLM.HTTP.Test.stub(:stub_name, &mock_function/1)` with `http_options: [adapter: {ReqLLM.HTTP.Test, :stub_name}]` when needed

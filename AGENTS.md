# AGENTS.md - ReqLLM Development Guide

**IMPORTANT: DO NOT WRITE COMMENTS INTO THE BODY OF ANY FUNCTIONS.**

## Project Overview
ReqLLM is a composable Elixir library for AI interactions built on Finch, providing a unified interface to AI providers through a modular adapter architecture. The library uses OpenAI Chat Completions as the baseline API standard, with providers implementing translation layers for non-compatible APIs.

## Common Commands

### Build & Test
- `mix test` - Run all tests using cached fixtures
- `mix test test/req_llm_test.exs` - Run specific test file
- `mix test --only describe:"model/1 top-level API"` - Run specific describe block
- `LIVE=true mix test` - Run against real APIs and (re)generate fixtures
- `REQ_LLM_DEBUG=1 mix test` - Run tests with verbose fixture debugging output
- `mix compile` - Compile the project
- `mix quality` or `mix q` - Run quality checks (format, compile --warnings-as-errors, dialyzer, credo)

### Coverage Validation
- `mix mc` or `mix req_llm.model_compat` - Show models with passing fixtures
- `mix mc "*:*"` - Validate all models (parallel, fixture-based)
- `mix mc --sample` - Validate sample model subset (config/config.exs)
- `mix mc anthropic` - Validate all Anthropic models
- `mix mc "openai:gpt-4o"` - Validate specific model
- `mix mc "xai:*" --record` - Re-record fixtures for xAI models
- `mix mc --available` - List all models from registry (priv/models_dev/)

**Coverage System Architecture:**
- **Model Registry**: provided by the `llm_db` dependency (no manual sync needed)
- **Fixture State**: `priv/supported_models.json` (auto-generated artifact)
- **Parallel Execution**: Tests run concurrently for speed
- **State Tracking**: Skips models with passing fixtures unless `--record` or `--record-all`

#### Test Filtering with Semantic Tags
ReqLLM uses structured key/value tags for precise test filtering:

**Tag Dimensions:**
- `category` - Test type (`:core`, `:streaming`, `:tools`, `:embedding`)
- `provider` - LLM provider (`:anthropic`, `:openai`, `:google`, `:groq`, `:openrouter`, `:xai`)

**Examples:**
- `mix test --only "category:core"` - Run all core tests
- `mix test --only "provider:anthropic"` - Run Anthropic tests only
- `mix test --only "category:core" --only "provider:openrouter"` - Run OpenRouter core tests
- `LIVE=true mix test --only "category:core" --only "provider:anthropic"` - Regenerate Anthropic core fixtures

### Code Quality
- `mix format` - Format Elixir code
- `mix format --check-formatted` - Check if code is properly formatted
- `mix dialyzer` - Run Dialyzer type analysis
- `mix credo --strict` - Run Credo linting (includes custom rule to enforce no comments in function bodies)

## Architecture & Structure

### Core Structure
- `lib/req_llm.ex` - Main API facade with generate_text/3, stream_text/3, generate_object/4
- `lib/req_llm/` - Core modules (Model, Provider, Error structures)
  - Operation modules (`generation.ex`, `embedding.ex`, `images.ex`, `speech.ex`, `transcription.ex`, `rerank.ex`, `ocr.ex`, `video.ex`, `compaction.ex`, `evaluation.ex`) resolve their input with `ReqLLM.RequestPlan.Input.resolve/4` and plan with `ReqLLM.RequestPlan.from_input/3`
  - `ReqLLM.ModelResolver` resolves model input; `ReqLLM.ModelOperation` holds one descriptor for each execution operation
  - `ReqLLM.RequestPlan` holds the selected provider, transport, wire protocol, stream decoder, and response builder. `ReqLLM.Runtime` executes that plan. Keep provider credentials and request data out of plan metadata.
  - `ReqLLM.StreamServer` owns the stream queue, back pressure, and lifecycle; decode, usage, fixture, and telemetry work live in `stream_server/*`, `ReqLLM.Usage.StreamMerge`, and the owners below
- `lib/req_llm/providers/` - Provider-specific implementations (Anthropic, OpenAI, etc.)
  - Each large provider has one main module (`anthropic.ex`, `google.ex`, `azure.ex`, `amazon_bedrock.ex`, `openai/responses_api.ex`) that keeps the public functions and callbacks, and internal modules in its directory split by responsibility (options, request preparation, request encoding, response decoding, stream decoding, usage, response builder)
- One internal owner for each cross-cutting concern:
  - `ReqLLM.Provider.Reduction` - the value that buffered and streamed generation output reduce into; response builders implement its `from_buffered/3` and `to_response/2` callbacks
  - `ReqLLM.Usage.Pipeline` - usage normalization, pricing context, and cost for both paths
  - `ReqLLM.RetryPolicy` and `ReqLLM.HTTPErrorMapping` - retry decisions and HTTP status errors for buffered, streamed, and operation requests
  - `ReqLLM.Provider.FinishReason` - finish reason normalization for each wire vocabulary
  - `ReqLLM.Provider.ObjectExtraction` - structured object extraction from tool calls
  - `ReqLLM.FixtureCapture` - buffered, streamed, and billing fixture capture
  - `ReqLLM.Telemetry` - the one telemetry emitter; callers pass facts to it, and `ReqLLM.Telemetry.Reasoning` holds the reasoning rules
  - Where the buffered and streamed paths differ, the owner keeps one explicit clause for each source (`:buffered` or `:stream`); each difference is public behavior
- `lib/req_llm/http/` - Finch-native HTTP client layer (`ReqLLM.HTTP.{Request, Response, Multipart, Pool, Client}`)
- `maintainer/lib/` - Maintainer-only compatibility tooling (`ReqLLM.Compatibility.*`) and Mix tasks (`req_llm.model_compat`, `req_llm.model_support`, `req_llm.provider_drift`, `req_llm.billing`, `test.livebooks`), compiled only in `:dev` and `:test`
- `test/` - Canonical 2.0 test layout (see `test/AGENTS.md` for the detailed testing guide):
  - `test/req_llm/`: normal unit and mocked tests, mirroring `lib/req_llm/`; provider tests live in `test/req_llm/providers/`.
  - `test/integration/`: opt-in integration tests, excluded by default; run with `mix test test/integration/ --include integration`.
  - `test/coverage/`: recorded and live provider coverage, excluded by default; replay with `mix test test/coverage/ --include coverage`.
  - `test/contracts/`: extension contract tests.
  - `test/release/`: release construction tests.
  - `test/support/`: shared test code and fixtures.

Run `mix test` to include existing top-level tests and Mix task tests in `test/mix/`.

### Core Data Structures
- `ReqLLM.Context` - Conversation history as a collection of messages
- `ReqLLM.Message` - Single conversation message with multi-modal content support
- `ReqLLM.Message.ContentPart` - Individual content piece (text, image, tool call, etc.)
- `ReqLLM.Tool` - Function calling definition with schema and callback
- `ReqLLM.StreamChunk` - Unified streaming response format across providers
- `LLMDB.Model` - Canonical model metadata struct used by ReqLLM
- `ReqLLM.Response` - High-level LLM response with context and metadata

### Model Specs
- ReqLLM supports full explicit model specs for models that are not in LLMDB yet
- Keep this path backwards compatible: public APIs may still receive a plain map as `model_spec`
- Internally, plain-map model specs should be normalized into `%LLMDB.Model{}` as early as possible
- Prefer documenting advanced examples with `ReqLLM.model!/1` or `LLMDB.Model.new!/1`
- Do not require LLMDB catalog membership for full model specs; only require the metadata needed to route the request

### Provider Architecture
- Each provider implements `ReqLLM.Provider` behavior with single-stack callbacks:
  - `prepare_request/4` - Build `%ReqLLM.HTTP.Request{}` for both buffered and `stream: true` requests
  - `build_body/4` - Transform context/input and options into provider request payloads (optional)
  - `decode_response/2` - Decode `%ReqLLM.HTTP.Request{}, %ReqLLM.HTTP.Response{}` into canonical responses or errors
  - `decode_stream_event/2` or `/3` - Decode provider stream events to StreamChunk structs (streaming only, optional)
  - `extract_usage/2` - Extract usage/cost data (optional)
  - `translate_options/3` - Provider-specific parameter translation (optional)
- **Response Assembly**: `ReqLLM.Provider.ResponseBuilder` behaviour centralizes response construction from StreamChunks
  - `ResponseBuilder.for_protocol/2` selects the builder for a planned request. The host can override the wire default. `ResponseBuilder.for_model/1` supports cached responses and streams with no plan.
  - `Provider.Defaults.ResponseBuilder` handles OpenAI-compatible providers; Anthropic, Google, OpenAI Responses API, xAI, MiniMax, Reflection, and Bedrock Converse have their own builders
  - `StreamResponse.Materialization` reduces default streams incrementally. Builders that need the full sequence receive the ordered list of chunks. Keep the public stream and metadata shapes stable.
- Providers use `use ReqLLM.Provider` for registration and metadata loading, with defaults from `ReqLLM.Provider.Defaults`
- **Internal declarations**: A first-party provider states provider-specific facts (wire protocol, response builder, reasoning rules, pricing, surfaces, and similar) in `@doc false` functions named `resolved_*`. Core modules find them through `ReqLLM.Provider.Declarations`, which indexes only ReqLLM's own modules, and do not name provider atoms. These functions are not callbacks; a custom provider gets the default behavior without them
- **Buffered requests** use `Provider.Adapter.prepare_request/2`. First-party encoders can use the plan. Custom providers keep `prepare_request/4`. `Runtime` applies the result callback before the final telemetry event.
- **Streaming requests** use `Provider.HTTPRequest` for transport options and hooks. `HTTP.Client.prepare_stream/1` prepares the first Finch attempt. `stream_prepared/4` sends it and prepares fresh attempts for retries. The host handles the transport protocol. The planned decoder handles each event.
- **Options Translation**: Providers can implement `translate_options/3` to handle model-specific parameter requirements (e.g., OpenAI o1 models require `max_completion_tokens` instead of `max_tokens`)

### Encoding/Decoding System
- Provider callbacks handle encoding/decoding requests and responses
- Built-in defaults provide OpenAI-style wire format handling
- Providers can override `build_body/4` and `decode_response/2` for custom formats

## Code Style & Conventions

### General Style
- Follow standard Elixir conventions and use `mix format` for consistent formatting
- Use `@moduledoc` and `@doc` for comprehensive documentation
- Prefer pattern matching over conditionals where possible
- Use `{:ok, result}` / `{:error, reason}` tuple returns for fallible operations
- **No inline comments in method bodies** - code should be self-explanatory through clear naming and structure

### Imports & Dependencies
- Minimize imports, prefer explicit module calls (e.g., `ReqLLM.model!/1`)
- Group deps in mix.exs: runtime deps first, then dev/test deps with `, only: [:dev, :test]`

### Types & Validation
- Use Zoi schemas for structured data with validation:
  ```elixir
  @schema [
    field1: [type: :string, required: true],
    field2: [type: :integer, default: 0]
  ]
  ```
- Use Splode for structured error handling with specific error types

### Error Handling
- Return `{:ok, result}` or `{:error, %ReqLLM.Error{}}` tuples
- Use Splode error types: `ReqLLM.Error.API`, `ReqLLM.Error.Parse`, `ReqLLM.Error.Auth`
- Include helpful error messages and context in error structs

### Dialyzer
- Only add entries to `.dialyzer_ignore.exs` as an absolute last resort
- Prefer fixing the underlying type issue or improving type specs

### Testing & Fixture Workflow
- Tests are grouped by *capability*, not by individual function-call
- All suites use `ReqLLM.Test.LiveFixture.use_fixture/3` to abstract live vs cached responses
- Cached JSON fixtures live next to the test in `fixtures/<provider>/<test_name>.json` and are automatically written when the `LIVE=true` env-var is set
- Most suites run `async: true`. Suites that write fixtures are forced to synchronous execution via `@moduletag :capture_log`

```elixir
defmodule CoreTest do
  use ReqLLM.Test.LiveFixture, provider: :openai
  use ExUnit.Case, async: true

  describe "generate_text/3" do
    test "basic happy-path" do
      {:ok, text} =
        use_fixture(:provider, "core-basic", fn ->
          ReqLLM.generate_text!("openai:gpt-4o", "Hello!")
        end)

      assert text =~ "Hello"
    end
  end
end
```

## GitHub Review Labels

Use GitHub PR labels to track review state after triage:

- `ready_to_merge` - No blocking review findings remain, the PR is merge-clean, and GitHub CI is green
- `needs_work` - Blocking findings, missing coverage, merge conflicts, or failing CI still need follow-up before merge

### Review Label Rules

1. After every substantive PR review, apply exactly one of `ready_to_merge` or `needs_work`
2. When setting one review-state label, remove the other one in the same step
3. Only mark `ready_to_merge` when the reviewer believes the PR can merge without further code changes
4. Use `needs_work` when there are correctness risks, behavior regressions, missing critical tests, unresolved review comments, merge conflicts, or red GitHub checks
5. If you push follow-up commits to a PR branch, re-check the label state before finishing; do not leave stale `ready_to_merge` labels on a PR that still needs validation

### Common Commands

```bash
gh pr edit <number> --add-label ready_to_merge --remove-label needs_work
gh pr edit <number> --add-label needs_work --remove-label ready_to_merge
```

## Release Hygiene

- Do not modify `CHANGELOG.md`; release notes are generated from Git history during release, so keep changes focused on proper Conventional Commits.

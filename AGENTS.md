# ReqLLM development guide

ReqLLM is an Elixir client for LLM providers. It uses Finch for HTTP.
Keep the application API stable. See [the compatibility policy](COMPATIBILITY.md).

## Local checks

- Run `mix test` with recorded fixtures. See [the test guide](test/AGENTS.md)
  for focused runs, tags and integration tests.
- Run `mix quality` for formatting, compilation, Credo and Dialyzer.
- Run `mix mc anthropic` to check one provider or `mix mc "*:*"` for all.
  The task records fixture status in `priv/supported_models.json`.
- Use [the V1 comparison scripts](scripts/compat/README.md) to check upgrades.
- Get explicit approval before live calls, fixture recording or publication.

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
- `maintainer/lib/` - Compatibility tooling (`ReqLLM.Compatibility.*`) and Mix tasks (`req_llm.model_compat`, `req_llm.model_support`, `req_llm.provider_drift`, `req_llm.billing`, `test.livebooks`), included in the package for V1 callers. Tasks that read repository fixtures or use test support still require the checkout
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
- Group tests by capability. Follow [the test guide](test/AGENTS.md) for model selection and fixture replay.
- Keep tests that change global application or environment values synchronous. Restore the original values on exit.

## GitHub review labels

After each substantive review, set one review label and remove the other
in the same step. Use `ready_to_merge` only if the PR has no conflicts,
CI passes and no changes are necessary. Use `needs_work` for failures,
unresolved comments, missing tests or other risks. Check the label again
after a push. Remove a stale approval while validation is pending.

## Release hygiene

Use conventional commits. Do not edit `CHANGELOG.md`. The release workflow
generates it from Git history.

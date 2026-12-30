# Data Structures

## Overview

ReqLLM's canonical data model is the foundation for provider-agnostic AI interactions. It normalizes provider differences by enforcing a small, consistent set of structs that represent models, conversations, tools, responses, and streaming.

## Hierarchy

```
LLMDB.Model           # Canonical model metadata struct used by ReqLLM
    ↓
ReqLLM.Context        # Conversation history
    ↓
ReqLLM.Message        # A turn in the conversation
    ↓
ReqLLM.Message.ContentPart  # Typed content (text, images, files, tool calls, results)
    ↓
ReqLLM.Tool           # Tool definitions (name, description, schema)
    ↓
ReqLLM.StreamChunk    # Streaming events (content, tool_call, thinking, meta)
    ↓
ReqLLM.Response       # Canonical final response with usage and helpers
    ↓
ReqLLM.StreamResponse # Streaming handle with helpers
```

## Design goals

- **Provider-agnostic**: One set of types works across Anthropic, OpenAI, Google, etc.
- **Typed and explicit**: Discriminated unions for content; consistent fields, no surprises.
- **Composable and immutable**: Build contexts and messages with simple, predictable APIs.
- **Extensible**: Metadata fields and new content types can be added without breaking shape.

## 1) LLMDB.Model

Represents a model choice for a specific provider plus optional routing and capability metadata.

**Typical fields**:
- `provider`: atom, e.g., `:anthropic`
- `id`: string, e.g., `"claude-haiku-4-5"`
- `provider_model_id`: optional provider-facing wire ID
- `base_url`: optional per-model endpoint metadata
- `capabilities`, `limits`, `modalities`, `cost`, `pricing`, `extra`: optional metadata (often sourced from LLMDB)

**Constructors**:
```elixir
{:ok, model} = ReqLLM.model("anthropic:claude-haiku-4-5")

model =
  ReqLLM.model!(%{
    provider: :openai,
    id: "gpt-6-mini",
    base_url: "http://localhost:8000/v1"
  })

# Direct struct creation if you need full control
model = LLMDB.Model.new!(%{
  provider: :anthropic,
  id: "claude-3-5-sonnet-20241022",
  capabilities: %{tool_call: true},
  modalities: %{input: [:text, :image], output: [:text]},
  cost: %{input: 3.0, output: 15.0}
})
```

**How this supports normalization**:
- One way to specify models across providers.
- Common options are normalized; provider-specific options are translated by the provider adapter.
- See the [Model Specs](model-specs.md) guide for the full model-spec resolution rules and explicit model-specification path.

## 2) ReqLLM.Context

A conversation wrapper around a list of `Message` structs. Implements `Enumerable` and `Collectable` for ergonomic manipulation.

**Constructors and helpers**:
```elixir
import ReqLLM.Context
alias ReqLLM.Message.ContentPart

context = Context.new([
  system("You are a helpful assistant."),
  user("Summarize this document."),
  user([
    ContentPart.file(pdf_data, "report.pdf", "application/pdf")
  ])
])
```

**How this supports normalization**:
- One conversation format for all providers (no provider-specific role/content layouts).
- Multimodal content is embedded uniformly via `ContentPart`.

## 3) ReqLLM.Message

Represents one conversational turn with a role and a list of `ContentPart` items.

**Typical fields**:
- `role`: `:system` | `:user` | `:assistant` | `:tool` (when appropriate)
- `content`: list of `ContentPart`

**Examples**:
```elixir
alias ReqLLM.Message.ContentPart

msg = %ReqLLM.Message{
  role: :user,
  content: [ContentPart.text("Hello!")]
}
```

**How this supports normalization**:
- Every message has a uniform shape; multimodality is handled by `ContentPart` rather than provider-specific message types.

## 4) ReqLLM.Message.ContentPart

Typed content elements that compose a `Message`. Common variants:
- `text/1`: `ContentPart.text("...")`
- `text/2`: `ContentPart.text("...", metadata)` with metadata map
- `image_url/1`: `ContentPart.image_url("https://...")`
- `image_url/2`: `ContentPart.image_url("https://...", metadata)` with metadata
- `image/2`: `ContentPart.image(binary, "image/png")`
- `image/3`: `ContentPart.image(binary, "image/png", metadata)` with metadata
- `file/3`: `ContentPart.file(binary, "name.ext", "mime/type")`
- `file/4`: `ContentPart.file(binary, "name.ext", "mime/type", metadata)` with metadata
- `file_id/1`: `ContentPart.file_id("file_123")` for a legacy unowned provider reference
- `owned_file_id/3`: `ContentPart.owned_file_id("file_123", :openai, purpose: :assistants)`
  for an explicitly provider-owned reference
- `thinking/1`: `ContentPart.thinking("...")` for models that expose reasoning tokens
- `tool_call/2`: `ContentPart.tool_call("name", %{arg: "value"})` for assistant-issued calls
- `tool_result/2`: `ContentPart.tool_result("tool_call_id", %{...})` for tool outputs

**Example**:
```elixir
parts = [
  ContentPart.text("Analyze:"),
  ContentPart.image_url("https://example.com/chart.png")
]
```

**Metadata field**:

The `metadata` field allows passing provider-specific attributes through to the wire format. Currently supported metadata keys:

- `cache_control`: Anthropic prompt caching control (e.g., `%{type: "ephemeral"}`)
- `title`, `context`: document name and context for `file` parts (Amazon Bedrock Converse; Anthropic file references)
- `citations`: `true` asks for document citations (Amazon Bedrock Converse)
- `bucket_owner`: account that owns the bucket of an `s3://` source (Amazon Bedrock Converse)
- `guard_content`: Amazon Bedrock guardrail selection on the Converse API (`true` or `%{qualifiers: [...]}`)

```elixir
# Enable prompt caching for text content
cached_text = ContentPart.text(
  "Long system prompt to cache...",
  %{cache_control: %{type: "ephemeral"}}
)

# Enable prompt caching for images
cached_image = ContentPart.image_url(
  "https://example.com/large-diagram.png",
  %{cache_control: %{type: "ephemeral"}}
)

# Or with binary image data
cached_binary_image = ContentPart.image(
  image_data,
  "image/png",
  %{cache_control: %{type: "ephemeral"}}
)
```

### Provider-owned file references

`owned_file_id/3` adds lifecycle information without adding fields to
`ContentPart` or changing `file_id/1`. Ownership lives under the reserved
`"req_llm" -> "provider_file"` metadata namespace:

```elixir
owned_file =
  ContentPart.owned_file_id("file_123", :openai,
    media_type: "application/pdf",
    purpose: :assistants,
    status: :processed,
    expires_at: ~U[2030-01-01 00:00:00Z],
    size: 12_345,
    sha256: "...",
    provider_metadata: %{tenant: "documentation"}
  )
```

ReqLLM validates only explicitly owned references. Using an owned file with a
different provider, or using it after a known `expires_at`, returns
`ReqLLM.Error.Invalid.ProviderFileReference` before a model request starts.
Plain `file_id/1` references remain unowned and retain their existing routing,
encoding, errors, struct value, JSON, and inspection behavior.

OpenAI and Anthropic encode a matching owned reference through their existing
file-ID wire format. Google encodes the reference ID as a Gemini `fileData`
URI. The constructor does not upload data, read local paths, or infer ownership
from an ID prefix. OpenAI callers that need an upload lifecycle can use the
provider-scoped `ReqLLM.Providers.OpenAI.Files` module; upload support is not
part of the common provider behaviour.

`ContentPart.provider_file_reference/1` returns the complete persisted record.
Treat it as sensitive because it contains the provider reference ID. Use
`ContentPart.inspect_provider_file/1` for a redacted diagnostic value; regular
`Inspect` and telemetry also redact IDs, URLs, and credential-like metadata for
owned references.

**How this supports normalization**:
- Discriminated union eliminates polymorphism across providers.
- New content types can be added without changing the `Message` shape.
- Metadata enables provider-specific features without breaking the canonical model.

## 5) ReqLLM.Tool

Defines callable functions (aka "tools" or "function calling") with validation.

**Typical fields**:
- `name`: string
- `description`: string
- `parameter_schema`: a `NimbleOptions` keyword list or a raw JSON Schema map
- `callback`: function or MFA tuple to execute the tool

**Example**:
```elixir
{:ok, tool} = ReqLLM.Tool.new(
  name: "get_weather",
  description: "Gets weather by city",
  parameter_schema: [city: [type: :string, required: true]],
  callback: fn %{city: city} -> {:ok, "Weather in #{city}: sunny"} end
)

# Execute locally (e.g., after a model issues a tool_call)
{:ok, result} = ReqLLM.Tool.execute(tool, %{"city" => "NYC"})
```

**How this supports normalization**:
- One tool definition is used across providers that support function/tool calling.
- Tool calls/results appear in `ContentPart` and `StreamChunk` the same way for all providers.
- Structured tool results should be represented in the content body as JSON when
  they carry model-visible semantics like `%{ok: true, result: ...}` or
  `%{ok: false, error: ...}`. Message metadata can preserve the original native
  output for adapters and local consumers, but it should not be the only source
  of meaning for follow-up model turns.

### Check tool arguments against a raw JSON Schema

By default, a tool with a raw JSON Schema accepts any argument map locally.
For a tool loaded at runtime, set `validate_json_schema: true` when you create
the tool. This option is independent of `strict` and leaves the provider
schema unchanged.

```elixir
tool = ReqLLM.tool(
  name: "lookup",
  description: "Look up a record",
  parameter_schema: %{
    "type" => "object",
    "properties" => %{"id" => %{"type" => "string"}},
    "required" => ["id"],
    "additionalProperties" => false
  },
  validate_json_schema: true,
  callback: fn %{"id" => id} -> {:ok, id} end
)

{:error, %ReqLLM.Error.Validation.Error{tag: :parameter_validation}} =
  ReqLLM.Tool.validate_input(tool, %{"id" => 42})

{:ok, "abc"} = ReqLLM.Tool.execute(tool, %{"id" => "abc"})
```

`validate_input/2` checks the arguments without calling the tool. `execute/2`
runs the same check and calls the tool only on success. Both APIs preserve
string keys. If the host uses its own tool runtime, pass it only the arguments
from a successful check.

Use a trusted draft 2020-12 schema with string keys. ReqLLM checks the schema
at construction and builds a local JSV validator. It supports nested objects,
arrays, local references and constraints such as `enum` and `minimum`. A schema
error or unresolved reference stops construction. The host must enforce
`format`, custom keywords and application rules itself. See `ReqLLM.Tool` for
the limits of local validation.

### Tool calls and provider-executed builtins

`ReqLLM.ToolCall` represents assistant tool-call requests. Most tool calls are local work your app should execute, but some providers also return server-side builtin calls (for example OpenAI Responses API `web_search_call`). ReqLLM preserves those with `ReqLLM.ToolCall.new_builtin/3`; detect them with `ReqLLM.ToolCall.builtin?/1` and do not replay them as local tools.

### Continuing with matched tool results

`ReqLLM.Context.append_tool_exchange/3` appends a canonical assistant message
and its tool-result messages without executing tools or making another model
call. It validates IDs and names atomically, ignores provider-executed
builtins, and orders results to match the assistant calls. Provider-native
calls remain explicit and require matching results:

```elixir
results = [
  ReqLLM.Context.tool_result("call_2", "get_time", "10:00 CEST"),
  ReqLLM.Context.tool_result("call_1", "get_weather", "72°F and sunny")
]

{:ok, continued_context} =
  ReqLLM.Context.append_tool_exchange(input_context, response, results)

{:ok, next_response} =
  ReqLLM.generate_text(model, continued_context, tools: tools)
```

The second model call remains explicit and application-owned. The helper also
accepts `response.message`; when passed `response.context`, it recognizes the
assistant message already present and appends only the matched results.

## 6) ReqLLM.StreamChunk

Unified streaming event payloads emitted during `stream_text`.

**Common chunk types**:
- `:content` — text tokens or content fragments
- `:thinking` — reasoning tokens (if provider exposes them)
- `:tool_call` — a call intent with name and arguments
- `:meta` — metadata such as `finish_reason`, usage deltas, etc.

**Example**:
```elixir
%ReqLLM.StreamChunk{type: :content, text: "Hello"}
%ReqLLM.StreamChunk{type: :tool_call, name: "get_weather", arguments: %{city: "NYC"}}
%ReqLLM.StreamChunk{type: :meta, metadata: %{finish_reason: "stop"}}
```

**How this supports normalization**:
- All providers' streaming formats are mapped into this single, consistent event model.

## 7) ReqLLM.Response

Canonical final response returned by non-streaming calls (and available after streaming completes, when applicable).

**Typical fields and helpers**:
- `content`/`messages`: unified assistant output as Messages/ContentParts
- `usage`: normalized token/cost data when available
- helpers: `ReqLLM.Response.text/1`, `ReqLLM.Response.object/1`, `ReqLLM.Response.usage/1`

**Example**:
```elixir
{:ok, response} = ReqLLM.generate_text("anthropic:claude-haiku-4-5",
  [ReqLLM.Context.user("Hello")]
)

text = ReqLLM.Response.text(response)
usage = ReqLLM.Response.usage(response)
```

### Generated files and media

Call `ReqLLM.Response.generated_media/1` on a completed response. This helper reads the current assistant turn and supported tool results. It does not inspect the conversation history, download a file or add a part to the next request. Existing `files/1`, `images/1` and `output_items/1` keep their original results.

```elixir
{:ok, response} =
  ReqLLM.generate_text(model, prompt, capture_generated_media: true)

for part <- ReqLLM.Response.generated_media(response) do
  origin = get_in(part.metadata, ["req_llm", "generated_media"])

  case part do
    %{data: bytes} when is_binary(bytes) -> {:inline, bytes, part.media_type}
    %{url: url} when is_binary(url) -> {:remote, url}
    %{file_id: id} -> {:reference, id, origin["scope"], origin["container_id"]}
  end
end
```

For a stream, pass the same option to `ReqLLM.stream_text/3`. Consume the stream once with `ReqLLM.StreamResponse.to_response/1` or `process_stream/2`. Pass the returned response to the helper. The option adds no public media events.

All providers use the same helper for media already present in assistant content. A provider can return only the outputs its model and endpoint support. Select any required tools separately. For Gemini chat on Google and Vertex AI, capture also forwards an explicit `response_modalities` selection to generateContent. Capture alone does not request an image.

| Output | What the helper can read |
| --- | --- |
| Assistant media from any provider, including OpenRouter chat and the OpenAI and xAI image APIs | Existing inline parts, URLs and file references. |
| Anthropic Messages and Skills, including compatible results on Azure, Bedrock and Vertex AI | File IDs in code, encrypted code and Bash execution results. |
| OpenAI Responses and Codex | Container file citations and completed Code Interpreter image URLs when present. |
| Google Interactions | Image, audio, video and document parts. The returned copy puts a remote URI in `url` and keeps opaque IDs in `file_id`. |
| Responses on OpenAI, Codex, xAI, Azure, Bedrock Mantle and Meta | Set `capture_generated_media: true` to retain final `image_generation_call` results. For xAI, select `provider_options: [xai_api: :responses]` and configure the image tool. |
| Gemini generateContent chat on Google and Vertex AI | Set `capture_generated_media: true` to retain visible inline data from the first candidate. On Google, use `provider_options: [google_api: :generate_content, response_modalities: ["TEXT", "IMAGE"]]`. On Vertex AI, use `provider_options: [response_modalities: ["TEXT", "IMAGE"]]`. |

Capture is off by default. With capture on, ReqLLM keeps the additional bytes in memory on the response, outside the replayable message. The capture is omitted from diagnostic summaries and its bytes are excluded from JSON encoding. The original provider metadata and replay records can still contain sensitive values.

ReqLLM separates automatic cache keys by capture setting and, when capture is enabled, by requested response modalities. If you supply `cache_key`, use a separate key for each setting. The cache must retain the response struct to preserve captured bytes. A cache hit cannot restore data that was never stored.

A cached stream normally reconstructs text, thinking and tool calls. To discover media from the cached assistant message, enable capture when you store and replay the response. This keeps the original public stream unchanged.

For inline image parts, the helper recognizes JPEG, PNG, WebP and GIF headers. If the header and the declared media type disagree, the returned copy uses the detected type. Other formats keep their declared type. The original message and `images/1` stay unchanged. A header check does not validate the complete file.

The helper returns assistant parts in message order, including nested execution files, then captured media, interpreter images and container citations. It keeps the first occurrence of a scoped file ID or exact remote URI. Separate inline outputs can contain identical bytes. Malformed entries and partial image previews do not produce parts.

Check `origin["source"]` for `"assistant"`, `"tool_output"` or `"container_citation"`. A container citation identifies a referenced file. It does not establish that the current call created it. Ordinary source citations and input attachments are excluded. Preserve both the container ID and file ID. Use the account and service from the original request. A protocol name cannot prove ownership. Existing explicit ownership is available through `ReqLLM.Message.ContentPart.provider_file_reference/1`.

The application controls access, downloads, storage and deletion. Treat URLs, filenames and IDs as untrusted data. Keep these parts out of logs. The table describes tested decoder inputs. Model and endpoint availability can vary. The helper cannot identify a thought image if an older image decoder already removed its marker. Raw Chat Completions audio, other OpenRouter file types and xAI execution files have no dedicated extractor.

### Usage Structure

The `usage` field contains normalized usage data with token counts, costs, and tool/image usage:

```elixir
%{
  # Token counts
  input_tokens: 150,
  output_tokens: 200,
  total_tokens: 350,
  reasoning_tokens: 0,        # For reasoning models (o1, o3, gpt-5)
  cache_read_tokens: 100,     # Input tokens read from cache
  cache_write_tokens: 0,      # Input tokens written to cache
  cached_tokens: 100,         # Compatibility alias for cache_read_tokens
  cache_creation_tokens: 0,   # Compatibility alias for cache_write_tokens

  # Cost breakdown (USD)
  input_cost: 0.00045,
  output_cost: 0.0006,
  total_cost: 0.00105,

  # Detailed cost by category
  cost: %{
    tokens: 0.00105,
    tools: 0.02,              # Web search, function calls
    images: 0.0,              # Image generation
    total: 0.02105,
    line_items: [...]         # Per-component cost details
  },

  # Tool usage (web search, etc.)
  tool_usage: %{
    web_search: %{count: 2, unit: "call"}
  },

  # Image usage (for image generation)
  image_usage: %{
    generated: %{count: 1, size_class: "1024x1024"}
  }
}
```

See the [Usage & Billing Guide](usage-and-billing.md) for comprehensive documentation.

**How this supports normalization**:
- One response object to extract text, structured objects, and usage across providers.

## 8) ReqLLM.StreamResponse

Handle for streaming operations with helpers to consume chunks or tokens.

**Example**:
```elixir
{:ok, sr} = ReqLLM.stream_text("anthropic:claude-haiku-4-5",
  [ReqLLM.Context.user("Tell me a story")]
)

# Stream raw chunks
ReqLLM.StreamResponse.stream(sr)
|> Stream.each(fn chunk ->
  case chunk.type do
    :content -> IO.write(chunk.text)
    :tool_call -> IO.inspect(chunk, label: "Tool call")
    :meta -> :ok
    _ -> :ok
  end
end)
|> Stream.run()

# Or tokens helper (if available)
ReqLLM.StreamResponse.tokens(sr)
|> Stream.each(&IO.write/1)
|> Stream.run()
```

**How this supports normalization**:
- Same streaming consumption API for every provider; adapters convert SSE/WS specifics into `StreamChunk`.

## 9) Validation and type safety

ReqLLM provides validation utilities so you can fail early and clearly:
- `ReqLLM.Context.validate/1`
- `ReqLLM.StreamChunk.validate/1`
- Tool argument validation via `NimbleOptions` or opt-in JSON Schema validation

**Example**:
```elixir
case ReqLLM.Context.validate(context) do
  {:ok, ctx} -> ReqLLM.generate_text(model, ctx)
  {:error, reason} -> raise ArgumentError, "Invalid context: #{reason}"
end
```

## 10) End-to-end example (provider-agnostic)

`generate_text/3` returns tool calls for your application to execute. Each turn
uses the previous response's context and the tool results. This example allows
up to four model requests and stops if the model still requests tools on the last turn.

```elixir
alias ReqLLM.Message.ContentPart

{:ok, model} = ReqLLM.model("anthropic:claude-haiku-4-5")

{:ok, tool} = ReqLLM.Tool.new(
  name: "get_weather",
  description: "Gets weather by city",
  parameter_schema: [city: [type: :string, required: true]],
  callback: fn %{city: city} -> {:ok, "Weather in #{city}: sunny"} end
)

context = ReqLLM.Context.new([
  ReqLLM.Context.system("You are a helpful assistant."),
  ReqLLM.Context.user([
    ContentPart.text("What is the weather in NYC today?")
  ])
])

max_turns = 4

final_response =
  Enum.reduce_while(1..max_turns, context, fn turn, context ->
    {:ok, response} = ReqLLM.generate_text(model, context, tools: [tool])

    case ReqLLM.Response.tool_calls(response) do
      [] ->
        {:halt, response}

      _calls when turn == max_turns ->
        raise "The model still requested tools after #{max_turns} turns"

      calls ->
        {:cont, ReqLLM.Context.execute_and_append_tools(response.context, calls, [tool])}
    end
  end)

IO.puts("Answer: " <> ReqLLM.Response.text(final_response))
IO.inspect(ReqLLM.Response.usage(final_response), label: "Final turn usage")
```

**How this supports normalization**:
- At no point does your application code need to branch on provider.
- Providers translate request/response specifics into these canonical types.

## Key takeaways

- The canonical data structures are the heart of ReqLLM's "normalize everything" approach.
- Build contexts, messages, and tools once; reuse them across providers.
- Consume streaming and final results through a single, consistent API.

# Google (Gemini)

Access Gemini models with built-in web grounding, thinking capabilities, the Decisions API, and the Gemini Interactions API.

## Configuration

```bash
GOOGLE_API_KEY=AIza...
```

Requests send the API key in the `x-goog-api-key` header by default, including
streaming, embeddings, image generation, and cached-content operations. This
keeps the credential out of request URLs and URL-based logs.

For proxies that require query authentication, pass
`provider_options: [google_auth_header: false]`. For `Google.CachedContent`
functions, pass `google_auth_header: false` directly in the options.

## Model Specs

For the full model-spec workflow, see [Model Specs](model-specs.md).

Use exact Gemini IDs from [LLM Catalog](https://llmcatalog.dev) when possible. If you need to work ahead of the registry, use `ReqLLM.model!/1` to build a full explicit model spec.

## Decisions API

Use `ReqLLM.evaluate/4` with Gemini Decisions for boolean checks, choices, and
rubric scores. Results include probabilities and confidence instead of generated
text. The adapter calls `POST /v1beta/decisions` with the same `GOOGLE_API_KEY`
configuration as other Google requests.

For a model not yet included in your LLMDB catalog, use an explicit model spec:

```elixir
model = ReqLLM.model!(%{
  provider: :google,
  id: "gemini-decision-1",
  capabilities: %{evaluate: true, chat: false},
  execution: %{
    evaluate: %{
      supported: true,
      family: "google_decisions",
      wire_protocol: "google_decisions",
      transport: "http",
      path: "/decisions",
      provider_model_id: "gemini-decision-1"
    }
  }
})

{:ok, result} = ReqLLM.evaluate(model, "The parcel arrived with a cracked mug.", %{
  damaged: %{type: :boolean, instructions: "Is the item damaged?"},
  team: %{
    type: :choice,
    instructions: "Which team should handle this?",
    criteria: %{billing: "Payment problems", support: "Product problems"}
  },
  severity: %{
    type: :score,
    instructions: "How severe is the problem?",
    criteria: ["Minor", "Major", "Critical"]
  }
})

result.object["damaged"]["probability"]
result.object["team"]["probabilities"]
result.object["severity"]["score"]
```

Boolean questions map to Google's `noul` type; responses expose `type: "boolean"`
and `"probability"`. Native `:noul` questions are accepted too. Choice and score
answers retain `"confidence"`, `"probabilities"`, and the score's `"legend"`.
Scores are weighted averages of zero-based rubric levels. Original response data,
including usage by modality, remains in `result.provider_meta.raw_response`.

Plain map and list states are serialized as JSON text. For multimodal evaluation,
pass exactly one user message in a context:

```elixir
alias ReqLLM.Message.ContentPart

context = ReqLLM.Context.new([
  ReqLLM.Context.user([
    ContentPart.text("Inspect the item in this photo.\n"),
    ContentPart.image(File.read!("item.png"), "image/png", %{resolution: "low"}),
    ContentPart.file(File.read!("receipt.pdf"), "receipt.pdf", "application/pdf")
  ])
])

ReqLLM.evaluate(model, context, %{
  damaged: %{type: :boolean, instructions: "Is the photographed item damaged?"}
})
```

`ContentPart.file/4` accepts audio, video, and PDF bytes with their actual MIME
type. Image and video URL parts support HTTPS URLs; use `mime_type` metadata if
the URL does not identify its file format. `ContentPart.file_id/2` accepts a
Google Files API URI. Image and video parts accept `resolution` metadata.
Conversation history, system messages, tool calls, YouTube URLs, and `gs://`
URIs are unsupported. The API requires `v1beta` and supports up to 1,000 questions
per request, with 2–255 options per choice or score question. It has no streaming
mode. See [Google's Decisions API documentation](https://aistudio.google.com/docs/decisions-api)
for the current limits and supported media formats.

**Vertex AI availability:** Google currently lists Cloud support as coming soon.
Use the direct `:google` provider; `:google_vertex` cannot execute Decisions
requests yet. See the [launch announcement](https://blog.google/innovation-and-ai/technology/developers-tools/gemini-decisions-api/).

## Interactions API

Use the Gemini Interactions API (`/{api_version}/interactions`, `Api-Revision: 2026-05-20`)
for stateful server-stored conversations, background and Managed Agent runs,
resumable SSE streaming, and built-in server-side tools. Unlike `:generate_content`,
Interactions defaults to `v1` for model requests (with function tools and grounding
allowed on `v1`) and `v1beta` for Managed Agents (`agent`) or `v1beta_`-prefixed
interaction IDs.

Opt in explicitly via `provider_options: [google_api: :interactions]`, or
automatically by passing any Interactions-only option (`previous_interaction_id`,
`store`, `agent`, `agent_config`, `environment`, `background`, `service_tier`,
`continuation_token`, `last_event_id`, `interactions_resume_id`, `google_file_search`,
`google_mcp_servers`, `google_code_execution`, `google_search_types`, or `labels`).

### Buffered, Streaming, and Structured Outputs

```elixir
# Buffered text with Gemini 4 :xhigh reasoning
{:ok, response} = ReqLLM.generate_text(
  "google:gemini-4-hydrogen",
  "Summarize the key trade-offs of actor supervision.",
  reasoning_effort: :xhigh,
  provider_options: [google_api: :interactions]
)

# SSE streaming
{:ok, stream_response} = ReqLLM.stream_text(
  "google:gemini-4-hydrogen",
  "Count from 1 to 3.",
  provider_options: [google_api: :interactions]
)

{:ok, streamed} = ReqLLM.StreamResponse.to_response(stream_response)

# Structured object output
{:ok, structured} = ReqLLM.generate_object(
  "google:gemini-4-hydrogen",
  "Extract the city and country for Paris.",
  [city: [type: :string, required: true], country: [type: :string, required: true]],
  provider_options: [google_api: :interactions]
)
```

### Stateful Chaining vs. Stateless Replay

For server-stored turns (`store: true`, the server default), pass
`previous_interaction_id: response.id` with the new user turn or tool results.
When chaining is omitted (`store: false` or stateless replay), pass `response.context`:
ReqLLM replays verified `steps`, signatures, and opaque `:provider_block` parts
verbatim without leaking steps across turns.

```elixir
{:ok, turn1} = ReqLLM.generate_text(
  "google:gemini-4-hydrogen",
  "Remember the code word: cedar.",
  provider_options: [google_api: :interactions]
)

{:ok, turn2} = ReqLLM.generate_text(
  "google:gemini-4-hydrogen",
  "What was the code word?",
  provider_options: [previous_interaction_id: turn1.id]
)
```

### Lifecycle Operations and Resumable Streaming

`ReqLLM.Providers.Google.InteractionsAPI` provides lifecycle helpers that accept
either an interaction ID or a `%ReqLLM.Response{}`:

```elixir
alias ReqLLM.Providers.Google.InteractionsAPI

# Start an interaction or Managed Agent in the background
{:ok, job} = ReqLLM.generate_text(
  "google:gemini-4-hydrogen",
  "Run a deep research pass on BEAM schedulers.",
  provider_options: [
    agent: "deep-research-pro-preview-12-2025",
    background: true
  ]
)

{:ok, current} = InteractionsAPI.get(job, api_key: api_key)
{:ok, done} = InteractionsAPI.wait(job, api_key: api_key, poll_interval: 5_000, timeout: 600_000)
{:ok, cancelled} = InteractionsAPI.cancel(job, api_key: api_key)
:ok = InteractionsAPI.delete(job, api_key: api_key)

# Resume or attach to an SSE stream (supports :last_event_id and v1 -> v1beta 404 fallback)
{:ok, stream_resp} = InteractionsAPI.stream(job, api_key: api_key, last_event_id: "evt_10")
```

`wait/2` accepts `:poll_interval` (default `5_000`), `:timeout` (default `600_000`),
and `:max_transient_retries` (default `3`).

### Built-in Tools and Vertex AI Availability

In Interactions mode you can enable built-in tools alongside `ReqLLM.tool/1`
functions using `google_grounding`, `google_search_types`, `google_url_context`,
`google_code_execution`, `google_file_search`, and `google_mcp_servers`.
Interactions API is supported on the direct `:google` provider; `:google_vertex`
remains on `:generate_content`.

## Function Calling

Use `tool_choice: :validated` (or `"validated"`) with `tools` to enable Gemini's
`VALIDATED` function-calling mode. It enforces function-schema adherence while
allowing the model to respond with either natural language or a function call.

```elixir
ReqLLM.generate_text("google:gemini-2.5-flash", "What is the weather in Madrid?",
  tools: tools,
  tool_choice: :validated
)
```

The same option works with `ReqLLM.stream_text/3`. See Google's
[function-calling modes reference](https://ai.google.dev/gemini-api/docs/generate-content/function-calling#function-calling-modes).

Gemini 3 can return a tool call and, on a later turn, a final answer that
matches a response schema. Pass both `tools` and `output: ReqLLM.Output.object(...)`
to `ReqLLM.generate_text/3`:

```elixir
ReqLLM.generate_text(
  "google:gemini-3-flash",
  "Look up the weather in Madrid, then return a summary.",
  tools: tools,
  output: ReqLLM.Output.object(summary: [type: :string, required: true])
)
```

A tool-call turn exposes tool calls and leaves the object unset. A JSON turn
exposes the object. Models before Gemini 3 still return a parameter error
(`tools are not supported`).

## Provider Options

Passed via `:provider_options` keyword:

### `google_auth_header`
- **Type**: Boolean
- **Default**: `true`
- **Purpose**: Send the API key in the `x-goog-api-key` header
- **Compatibility**: Set to `false` to send the credential in the `key` URL query parameter
- **Example**: `provider_options: [google_auth_header: false]`

### `google_api_version`
- **Type**: `"v1"` | `"v1beta"`
- **Default**: `"v1beta"` (with tools/grounding on `:generate_content`) or `"v1"` (for model requests on `:interactions`)
- **Purpose**: Select API version (`v1beta` required for `:generate_content` grounding and Managed Agents)
- **Example**: `provider_options: [google_api_version: "v1beta"]`
- **Note**: On `:generate_content`, auto-set to `v1beta` when `google_grounding` is used. On `:interactions`, defaults to `v1` for model requests (tools and grounding allowed on `v1`) and `v1beta` for Managed Agents (`agent`) or `v1beta_`-prefixed interaction IDs.

### `google_grounding`
- **Type**: Map
- **Purpose**: Enable Google Search grounding (requires v1beta)
- **Modern (Gemini 2.5)**: `%{enable: true}`
- **Legacy (Gemini 1.5)**: `%{dynamic_retrieval: %{mode: "MODE_DYNAMIC", dynamic_threshold: 0.7}}`
- **Example**: `provider_options: [google_grounding: %{enable: true}]`
- **Cost tracking**: Usage tracked in `response.usage.tool_usage.web_search` with `unit: "query"`

### `google_url_context`
- **Type**: Boolean
- **Purpose**: Enable URL context grounding - allows model to fetch and use content from specific URLs
- **Example**: `provider_options: [google_url_context: true]`
- **Note**: Requires v1beta (default)

### `google_thinking_budget`
- **Type**: Non-negative integer
- **Purpose**: Control thinking tokens for Gemini 2.5 models
- **`0`**: Disable thinking
- **Omit**: Dynamic allocation (default)
- **Example**: `provider_options: [google_thinking_budget: 4096]`

### `google_include_thoughts`
- **Type**: Boolean
- **Default**: `true` for chat (including streaming); structured output always disables summaries
- **Purpose**: Request thought summaries when a thinking budget or level is configured. Set to `false` when the caller does not consume summaries; this preserves the thinking budget/level.
- **Example**: `provider_options: [google_thinking_budget: 2048, google_include_thoughts: false]`
- **Note**: Has no effect when thinking is disabled or no thinking budget/level is configured.

### `google_thinking_level`
- **Type**: Atom or string (`:minimal`, `:low`, `:medium`, `:high`, `:xhigh`, or string equivalents)
- **Purpose**: Control thinking level on Gemini 3+ models and Interactions API requests. Cannot be combined with `google_thinking_budget`.
- **Example**: `provider_options: [google_thinking_level: :xhigh]`

### `google_safety_settings`
- **Type**: List of maps
- **Purpose**: Configure content safety filters
- **Categories**: `HARM_CATEGORY_HATE_SPEECH`, `HARM_CATEGORY_DANGEROUS_CONTENT`, `HARM_CATEGORY_HARASSMENT`, `HARM_CATEGORY_SEXUALLY_EXPLICIT`
- **Thresholds**: `BLOCK_NONE`, `BLOCK_ONLY_HIGH`, `BLOCK_MEDIUM_AND_ABOVE`, `BLOCK_LOW_AND_ABOVE`
- **Example**:
  ```elixir
  provider_options: [
    google_safety_settings: [
      %{category: "HARM_CATEGORY_HATE_SPEECH", threshold: "BLOCK_MEDIUM_AND_ABOVE"}
    ]
  ]
  ```

### Model compatibility

Use the model ID `gemini-helium` for Gemini Helium. ReqLLM applies the Gemini 4
rules to this model on both Google and Google Vertex AI.

For Gemini 3 and later, ReqLLM omits `candidateCount` and rejects an explicit
`google_candidate_count`. For Gemini 3.5 Flash-Lite and Gemini 3.6 or later,
ReqLLM also rejects `temperature`, `top_p`, `top_k`, `reasoning_token_budget`,
and `google_thinking_budget` in text and structured output requests.

Use `reasoning_effort` to let ReqLLM select a supported thinking level.
To set an exact level, use `google_thinking_level` in `provider_options`.
The same levels apply on Google and Google Vertex AI.

| Model | Supported thinking levels |
| --- | --- |
| Gemini Helium | `:minimal`, `:low`, `:medium`, `:high`, `:xhigh` |
| Gemini 4 Hydrogen | `:low`, `:medium`, `:high`, `:xhigh` |
| Gemini 3.8 Flash | `:low`, `:medium`, `:high` |

On Helium, ReqLLM maps `reasoning_effort: :none` to `:minimal` and
`reasoning_effort: :max` to `:xhigh`. On Gemini 3.8 Flash, ReqLLM maps
`reasoning_effort: :xhigh` to `:high` and rejects an explicit
`google_thinking_level` of `:minimal` or `:xhigh`.

### `google_candidate_count`
- **Type**: Positive integer
- **Default**: `1`
- **Purpose**: Generate multiple candidates on Gemini 2.x (only first returned)
- **Example**: `provider_options: [google_candidate_count: 3]`

### Interactions API Options

- `google_api` (`:generate_content | :interactions | "generate_content" | "interactions"`): Select the Google API surface explicitly; defaults to `:generate_content` unless Interactions-only options are present.
- `previous_interaction_id` (`String.t()`): Continue a stateful multi-turn conversation from an existing interaction ID.
- `store` (`boolean()`): Control whether Google stores the interaction for retrieval and chaining.
- `agent` (`String.t()`): Managed agent identifier (for example, `"deep-research-pro-preview-12-2025"`). Defaults to `v1beta`.
- `agent_config` (`map()`): Managed agent configuration map.
- `environment` (`String.t() | map()`): Environment identifier or configuration map for agent requests.
- `background` (`boolean()`): Run the interaction asynchronously in the background.
- `service_tier` (`atom() | String.t()`): Service tier (`:flex`, `:standard`, or `:priority`).
- `continuation_token` (`String.t()`): Continuation token for multi-step Interactions calls.
- `last_event_id` (`String.t()`): SSE event ID from which to resume an Interactions stream.
- `interactions_resume_id` (`String.t()`): Interaction ID for `GET` stream resume routing.
- `response_format` (`map() | [map()]`): Response format specification for Interactions requests.
- `google_search_types` (`[atom() | String.t()]`): Search types for Google Search built-in tools (such as `web_search` and `image_search`).
- `google_code_execution` (`boolean() | map()`): Enable or configure server-side code execution in Interactions requests.
- `google_file_search` (`map()`): Configuration map for the `file_search` built-in tool.
- `google_mcp_servers` (`[map()]`): List of MCP server tool configurations for Interactions requests.
- `labels` (`map()`): Custom metadata labels as string key-value pairs.

### Embedding Options

#### `dimensions`
- **Type**: `128..3072`
- **Purpose**: Control embedding vector dimensions
- **Recommended**: `768`, `1536`, or `3072`
- **Example**: `provider_options: [dimensions: 768]`

#### `task_type`
- **Type**: String
- **Purpose**: Specify embedding task type
- **Values**: `RETRIEVAL_QUERY`, `RETRIEVAL_DOCUMENT`, `SEMANTIC_SIMILARITY`, `CLASSIFICATION`
- **Example**: `provider_options: [task_type: "RETRIEVAL_QUERY"]`

#### `title`
- **Type**: String
- **Purpose**: Document title for better embedding quality
- **Example**: `provider_options: [title: "Product Documentation", task_type: "RETRIEVAL_DOCUMENT"]`

## Grounding Cost Tracking

When using Google Search grounding, usage and costs are tracked in `response.usage`:

```elixir
{:ok, response} = ReqLLM.generate_text(
  "google:gemini-3-flash-preview",
  "What are the latest developments in quantum computing?",
  provider_options: [google_grounding: %{enable: true}]
)

# Access grounding/search usage
response.usage.tool_usage.web_search
#=> %{count: 3, unit: "query"}

# Access cost breakdown
response.usage.cost
#=> %{tokens: 0.001, tools: 0.015, images: 0.0, total: 0.016}
```

Google grounding uses `unit: "query"` to track the number of search queries performed.

## Text thought signatures

Gemini can return `thoughtSignature` on ordinary text parts, even without
`thought: true`. ReqLLM stores these signatures in each text content part's
`metadata[:thought_signature]`. Decoded streaming text chunks use the same
metadata key.

Buffered responses and assembled streaming responses preserve signed text
parts in both `response.message` and `response.context`. Distinct signed parts
stay separate. An empty text part with a signature also stays in the message,
but does not add visible text to `ReqLLM.Response.text/1`.

To continue a conversation, reuse `response.context` and append the next user
message or tool result. ReqLLM sends each text signature back on its original
part. Rebuilding history from `ReqLLM.Response.text/1` alone loses the signatures
and part boundaries. Treat signatures as opaque values. Do not edit them or
merge signed text parts.

This behavior also applies to Gemini on Google Vertex AI. Thinking signatures
remain in `message.reasoning_details`; text signatures do not create reasoning
details.

## Wire Format Notes

- Endpoint: `/models/{model}:generateContent`
- Auth: API key in query param or header
- System: Separate `systemInstruction` field
- Safety: Gemini-specific safety configuration

All differences handled automatically by ReqLLM.

For tool-only assistant turns, ReqLLM emits function-call parts without adding an
empty text part. Existing thinking, nonempty text, and tool-call signatures are
retained. Append the matching tool results before continuing the conversation.
This also applies to Gemini on Google Vertex AI.

## Assistant Prefill

Gemini 3.5 Flash-Lite and Gemini 3.6 or later models cannot end a text or object
request with a non-empty assistant turn. Older models retain prefill support.
This also applies to streaming requests. The local error is `ReqLLM.Error.Invalid.Parameter`.
ReqLLM checks the context before it sends the request. For `stream_text/3`, this
error is inside the streaming error tuple. System messages do not count as
conversation turns. Empty turns do not change the last non-empty turn.

Append a user message to request a response. For a tool call, append the tool
result before you continue the conversation.

See Google's [prefill migration guide](https://ai.google.dev/gemini-api/docs/generate-content/whats-new-gemini-3.6#2-prefilled-model-turn-validation).

## Resources

- [Google AI Documentation](https://ai.google.dev/docs)
- [Gemini API Reference](https://ai.google.dev/api/rest)

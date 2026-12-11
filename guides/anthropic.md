# Anthropic

Access Claude models through ReqLLM's unified interface. Supports all Claude 3+ models including extended thinking.

## Configuration

```bash
ANTHROPIC_API_KEY=sk-ant-...
```

## Model Specs

For the full model-spec workflow, see [Model Specs](model-specs.md).

Use exact Claude IDs from [LLM Catalog](https://llmcatalog.dev) when possible. If you need to call a new Claude release before it lands in LLMDB, build a full explicit model spec with `ReqLLM.model!/1`.

### OAuth Access Token (optional)

If your Anthropic setup uses OAuth, pass an access token and set auth mode:

```elixir
ReqLLM.generate_text(
  "anthropic:claude-sonnet-4-5",
  "Summarize this",
  auth_mode: :oauth,
  access_token: System.fetch_env!("ANTHROPIC_ACCESS_TOKEN")
)
```

You can also pass these under `provider_options`.

For file-backed OAuth credentials, provide a req_llm-compatible `oauth.json`
or `auth.json` entry under the `"anthropic"` key:

```json
{
  "anthropic": {
    "type": "oauth",
    "access": "...",
    "refresh": "...",
    "expires": 1735689600000
  }
}
```

```elixir
ReqLLM.generate_text(
  "anthropic:claude-opus-4-8",
  "Summarize this",
  provider_options: [auth_mode: :oauth, oauth_file: "/path/to/oauth.json"]
)
```

Expired credentials refresh automatically through Anthropic's OAuth token
endpoint, and the rotated access and refresh tokens are persisted to the same
file. Use `:auth_file` as an alias for `:oauth_file`; `:oauth_http_options`
forwards HTTP client options to the refresh request.

Without an explicit path, `oauth.json` or `auth.json` is looked up relative to the current working directory; deployments should set `REQ_LLM_OAUTH_FILE` or `config :req_llm, :oauth_file, "/absolute/path/to/oauth.json"` explicitly.

## Provider Options

Passed via `:provider_options` keyword:

### `claude_code_version`

- **Type**: String
- **Default**: `"2.1.322"`
- **Purpose**: Override the Claude Code version reported when `with_claude_subscription: true` is enabled with OAuth authentication. The user-agent, billing header, and billing checksum use the same version for streaming and non-streaming requests.

```elixir
ReqLLM.generate_text(
  "anthropic:claude-sonnet-4-5",
  "Summarize this",
  provider_options: [
    auth_mode: :oauth,
    access_token: System.fetch_env!("ANTHROPIC_ACCESS_TOKEN"),
    with_claude_subscription: true,
    claude_code_version: "2.1.322"
  ]
)
```

### `anthropic_top_k`

- **Type**: `1..40`
- **Purpose**: Sample from top K options per token
- **Example**: `provider_options: [anthropic_top_k: 20]`

### `anthropic_version`

- **Type**: String
- **Default**: `"2023-06-01"`
- **Purpose**: API version override
- **Example**: `provider_options: [anthropic_version: "2023-06-01"]`

### `stop_sequences`

- **Type**: List of strings
- **Purpose**: Custom stop sequences
- **Example**: `provider_options: [stop_sequences: ["END", "STOP"]]`

### `anthropic_metadata`

- **Type**: Map
- **Purpose**: Request metadata for tracking
- **Example**: `provider_options: [anthropic_metadata: %{user_id: "123"}]`

### `thinking`

- **Type**: Map
- **Purpose**: Enable extended thinking/reasoning
- **Example**: `provider_options: [thinking: %{type: "enabled", budget_tokens: 4096}]`
- **Access**: `ReqLLM.Response.thinking(response)`

Streaming responses preserve Anthropic's signed thinking blocks when the
response context is continued after tool calls. Pass the returned context to
the follow-up request rather than reconstructing thinking content manually.

### `anthropic_prompt_cache`

- **Type**: Boolean
- **Purpose**: Enable prompt caching
- **Example**: `provider_options: [anthropic_prompt_cache: true]`

### `anthropic_prompt_cache_ttl`

- **Type**: String (e.g., `"1h"`)
- **Purpose**: Cache TTL (default ~5min if omitted)
- **Example**: `provider_options: [anthropic_prompt_cache_ttl: "1h"]`

### `anthropic_cache_messages`

- **Type**: Boolean or Integer
- **Purpose**: Add cache breakpoint at a specific message position
- **Requires**: `anthropic_prompt_cache: true`
- **Values**:
  - `-1` or `true` - last message
  - `-2` - second-to-last, `-3` - third-to-last, etc.
  - `0` - first message, `1` - second, etc.
- **Examples**:

  ```elixir
  # Cache entire conversation (breakpoint at last message)
  provider_options: [anthropic_prompt_cache: true, anthropic_cache_messages: true]

  # Cache up to second-to-last message (before final user input)
  provider_options: [anthropic_prompt_cache: true, anthropic_cache_messages: -2]

  # Cache only up to first message
  provider_options: [anthropic_prompt_cache: true, anthropic_cache_messages: 0]
  ```

> **Note**: With `anthropic_prompt_cache: true`, system messages and tools are cached by default.
> Use `anthropic_cache_messages` to also cache conversation history. The offset applies to
> the messages array (user, assistant, and tool results), not system messages.
>
> **Lookback limit**: Anthropic only checks up to 20 blocks before each cache breakpoint.
> If you have many tools or long system prompts, consider where you place message breakpoints.

### `web_search`

- **Type**: Map
- **Purpose**: Enable web search tool with real-time web content access
- **Supported Models**: Claude Sonnet 4.5, Claude Sonnet 4, Claude Haiku 4.5, Claude Haiku 3.5, Claude Opus 4.5, Claude Opus 4.1, Claude Opus 4
- **Configuration Options**:
  - `max_uses` - Integer limiting the number of searches per request
  - `allowed_domains` - List of domains to include in results (e.g., `["wikipedia.org", "britannica.com"]`)
  - `blocked_domains` - List of domains to exclude from results (e.g., `["untrustedsource.com"]`)
  - `user_location` - Map with keys: `:type`, `:city`, `:region`, `:country`, `:timezone` for localized results
- **Pricing**: $10 per 1,000 searches plus standard token costs
- **Examples**:

  ```elixir
  # Basic web search with usage limit
  provider_options: [web_search: %{max_uses: 5}]

  # Web search with domain filtering
  provider_options: [
    web_search: %{
      max_uses: 3,
      allowed_domains: ["wikipedia.org", "britannica.com"]
    }
  ]

  # Web search with blocked domains
  provider_options: [
    web_search: %{
      blocked_domains: ["untrustedsource.com"]
    }
  ]

  # Web search with user location for localized results
  provider_options: [
    web_search: %{
      max_uses: 5,
      user_location: %{
        type: "approximate",
        city: "San Francisco",
        region: "California",
        country: "US",
        timezone: "America/Los_Angeles"
      }
    }
  ]

  # Combine with regular tools
  ReqLLM.chat(
    "What's the weather in NYC and latest tech news?",
    model: "anthropic:claude-sonnet-4-5",
    tools: [my_weather_tool],
    provider_options: [web_search: %{max_uses: 3}]
  )
  ```

> **Note**: Web search must be enabled by your organization administrator in the Anthropic Console.
> Domain filters cannot expand beyond organization-level restrictions. Claude automatically decides
> when to use web search and cites sources in its responses.

#### Web Search Cost Tracking

Web search usage and costs are tracked in `response.usage`:

```elixir
{:ok, response} = ReqLLM.generate_text(
  "anthropic:claude-sonnet-4-5",
  "What are the latest AI announcements?",
  provider_options: [web_search: %{max_uses: 5}]
)

# Access web search usage
response.usage.tool_usage.web_search
#=> %{count: 2, unit: "call"}

# Access cost breakdown
response.usage.cost
#=> %{tokens: 0.001, tools: 0.02, images: 0.0, total: 0.021}
```

Web search is billed at **$10 per 1,000 searches** plus standard token costs.

## Paused Turns

A long-running server tool, such as web search or tool search, can stop a response with
`stop_reason: "pause_turn"`. The model has not finished its turn. To let it continue, send the
request again with the paused assistant message appended unchanged.

ReqLLM reports a paused turn with `finish_reason: :incomplete`. Anthropic's own stop reason is
kept in `provider_meta["stop_reason"]`, so a caller can tell a paused turn from other incomplete
responses:

```elixir
{:ok, response} = ReqLLM.generate_text("anthropic:claude-sonnet-4-5", context, opts)

if response.provider_meta["stop_reason"] == "pause_turn" do
  context = ReqLLM.Context.append(context, response.message)
  ReqLLM.generate_text("anthropic:claude-sonnet-4-5", context, opts)
end
```

When streaming, the stop reason arrives on the terminal metadata chunk as
`provider_meta: %{"stop_reason" => "pause_turn"}`, and is in the stream's final
`provider_meta`.

## Structured output with tools

Pass `tools: tools` and `output: ReqLLM.Output.object(schema)` to
`ReqLLM.generate_text/3` or `ReqLLM.stream_text/3` on every turn.
ReqLLM sends the normalized schema in `output_config.format` alongside your tools.
Keep the schema and tools the same to avoid a format change in the cached prompt.
A tool call can arrive without any text. Check `ReqLLM.Response.tool_calls/1`
before you read the final value. See the tool loop example in `ReqLLM.Output`.

To force the `structured_output` tool, set
`provider_options: [anthropic_structured_output_mode: :tool_strict]`.
With other tools present, `generate_object/4` and `stream_object/4` still use
that mode by default.

## Wire Format Notes

- Endpoint: `/v1/messages`
- Auth: `x-api-key` header (not Bearer token)
- System messages: included in messages array
- Tool calls: content block structure
- Structured output: the JSON schema is sent as `output_config.format`, next to `output_config.effort`

All differences handled automatically by ReqLLM.

## Resources

- [Anthropic API Docs](https://docs.anthropic.com/claude/reference/getting-started-with-the-api)
- [Model Comparison](https://docs.anthropic.com/claude/docs/models-overview)

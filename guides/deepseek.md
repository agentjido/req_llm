# DeepSeek

Use DeepSeek AI models through their OpenAI-compatible API.

## Overview

DeepSeek provides language and reasoning models in the LLMDB catalog:

- **deepseek-flash** - DeepSeek V4.1 Flash (fast reasoning with lower latency)
- **deepseek-v4-pro** - DeepSeek V4 Pro (reasoning model with thinking support)
- **deepseek-v4-flash** - DeepSeek V4 Flash
- **deepseek-v4-flash-vision-exp** - DeepSeek V4 Flash Vision Exp (multimodal)

## Prerequisites

1. Sign up at https://platform.deepseek.com/
2. Create an API key
3. Add the key to your environment:

   ```bash
   # .env
   DEEPSEEK_API_KEY=your-api-key-here
   ```

## Usage

### Basic Generation

```elixir
{:ok, response} = ReqLLM.generate_text("deepseek:deepseek-flash", "Hello, how are you?")

# Or normalize first
model = ReqLLM.model!("deepseek:deepseek-flash")
{:ok, response} = ReqLLM.generate_text(model, "Hello!")
```

### Code Generation

```elixir
{:ok, response} = ReqLLM.generate_text(
  "deepseek:deepseek-v4-pro",
  "Write a Python function to calculate fibonacci numbers",
  temperature: 0.2,
  max_tokens: 2000
)
```

### Streaming

```elixir
{:ok, stream} = ReqLLM.stream_text("deepseek:deepseek-flash", "Tell me a story about space exploration")

for chunk <- stream do
  IO.write(chunk.text || "")
end
```

### With System Context

```elixir
context = ReqLLM.Context.new([
  ReqLLM.Context.system("You are a helpful coding assistant."),
  ReqLLM.Context.user("How do I parse JSON in Elixir?")
])

{:ok, response} = ReqLLM.generate_text("deepseek:deepseek-v4-pro", context)
```

## Thinking Mode & Reasoning Effort

DeepSeek models support thinking mode and `reasoning_effort` configuration.

### Thinking Mode

Use `provider_options: [thinking: ...]` to explicitly enable or disable thinking mode:

```elixir
# Enable thinking mode (default for reasoning models)
{:ok, response} = ReqLLM.generate_text(
  "deepseek:deepseek-v4-pro",
  "Solve this complex problem",
  reasoning_effort: :high,
  provider_options: [thinking: %{type: "enabled"}]
)

# Disable thinking mode
{:ok, response} = ReqLLM.generate_text(
  "deepseek:deepseek-v4-pro",
  "Quick question",
  provider_options: [thinking: %{type: "disabled"}]
)
```

### Reasoning Effort

The `reasoning_effort` option controls reasoning depth. DeepSeek supports `"none"`, `"low"`, `"high"`, and `"max"` levels, and ReqLLM maps standard effort atoms as follows:

- `:none` → `"none"`
- `:minimal`, `:low` → `"low"`
- `:medium`, `:high`, `:xhigh` → `"high"`
- `:max`, `:ultra` → `"max"`
- `:default` → omitted (uses the API default)

```elixir
{:ok, response} = ReqLLM.generate_text(
  "deepseek:deepseek-v4-pro",
  "Complex reasoning task",
  reasoning_effort: :max
)
```

## Helper Module

For convenience, create a wrapper module:

```elixir
defmodule MyApp.DeepSeek do
  def chat(prompt, opts \\ []) do
    ReqLLM.generate_text("deepseek:deepseek-flash", prompt, opts)
  end

  def think(prompt, opts \\ []) do
    ReqLLM.generate_text("deepseek:deepseek-v4-pro", prompt, Keyword.merge([temperature: 0.2], opts))
  end

  def stream_chat(prompt, opts \\ []) do
    ReqLLM.stream_text("deepseek:deepseek-flash", prompt, opts)
  end
end

# Usage
MyApp.DeepSeek.chat("Explain quantum computing")
MyApp.DeepSeek.think("Write a React component for a todo list")
```

## Configuration

### Environment Variables

- `DEEPSEEK_API_KEY` - Required. Your DeepSeek API key

### Per-Request API Key

```elixir
ReqLLM.generate_text(
  "deepseek:deepseek-flash",
  "Hello!",
  api_key: "sk-..."
)
```

## Available Models

| Model | Use Case | Context Window |
|-------|----------|----------------|
| `deepseek-flash` | DeepSeek V4.1 Flash — fast reasoning & general tasks | 1M tokens |
| `deepseek-v4-pro` | DeepSeek V4 Pro — complex reasoning with thinking support | 1M tokens |
| `deepseek-v4-flash` | DeepSeek V4 Flash | 1M tokens |
| `deepseek-v4-flash-vision-exp` | DeepSeek V4 Flash Vision Exp (multimodal) | 1M tokens |

Check https://api-docs.deepseek.com/ and [LLM Catalog (DeepSeek)](https://llmcatalog.dev/provider/deepseek) for the latest model IDs, pricing, and capabilities.

## Troubleshooting

### `"Using unverified model"` warning for unlisted model IDs

All active DeepSeek models listed above are in the LLMDB catalog and work directly as `"deepseek:<model_id>"` string specs. If you target an older or unlisted model ID not present in your local LLMDB catalog, ReqLLM still resolves it via fallback and logs an unverified-model warning.

To suppress the warning for unlisted models, use an inline model spec or disable unverified-model warnings globally:

```elixir
# Option 1: Inline model spec
ReqLLM.generate_text(
  %{provider: :deepseek, id: "your-model-id"},
  "Hello!"
)

# Option 2: Disable globally in config/config.exs
config :req_llm, warn_unverified_models: false
```

### Authentication Errors

- Ensure `DEEPSEEK_API_KEY` is set in your `.env` file
- Check that the API key is valid at https://platform.deepseek.com/

### Rate Limits

DeepSeek API has rate limits. If you encounter rate limiting:
- Implement exponential backoff
- Consider batching requests
- Check your plan limits at https://platform.deepseek.com/

## Resources

- [DeepSeek Platform](https://platform.deepseek.com/)
- [DeepSeek API Documentation](https://api-docs.deepseek.com/)
- [DeepSeek Thinking Mode Guide](https://api-docs.deepseek.com/guides/thinking_mode)
- [LLM Catalog: DeepSeek](https://llmcatalog.dev/provider/deepseek)
- [Model Specs Guide](model-specs.md) - For more on inline model specifications

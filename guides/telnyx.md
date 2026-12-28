# Telnyx

[Telnyx Inference](https://developers.telnyx.com/docs/inference/getting-started)
serves chat and embedding models. ReqLLM uses its OpenAI-compatible Chat
Completions and Embeddings APIs.

## Configuration

Create an API key in the [Telnyx portal](https://portal.telnyx.com) and set it in
the environment:

```bash
export TELNYX_API_KEY="your-api-key"
```

ReqLLM uses `https://api.telnyx.com/v2/ai/openai` by default.

## Text and streaming

Model IDs keep their `vendor/model` form:

```elixir
ReqLLM.generate_text("telnyx:zai-org/GLM-5.3-Flash", "Explain OTP supervision", max_tokens: 2_000)

ReqLLM.stream_text("telnyx:zai-org/GLM-5.3-Flash", "Tell me a story", max_tokens: 4_000)
```

`GET https://api.telnyx.com/v2/ai/openai/models` lists the models and needs the key.

GLM-5.3-Flash returns reasoning text, which ReqLLM exposes through
`ReqLLM.Response.thinking/1`. Reasoning tokens count against `max_tokens`, so a
low limit can end a response before any answer text.

## Tools and structured output

```elixir
weather =
  ReqLLM.tool(
    name: "get_weather",
    description: "Get current weather for a city",
    parameter_schema: [location: [type: :string, required: true]],
    callback: fn %{location: city} -> {:ok, "18C in #{city}"} end
  )

ReqLLM.generate_text("telnyx:zai-org/GLM-5.3-Flash", "What is the weather in Paris?",
  tools: [weather],
  max_tokens: 2_000
)

ReqLLM.generate_object(
  "telnyx:zai-org/GLM-5.3-Flash",
  "Invent a person.",
  [name: [type: :string, required: true], age: [type: :pos_integer, required: true]],
  max_tokens: 2_000
)
```

## Embeddings

LLMDB does not list Telnyx yet, so pass an explicit spec with the embeddings
capability:

```elixir
model =
  ReqLLM.model!(%{
    provider: :telnyx,
    id: "thenlper/gte-large",
    capabilities: %{embeddings: true}
  })

ReqLLM.embed(model, ["first text", "second text"])
```

`GET https://api.telnyx.com/v2/ai/openai/embeddings/models` lists the embedding
models.

## Model metadata

A chat model ID that is not in the catalog still works, and ReqLLM logs an
unverified-model warning. Cost is not calculated for those IDs.

## Current limits

This provider supports `:chat`, `:object`, and `:embedding`. Other ReqLLM
operations return a parameter error. The `:reasoning_effort` option is not sent
to Telnyx.

# AI API

[AI API (aiapi.network)](https://docs.aiapi.network) is a hosted, prepaid API for models
from several labs. ReqLLM uses its OpenAI-compatible Chat Completions API.

## Configuration

Create an API key on the [keys page](https://aiapi.network/keys) and set it in the
environment. ReqLLM sends it as a bearer token.

```bash
export AI_API_KEY="your-api-key"
```

ReqLLM uses `https://api.aiapi.network/v1` by default.

## Text and streaming

Use the model ID exactly as AI API lists it, without a vendor prefix:

```elixir
ReqLLM.generate_text("aiapi_network:deepseek-v4.1-flash", "Explain this code", max_tokens: 1_024)

ReqLLM.stream_text("aiapi_network:glm-5.3-flash", "Summarize this text", max_tokens: 1_024)
```

`GET https://api.aiapi.network/v1/models` lists the models your key can use.

## Model metadata

LLMDB does not list AI API yet. ReqLLM accepts model IDs directly and logs an
unverified-model warning. Use an explicit spec to supply model metadata when you
know its limits or capabilities.

```elixir
model = ReqLLM.model!(%{provider: :aiapi_network, id: "deepseek-v4.1-flash"})

ReqLLM.generate_text(model, "Hello")
```

## Supported operations

This provider supports `:chat` and `:object`.

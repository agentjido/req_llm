# AtmoRouter

[AtmoRouter](https://atmorouter.dev) is a prepaid LLM gateway for models from
several vendors. ReqLLM uses its OpenAI-compatible Chat Completions API.

## Configuration

Set your AtmoRouter API key in the environment. ReqLLM sends it as a bearer token.

```bash
export ATMOROUTER_API_KEY="your-api-key"
```

ReqLLM uses `https://atmorouter.dev/v1` by default.

## Text and streaming

Keep the route prefix and slash in the model ID when building a ReqLLM model spec.

```elixir
ReqLLM.generate_text("atmorouter:zai/glm-5.4", "Explain this code", max_tokens: 1_024)

ReqLLM.stream_text("atmorouter:ds/deepseek-flash", "Summarize this text", max_tokens: 512)
```

`GET https://atmorouter.dev/v1/models` lists the models.

## Model metadata

LLMDB does not list AtmoRouter yet. ReqLLM accepts model IDs directly and logs
an unverified-model warning. Use an explicit spec to supply model metadata when
you know its limits or capabilities.

```elixir
model = ReqLLM.model!(%{provider: :atmorouter, id: "zai/glm-5.4"})

ReqLLM.generate_text(model, "Hello")
```

## Supported operations

This provider supports `:chat` and `:object`.

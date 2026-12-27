# HaryAI

[HaryAI](https://haryai.com/en) is a third-party gateway for chat, image, video,
and audio models from several vendors. ReqLLM uses its OpenAI-compatible Chat
Completions API. Requests go to HaryAI, which forwards them to the selected model.

## Configuration

Create an API key in the [HaryAI dashboard](https://haryai.com/en/dashboard) and
set it in the environment. Usage is paid from a prepaid balance:

```bash
export HARYAI_API_KEY="your-api-key"
```

ReqLLM uses `https://api.haryai.com/v1` by default.

## Text and streaming

Model IDs have no vendor prefix:

```elixir
ReqLLM.generate_text("haryai:deepseek-flash", "Explain this code", max_tokens: 1_024)

ReqLLM.stream_text("haryai:claude-sonnet-5-6", "Solve this problem", max_tokens: 4_096)
```

`GET https://api.haryai.com/v1/models` lists the models and needs the key. Use the
entries whose `model_type` is `text` with this provider. The
[API documentation](https://haryai.com/en/docs/api) has the context and output limits.

## Model metadata

LLMDB does not list HaryAI yet. An ID that is not in the catalog still works, and
ReqLLM logs an unverified-model warning. Pass an explicit spec to set the limits and
capabilities yourself:

```elixir
model =
  ReqLLM.model!(%{
    provider: :haryai,
    id: "deepseek-flash",
    capabilities: %{chat: true, tools: %{enabled: true}},
    limits: %{context: 1_048_576, output: 384_000}
  })

ReqLLM.generate_text(model, "Hello")
```

## Current limits

This provider supports `:chat` and `:object`. The image, video, and audio models that
HaryAI also serves are not part of it, and HaryAI has no embeddings endpoint.

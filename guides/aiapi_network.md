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

## Reasoning and video input

For models that support reasoning, set `reasoning_effort` on chat, streaming,
or object requests. For example, use `reasoning_effort: :low`. Omit the option
or use `:default` to let the provider select the effort.

For models that accept video, such as `glm-5.3-flash`, use
`ReqLLM.Message.ContentPart.video_url/1` for a URL or
`ReqLLM.Message.ContentPart.file/3` for video bytes. Specify the video media
type, such as `"video/mp4"`. ReqLLM sends the bytes as a Base64 data URL.

## Model metadata

ReqLLM uses the metadata in your installed LLMDB catalog. If the catalog does
not include a model ID, ReqLLM accepts it and issues an unverified-model warning.
You can use an explicit model specification to avoid the warning.

```elixir
model = ReqLLM.model!(%{provider: :aiapi_network, id: "deepseek-v4.1-flash"})

ReqLLM.generate_text(model, "Hello")
```

## Supported operations

This provider supports `:chat` and `:object`.

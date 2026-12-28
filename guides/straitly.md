# Straitly

[Straitly](https://straitly.ai/docs/quickstart) is a paid gateway for models from
several vendors, billed from prepaid credits. ReqLLM uses its OpenAI-compatible
Chat Completions API.

## Configuration

Create an API key in the [Straitly dashboard](https://straitly.ai/app/keys) and set
it in the environment. ReqLLM sends it as a bearer token.

```bash
export STRAITLY_API_KEY="your-api-key"
```

ReqLLM uses `https://api.straitly.ai/v1` by default.

## Text and streaming

Use the model ID exactly as Straitly lists it. Some IDs have a vendor prefix and
some do not:

```elixir
ReqLLM.generate_text("straitly:claude-sonnet-5-5", "Explain this code", max_tokens: 1_024)

ReqLLM.stream_text("straitly:deepseek/deepseek-v4-1-flash", "Summarize this text", max_tokens: 1_024)
```

`GET https://api.straitly.ai/v1/models` lists the models.

## Model metadata

LLMDB does not list Straitly yet. ReqLLM accepts model IDs directly and logs an
unverified-model warning. Use an explicit spec to supply model metadata when you
know its limits or capabilities.

```elixir
model = ReqLLM.model!(%{provider: :straitly, id: "claude-sonnet-5-5"})

ReqLLM.generate_text(model, "Hello")
```

## Supported operations

This provider supports `:chat` and `:object`.

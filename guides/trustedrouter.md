# TrustedRouter

TrustedRouter routes requests to models from multiple vendors. ReqLLM uses
`https://api.trustedrouter.com/v1` and sends the API key as a bearer token.

## Configuration

Create a [TrustedRouter API key](https://trustedrouter.com/console/api-keys).
Set `TRUSTEDROUTER_API_KEY` in the environment or load it from a secret store.

```elixir
ReqLLM.put_key(:trustedrouter_api_key, System.fetch_env!("TRUSTEDROUTER_API_KEY"))
```

## Model specs

Use the prefix `trustedrouter:` followed by the vendor and model ID.
Check the [public catalog](https://api.trustedrouter.com/v1/models) for the
available models, prices, limits, and capabilities. These can vary by route.
ReqLLM warns when it cannot verify a model ID in LLMDB.

```elixir
model = "trustedrouter:deepseek/deepseek-v4-flash"
ReqLLM.generate_text(model, "What is a beam?", max_tokens: 128)
ReqLLM.stream_text(model, "Explain the difference between mass and weight.")
```

## Routing and privacy

Use `provider_options[:provider]` to send routing preferences. To require a
confidential route, set both the host and the privacy requirement.

```elixir
ReqLLM.generate_text("trustedrouter:trustedrouter/confidential", "Summarize this text.",
  base_url: "https://api.confidential.trustedrouter.com/v1",
  provider_options: [provider: %{min_privacy: "confidential"}]
)
```

The [TrustedRouter API guide](https://trustedrouter.com/docs) describes how
the gateway selects routes with verified confidential computing, encrypted
transport to the provider, and zero data retention. The confidential host
rejects requests without the required privacy setting. If no route qualifies,
the request fails. ReqLLM relies on the gateway for these checks. It does
not verify hardware attestation or encrypt the prompt independently.

## Operations

| ReqLLM function | Request | Notes |
| --- | --- | --- |
| `generate_text/3`, `stream_text/3` | Chat Completions | Tool calls require a model with tool support. |
| `generate_object/4` | Chat Completions | ReqLLM uses a structured output tool. |
| `embed/3` | Embeddings | Use an embedding model for a string or a batch of strings. |
| `speak/3` | Audio speech | Select a voice and format that the model supports. |
| `transcribe/3` | Audio transcriptions | Upload MP3 or PCM WAV. JSON is the default response format. |
| `rerank/2` | Rerank | Use the default host and prepaid credits. The confidential host does not support reranking. |

Use `provider_options: [session_id: "example"]` to group requests. For reranking,
set `return_documents: false` in the same options to omit document text from the
gateway response. Use an explicit model spec with the rerank capability if
the catalog does not list the model.

```elixir
model = %{provider: :trustedrouter, id: "voyage/rerank-2.5", capabilities: %{rerank: true}}

ReqLLM.rerank(model,
  query: "Which city is in France?",
  documents: ["Paris", "Tokyo"],
  top_n: 1,
  provider_options: [return_documents: false]
)
```

## Limits

The adapter has no decoder for image output, no asynchronous video job
handler, and no mapping for the decision API. It uses Chat Completions
for text and objects. It does not implement Responses or Batch requests.
There is no dedicated OCR or context compaction endpoint in the documented
operation set.

The [fixture tests](fixture-testing.md) require catalog entries and recordings.
Live response formats, reasoning content, usage, and cost have not yet been
verified against TrustedRouter. Check the gateway billing record for actual charges.

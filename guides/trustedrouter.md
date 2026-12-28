# TrustedRouter

TrustedRouter routes requests to models from multiple vendors. ReqLLM uses
`https://api.trustedrouter.com/v1` and sends the API key as a bearer token.
The [recorded tests](#recorded-coverage) run offline. Calls to the live API can incur charges.

## Configuration

Create a [TrustedRouter API key](https://trustedrouter.com/console/api-keys).
Set `TRUSTEDROUTER_API_KEY` in the environment. Under Mix, you can set it in
the local `.env` file before startup. To set the key explicitly, use the following call.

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

For chat and structured output, `provider_options: [deidentify: true]` asks
the gateway to mask detected personal information before forwarding the text.
This costs extra and can miss identifiers. It does not guarantee anonymity.
Use `provider_options: [tags: %{"team" => "support"}]` for
[cost allocation](https://trustedrouter.com/docs/tagging) on chat and embeddings.
For chat and objects, use `reasoning_effort: :low` on models that support it.
The value `:default` leaves the choice to the gateway. An explicit `reasoning`
map in `provider_options` takes precedence. Decision models can also accept
the `reasoning` map.

To request a [signed receipt](https://trustedrouter.com/docs/receipts) on chat,
pass `req_http_options: [headers: [{"x-inference-receipt", "true"}]]`.
This raises the service fee on managed prepaid calls. ReqLLM exposes the
receipt in `response.provider_meta["inference_receipt"]` or in a stream
metadata chunk. It does not verify the signature. Verification requires the
exact wire bytes, which you cannot reconstruct from the parsed response.

## Operations

| ReqLLM function | Request | Notes |
| --- | --- | --- |
| `generate_text/3`, `stream_text/3` | Chat Completions | Tool calls require a model with tool support. |
| `generate_object/4`, `stream_object/4` | Chat Completions | ReqLLM uses a structured output tool. |
| `embed/3` | Embeddings | Use an embedding model for a string or a batch of strings. |
| `speak/3` | Audio speech | Select a voice and format that the model supports. |
| `transcribe/3` | Audio transcriptions | Upload MP3 or PCM WAV. JSON is the default response format. |
| `rerank/2` | Rerank | Use the default host and prepaid credits. The confidential host does not support reranking. |
| `generate_image/3` | Images | `ReqLLM.Response.images/1` returns decoded bytes and media types. |
| `generate_video/3`, `query_video/3`, `wait_video/3` | Videos | Submit and poll a job. Download the result separately. |
| `evaluate/4` | Decisions | Pass a shared state and named boolean, choice or score questions. |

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

## Images and video

Choose settings from the route's supported parameters. For example, the
[Gemini image route](https://github.com/Lore-Hex/quill-router/blob/main/docs/image-generation.md)
selects its own output format. Pass `input_references` in `provider_options`
for routes that accept reference image URLs.

```elixir
image = %{provider: :trustedrouter, id: "google/gemini-3.1-flash-image"}
ReqLLM.generate_image(image, "A red boat", aspect_ratio: "16:9", provider_options: [resolution: "1K"])

video = %{
  provider: :trustedrouter, id: "bytedance/seedance-2.5",
  modalities: %{input: [:text], output: [:video]}
}

{:ok, job} = ReqLLM.generate_video(video, [prompt: "A red boat sailing"], duration: 5, resolution: "720p")
ReqLLM.wait_video(video, job.task_id)
```

For [video](https://github.com/Lore-Hex/quill-router/blob/main/docs/video-generation.md),
use frame images or reference URLs, never both. `generate_audio` and `video_seed`
are route-specific provider options. ReqLLM sets an idempotency key for each
image or video submission. A new call creates a new request, so keep the job ID
and poll it rather than resubmitting. A completed job's `url` requires a bearer
token and expires after the first successful download. Polling does not download
the video. Retention differs by route, including at the upstream provider.

## Decisions

When LLMDB lacks an execution contract, supply an explicit spec. TrustedRouter
accepts the OpenRouter-compatible [Decisions](https://trustedrouter.com/docs/decide)
format at `/v1/evaluate`. ReqLLM maps boolean questions to `noul` on the wire
and returns their probabilities in `response.object`.

```elixir
decision = %{
  provider: :trustedrouter, id: "trustedrouter/trev-1.0",
  capabilities: %{evaluate: true},
  execution: %{
    evaluate: %{
      supported: true, family: "openrouter_decisions", wire_protocol: "openrouter_decisions",
      path: "/v1/evaluate", provider_model_id: "trustedrouter/trev-1.0"
    }
  }
}

ReqLLM.evaluate(decision, "The package arrived early.",
  %{late: %{type: :boolean, instructions: "Was the package late?"}})
```

The raw decision response is available as `response.provider_meta.raw_response`.
The gateway can charge for a failed verification. ReqLLM respects
`x-should-retry: false` on decision responses.

## Usage and limits

Buffered and streamed chat preserve the selected route in `response.provider_meta["trustedrouter"]["routing"]`
when present. Streaming can report the route in the final usage event. Read
the complete stream before checking usage. ReqLLM converts reported
microdollars to USD and keeps explicit zero
distinct from an absent provider charge. `speak_detailed/3` reports the gateway's
`X-Usage-Cost` in call metadata. Check gateway billing records for actual charges.

- The documented image stream sends completed images only. ReqLLM does not
  offer progressive `stream_image/3` previews or multipart edits for this route.
- The gateway documents video polling and authenticated content downloads,
  not callback delivery or separate file upload and retrieval operations.
- The API guide lists no dedicated OCR or context compaction endpoint.
- Text and objects use Chat Completions. The adapter does not expose the
  alternative Responses and Messages protocols, inline Batch or Web Fetch
  as separate ReqLLM operations.

## Recorded coverage

Run the [fixture tests](fixture-testing.md) without a key. Leave
`REQ_LLM_MODELS` unset to select the recorded cases.

```bash
REQ_LLM_FIXTURES_MODE=replay mix test test/coverage/trustedrouter test/req_llm/test/rejected_fixtures_test.exs
```

| Route | Live responses saved on 2026-12-28 |
| --- | --- |
| `deepseek/deepseek-v4-flash`, `google/gemini-3.5-flash-lite` | Buffered and streamed text and objects, token limits, conversation history, tool selection and avoidance, both turns of a named tool call, reasoning requests and usage. DeepSeek also returned thinking content. |
| `trustedrouter/confidential` | Selected route with the required privacy setting and HTTP 400 without it |
| `openai/text-embedding-3-small`, `voyage/rerank-2.5` | Single and batch embeddings, ranked documents |
| `x-ai/grok-voice-tts-1.0`, `openai/whisper-1` | MP3 with a cost header, transcription of a WAV upload |
| `tongyi-mai/z-image-turbo`, `bytedance/seedance-2.5` | PNG image, silent video submission and every poll through completion |
| `trustedrouter/trev-1.0` | Boolean, choice and score answers |

The video test stops at the content URL. The one-time MP4 download was
verified separately. The receipt and de-identification options have mock
tests only. The recordings do not establish hardware attestation.

The test suite supplies missing model metadata locally. The published
`llm_db` 2026.12.3 snapshot contains seven TrustedRouter text routes. Its
limits differ from the live catalog, and it has no prices for these routes.
Use the explicit model specs above for operations that require capabilities
or execution metadata. Check current limits and prices before a live run.

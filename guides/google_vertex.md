# Google Vertex AI

Access Claude, Gemini, and MaaS models through Google Cloud's Vertex AI platform.

## Configuration

Vertex AI uses Google Cloud OAuth2 authentication. ReqLLM uses Application
Default Credentials (ADC) by default.

### Application Default Credentials (Recommended)

For local development:

```bash
gcloud auth application-default login
export GOOGLE_CLOUD_PROJECT="your-project-id"
export GOOGLE_CLOUD_REGION="global"
```

ReqLLM checks ADC sources in this order:

1. `GOOGLE_APPLICATION_CREDENTIALS` pointing to an ADC credential file
2. `GOOGLE_APPLICATION_CREDENTIALS_JSON` containing ADC credential JSON
3. The well-known gcloud ADC file, such as `~/.config/gcloud/application_default_credentials.json` (honors `CLOUDSDK_CONFIG`)
4. The Google Cloud metadata server

Supported ADC credential types include user ADC credentials from `gcloud auth
application-default login`, service account keys, workload identity credential
configuration files, and metadata server credentials. Local ADC files of type
`impersonated_service_account` are not supported yet.

### Service Account

**Environment Variables:**

```bash
GOOGLE_APPLICATION_CREDENTIALS="/path/to/service-account.json"
GOOGLE_CLOUD_PROJECT="your-project-id"
GOOGLE_CLOUD_REGION="global"
```

**Application Config:**

```elixir
config :req_llm, :google_vertex,
  service_account_json: "/path/to/service-account.json",
  project_id: "your-project-id",
  region: "global"
```

**Provider Options:**

```elixir
ReqLLM.generate_text(
  "google_vertex:claude-sonnet-4-5@20250929",
  "Hello",
  provider_options: [
    service_account_json: "/path/to/service-account.json",
    project_id: "your-project-id",
    region: "global"
  ]
)
```

## Model Specs

For the full model-spec workflow, see [Model Specs](model-specs.md).

Use exact Vertex model IDs from [LLM Catalog](https://llmcatalog.dev) when possible. For MaaS and other OpenAI-compatible Vertex models that are not in the registry yet, build a full explicit model spec with `ReqLLM.model!/1`. Some MaaS model IDs also need `extra.family` when the family cannot be inferred from the ID alone.

## Decisions API availability

Gemini Decisions is currently available only through the direct Gemini API.
Google lists Cloud support as coming soon in the
[launch announcement](https://blog.google/innovation-and-ai/technology/developers-tools/gemini-decisions-api/).
ReqLLM supports it through `ReqLLM.evaluate/4` with the `:google` provider; see
the [Google Decisions guide](google.md#decisions-api). The `:google_vertex`
provider does not advertise evaluation support or fall back to the direct API.

## Provider Options

Passed via `:provider_options` keyword:

### `service_account_json`

- **Type**: String (file path or JSON string) or map
- **Purpose**: Explicit Google Cloud service account JSON credentials
- **Fallback**: `config :req_llm, :google_vertex`
- **Example**: `provider_options: [service_account_json: "/path/to/credentials.json"]`
- **Note**: For normal ADC usage, prefer `GOOGLE_APPLICATION_CREDENTIALS` instead of this option.

### `access_token`

- **Type**: String
- **Purpose**: Use an existing OAuth2 access token generated outside ReqLLM (e.g., via Goth or gcloud)
- **Behavior**: Bypasses the service account JSON flow and internal token management
- **Fallback**: `config :req_llm, :google_vertex`
- **Example**: `provider_options: [access_token: "your-access-token"]`

### `project_id`

- **Type**: String
- **Purpose**: Google Cloud project ID
- **Fallback**: `config :req_llm, :google_vertex`, then `GOOGLE_CLOUD_PROJECT` env var
- **Example**: `provider_options: [project_id: "my-project-123"]`
- **Required**: Yes

### `region`

- **Type**: String
- **Default**: `"global"`
- **Purpose**: GCP region for Vertex AI endpoint
- **Fallback**: `config :req_llm, :google_vertex`, then `GOOGLE_CLOUD_REGION` env var
- **Example**: `provider_options: [region: "us-central1"]`
- **Note**: Use `"global"` for newest models, specific regions for regional deployment
- **Multi-region**: `"us"` or `"eu"` select Agent Platform (fka Vertex AI) multi-region endpoints, served from the `aiplatform.{us,eu}.rep.googleapis.com` (see [AI Platform - locations](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/learn/locations))

### `additional_model_request_fields`

- **Type**: Map
- **Purpose**: Model-specific request fields (e.g., thinking configuration)
- **Example**:
  ```elixir
  provider_options: [
    additional_model_request_fields: %{
      thinking: %{type: "enabled", budget_tokens: 4096}
    }
  ]
  ```

### `labels`

- **Type**: Map of strings to strings
- **Purpose**: Custom metadata labels attached to the request. Used by Google Cloud for billing and reporting — labels are filterable in billing reports and BigQuery exports.
- **Constraints**: Up to 64 labels per request; keys 1–63 chars starting with a lowercase letter; keys and values may only contain lowercase letters, numbers, underscores, and dashes.
- **Availability**: Vertex AI only — the direct Gemini API (`generativelanguage.googleapis.com`) does not support this field.
- **Example**:
  ```elixir
  provider_options: [
    labels: %{
      "team" => "engineering",
      "environment" => "production",
      "use_case" => "contract_analysis"
    }
  ]
  ```
- **Reference**: [Custom metadata labels](https://cloud.google.com/vertex-ai/generative-ai/docs/multimodal/add-labels-to-api-calls)

### Claude-Specific Options

Vertex AI supports the same Claude options as native Anthropic:

#### `anthropic_top_k`

- **Type**: `1..40`
- **Purpose**: Sample from top K options per token
- **Example**: `provider_options: [anthropic_top_k: 20]`

#### `stop_sequences`

- **Type**: List of strings
- **Purpose**: Custom stop sequences
- **Example**: `provider_options: [stop_sequences: ["END", "STOP"]]`

#### `anthropic_metadata`

- **Type**: Map
- **Purpose**: Request metadata for tracking
- **Example**: `provider_options: [anthropic_metadata: %{user_id: "123"}]`

#### `thinking`

- **Type**: Map
- **Purpose**: Enable extended thinking/reasoning
- **Example**: `provider_options: [thinking: %{type: "enabled", budget_tokens: 4096}]`
- **Access**: `ReqLLM.Response.thinking(response)`

#### `anthropic_prompt_cache`

- **Type**: Boolean
- **Purpose**: Enable prompt caching
- **Example**: `provider_options: [anthropic_prompt_cache: true]`

#### `anthropic_prompt_cache_ttl`

- **Type**: String (e.g., `"1h"`)
- **Purpose**: Cache TTL (default ~5min if omitted)
- **Example**: `provider_options: [anthropic_prompt_cache_ttl: "1h"]`

## Supported Models

### Claude 4.5 Family

- **Haiku 4.5**: `google_vertex:claude-haiku-4-5@20251001`
  - Fast, cost-effective
  - Full tool calling and reasoning support

- **Sonnet 4.5**: `google_vertex:claude-sonnet-4-5@20250929`
  - Balanced performance and capability
  - Extended thinking support

- **Opus 4.1**: `google_vertex:claude-opus-4-1@20250805`
  - Highest capability
  - Advanced reasoning

### Claude 4.0 & Earlier

- **Sonnet 4.0**: `google_vertex:claude-sonnet-4@20250514`
- **Opus 4.0**: `google_vertex:claude-opus-4@20250514`
- **Sonnet 3.7**: `google_vertex:claude-3-7-sonnet@20250219`
- **Sonnet 3.5 v2**: `google_vertex:claude-3-5-sonnet@20241022`
- **Haiku 3.5**: `google_vertex:claude-3-5-haiku@20241022`

### Model ID Format

Vertex uses the `@` symbol for versioning:

- Format: `claude-{tier}-{version}@{date}`
- Example: `claude-sonnet-4-5@20250929`

## Wire Format Notes

- **Authentication**: OAuth2 with service account tokens (auto-refreshed)
- **Endpoint**: Model-specific paths under `aiplatform.googleapis.com`
- **API**: Uses Anthropic's raw message format (compatible with native API)
- **Streaming**: Standard Server-Sent Events (SSE)
- **Region routing**: Global endpoint for newest models, regional for specific deployments

All differences handled automatically by ReqLLM.

## Gemini Assistant Prefill

Gemini 3.5 Flash-Lite and Gemini 3.6 or later models cannot end a text or object
request with a non-empty assistant turn. Older models retain prefill support.
This also applies to streaming requests. The local error is `ReqLLM.Error.Invalid.Parameter`.
ReqLLM checks the context before it sends the request. For `stream_text/3`, this
error is inside the streaming error tuple. System messages do not count as
conversation turns. Empty turns do not change the last non-empty turn.

Append a user message to request a response. For a tool call, append the tool
result before you continue the conversation. This validation applies only to
Gemini models on Vertex AI.

## Embeddings

Gemini embedding models (`gemini-embedding-2`, `gemini-embedding-001`) use the
`embedContent` endpoint, and `batchEmbedContents` for a list of inputs, the
same routing as Google's own SDK. Older text models such as `text-embedding-005`
use `predict`. Only `gemini-embedding-2` accepts content parts and inputs made of
several parts; the other models take plain strings.

`gemini-embedding-2` embeds text, images, audio, video and PDFs into one vector
space. Pass media as `ReqLLM.Message.ContentPart` values: bytes are sent inline,
and `gs://` or `https://` URLs as file references. Google needs a media type for
each file reference: when the URL's extension doesn't give one, set the part's
`media_type`. A list nested inside the
input list is one input made of several parts, embedded as a single vector:

```elixir
alias ReqLLM.Message.ContentPart

{:ok, query} =
  ReqLLM.embed("google_vertex:gemini-embedding-2", "task: search result | query: roof damage")

{:ok, [photo, scan]} =
  ReqLLM.embed(
    "google_vertex:gemini-embedding-2",
    [
      ContentPart.image_url("gs://my-bucket/photos/roof.jpg"),
      ["Inspection report", ContentPart.file(pdf, "report.pdf", "application/pdf")]
    ],
    dimensions: 768,
    provider_options: [region: "us"]
  )
```

Embedding options go in `embedContentConfig`:

| Option | Field | Notes |
| --- | --- | --- |
| `dimensions` | `outputDimensionality` | 128–3072 for `gemini-embedding-2`; smaller vectors come back L2-normalized |
| `task_type` | `taskType` | For `gemini-embedding-001`; Google says `gemini-embedding-2` takes task instructions in the text instead |
| `document_ocr` | `documentOcr` | Run OCR on document inputs |
| `audio_track_extraction` | `audioTrackExtraction` | Embed the audio track of video inputs |

Each input shares an 8,192-token window across its parts. Google's
[Gemini Embedding 2 page](https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/gemini/embedding-2)
lists the per-modality limits (images per input, audio and video length, PDF pages).

## Resources

- [Vertex AI Documentation](https://cloud.google.com/vertex-ai/docs)
- [Claude on Vertex AI](https://cloud.google.com/vertex-ai/generative-ai/docs/partner-models/use-claude)
- [Service Account Setup](https://cloud.google.com/iam/docs/service-accounts-create)

### Adaptive Claude reasoning

For Claude models that require adaptive thinking, `reasoning_effort` controls
`output_config.effort`. ReqLLM uses the same effort mapping as the native
Anthropic provider. Missing cloud effort limits are read from the native
Claude metadata; explicit platform limits take precedence. It omits sampling parameters and preserves the requested
`max_tokens` limit.

With `anthropic_structured_output_mode: :json_schema`, the request keeps both
`output_config.effort` and `output_config.format`. The forced-tool output mode
removes thinking and effort because forced tool choice cannot use thinking.

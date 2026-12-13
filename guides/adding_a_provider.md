# Adding a New Provider

## Migrate a V1 provider

Keep ordinary application calls. Replace `attach/3` with `prepare_request/4`
for request setup. Replace `encode_body/1` and `build_body/1` with
`build_body/4`. Replace `decode_response/1` with `decode_response/2`.
The default implementation uses the OpenAI chat format.

```elixir
defmodule MyApp.Provider do
  use ReqLLM.Provider, id: :my_app, default_base_url: "https://provider.example"

  @impl true
  def build_body(operation, model, input, opts) do
    Map.put(super(operation, model, input, opts), "client", "my_app")
  end

  @impl true
  def attach_stream(model, context, opts, pool) do
    with {:ok, request} <- super(model, context, opts, pool) do
      {:ok, %{request | path: "/custom/stream"}}
    end
  end
end
```

Use `ReqLLM.Providers.register!(MyApp.Provider)` at startup. The macro
checks obsolete callbacks at compile time. Registration also checks
manually defined providers. Invalid configuration stops initialization.

Override `attach_stream/4` only for a different Finch stream request.
It must return `{:ok, %Finch.Request{}}` or `{:error, reason}`. A failure
stops the stream. Use `ReqLLM.Test.capture/1` with test credentials to
verify the URL, headers and body. Test the buffered path separately.

## TL;DR

- Implement a provider module under `lib/req_llm/providers/`, use `ReqLLM.Provider` + `ReqLLM.Provider.Defaults`, and only override what the API actually deviates on.
- The `Defaults` provider implementation is OpenAI Compatible.
- Both buffered and streaming requests run through Finch via `ReqLLM.HTTP.Client`, prepared by `prepare_request/4` (`%ReqLLM.HTTP.Request{}`), encoded with `build_body/4`, and decoded with `decode_response/2` (buffered) or `decode_stream_event/2` or `/3` (streaming).
- Add models via `priv/models_local/` when you want shared registry coverage, then add tests using the canonical test layout and record fixtures with `LIVE=true`. For one-off invocation or early development, ReqLLM can also use explicit model specs; see [Model Specs](model-specs.md).

For a provider that uses plain OpenAI Chat Completions with bearer
authentication, LLMDB execution and runtime metadata can enable the shared
catalog adapter. Add a provider module when the API needs other auth, headers,
options, or response handling. See the [Model Specs](model-specs.md) guide.

ReqLLM keeps provider extensions as plain Elixir modules and data.
See the [provider extension manifest decision](provider-extension-decision.md)
for background.

## Overview and Prerequisites

### What it means to add a provider

Adding a provider means implementing a single Elixir module that:

- Translates between canonical types (`Model`, `Context`, `Message`, `ContentPart`, `Tool`) and the provider HTTP API
- Implements the `ReqLLM.Provider` behavior via the DSL and default callbacks
- Provides SSE-to-`StreamChunk` decoding for streaming when applicable

### Required knowledge and setup

You should know:

- Provider's API paths, request/response JSON, auth, and streaming protocol
- `ReqLLM.HTTP.Request`, `ReqLLM.HTTP.Response`, and Finch streaming basics
- ReqLLM canonical types (see [Data Structures](data-structures.md)) and normalization principles ([Core Concepts](core-concepts.md))

### Before coding

- Confirm provider supports needed capabilities (chat, tools, images, streaming)
- Gather API key/env var name and any extra headers or versions
- Start with the OpenAI-compatible defaults if at all possible

## Provider Module Structure

### File location

Create `lib/req_llm/providers/<provider>.ex`

### Declaring a provider

Use `ReqLLM.Provider` to declare:

- `id` (atom) - Provider identifier
- `default_base_url` - Default API endpoint
- `default_env_key` - Fallback environment variable for API key

Declare provider-only options with the `@provider_schema` module attribute.
Model metadata belongs in LLMDB or `priv/models_local/`, not in the provider
macro.

### Implementing the behavior

Required vs optional callbacks:

**Required (buffered and streaming):**
- `prepare_request/4` - Build `%ReqLLM.HTTP.Request{}` for both buffered and `stream: true` requests
- `decode_response/2` - Decode `%ReqLLM.HTTP.Request{}, %ReqLLM.HTTP.Response{}` into canonical responses or errors

**Recommended / Operation-specific:**
- `build_body/4` - Transform context/input and options into the provider payload map
- `decode_stream_event/2` or `/3` - Decode provider SSE events to StreamChunk structs

**Optional:**
- `extract_usage/2` - Extract usage/cost data
- `translate_options/3` - Provider-specific parameter translation
- `normalize_model_id/1` - Handle model ID aliases
- `parse_stream_protocol/2` - Custom streaming protocol handling
- `init_stream_state/1` - Initialize stateful streaming
- `flush_stream_state/2` - Flush accumulated stream state

**Response Assembly (Optional):**
- `ResponseBuilder.build_response/3` - Custom response assembly from StreamChunks

### Using Defaults

Prefer `use ReqLLM.Provider.Defaults` to get robust OpenAI-style defaults and override only when needed.

### Registering Custom Providers

If you are developing a provider outside of the `req_llm` library (e.g., in your own application), you must register it so `req_llm` can discover it.

**Option 1: Config-based registration (recommended)**

Add the module to your `config.exs`:
```elixir
# In config/config.exs
config :req_llm, :custom_providers, [MyApp.Providers.Acme]
```

This tells ReqLLM to automatically load your provider at application startup.

**Option 2: Manual registration in Application.start/2**

```elixir
defmodule MyApp.Application do
  use Application

  def start(_type, _args) do
    ReqLLM.Providers.register(MyApp.Providers.Acme)
    # ... rest of supervision tree
  end
end
```

### Using Custom Provider Models

Custom providers are **not** in the LLMDB catalog, so you cannot use string specs like `"acme:model-name"`. Instead, use map-based model specs:

```elixir
{:ok, model} = ReqLLM.model(%{id: "acme-chat-mini", provider: :acme})
{:ok, response} = ReqLLM.generate_text(model, "Hello!")
```

Or pass the model struct directly:

```elixir
model = LLMDB.Model.new!(%{id: "acme-chat-mini", provider: :acme})
{:ok, response} = ReqLLM.generate_text(model, "Hello!")
```

> **Note**: The `mix mc` (model compatibility) task is for validating models in the LLMDB catalog. It does not apply to custom providers.

> **Version Note**: The `mix mc` alias requires ReqLLM >= 1.1. If you see `** (Mix) The task "mc" could not be found`, use `mix req_llm.model_compat` instead, or upgrade ReqLLM.

## Core Implementation

### Minimal OpenAI-compatible provider

This example shows a provider that reuses defaults and only adds custom headers:

```elixir
defmodule ReqLLM.Providers.Acme do
  @moduledoc "Acme – OpenAI-compatible chat API."

  use ReqLLM.Provider,
    id: :acme,
    default_base_url: "https://api.acme.ai/v1",
    default_env_key: "ACME_API_KEY"

  use ReqLLM.Provider.Defaults

  alias ReqLLM.HTTP.Request

  @provider_schema [
    organization: [type: :string, doc: "Tenant/Org header"]
  ]

  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, input, opts) do
    with {:ok, request} <- super(operation, model_spec, input, opts) do
      provider_opts = opts[:provider_options] || []

      case provider_opts[:organization] do
        nil -> {:ok, request}
        org -> {:ok, Request.put_header(request, "x-acme-organization", org)}
      end
    end
  end
end
```

**What you get for free:**
- Single-stack buffered and streaming HTTP execution through `ReqLLM.HTTP.Client` and Finch
- Bearer auth, JSON body encoding/decoding in OpenAI shape, and SSE chunk decoding
- Usage extraction from response bodies and streams
- Error handling, redirect policy, and retry logic

### Non-OpenAI wire-format provider

This example shows custom encoding/decoding for a provider with a different JSON schema:

```elixir
defmodule ReqLLM.Providers.Zephyr do
  @moduledoc "Zephyr – custom JSON schema, SSE streaming."

  use ReqLLM.Provider,
    id: :zephyr,
    default_base_url: "https://api.zephyr.ai",
    default_env_key: "ZEPHYR_API_KEY"

  use ReqLLM.Provider.Defaults

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse

  @provider_schema [
    version: [type: :string, default: "2024-10-01"],
    tenant: [type: :string]
  ]

  @impl ReqLLM.Provider
  def prepare_request(:chat, model_spec, context, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, normalized_context} <- ReqLLM.Context.normalize(context, opts),
         {:ok, processed_opts} <-
           ReqLLM.Provider.Options.process(
             __MODULE__,
             :chat,
             model,
             Keyword.put(opts, :context, normalized_context)
           ) do
      api_key = ReqLLM.Keys.get!(model, processed_opts)
      stream? = Keyword.get(processed_opts, :stream, false) == true
      provider_opts = Keyword.get(processed_opts, :provider_options, [])
      body = build_body(:chat, model, normalized_context, processed_opts)

      headers =
        [
          {"authorization", "Bearer " <> api_key},
          {"content-type", "application/json"},
          {"x-zephyr-version", provider_opts[:version] || "2024-10-01"}
        ]
        |> maybe_accept_sse(stream?)
        |> maybe_tenant_header(provider_opts[:tenant])

      path = if stream?, do: "/chat:stream", else: "/chat"

      {:ok,
       Request.new(
         method: :post,
         base_url: Keyword.get(processed_opts, :base_url, default_base_url()),
         url: path,
         headers: headers,
         options: %{json: body},
         private: %{
           model: model,
           req_llm_model: model,
           context: normalized_context,
           options: processed_opts,
           provider_mod: __MODULE__
         }
       )}
    end
  end

  @impl ReqLLM.Provider
  def build_body(:chat, model, context, opts) do
    tools = Keyword.get(opts, :tools, [])
    provider_opts = Keyword.get(opts, :provider_options, [])

    messages =
      Enum.map(context.messages, fn m ->
        %{
          role: Atom.to_string(m.role),
          parts: Enum.map(m.content, &encode_part/1)
        }
      end)

    %{
      model: model.id,
      messages: messages,
      stream: Keyword.get(opts, :stream, false) == true
    }
    |> maybe_put(:temperature, opts[:temperature])
    |> maybe_put(:max_output_tokens, opts[:max_tokens])
    |> maybe_put(:tools, encode_tools(tools))
    |> Map.merge(Map.new(provider_opts))
  end

  @impl ReqLLM.Provider
  def decode_response(%Request{} = req, %HTTPResponse{status: 200} = resp) do
    body = ensure_parsed_body(resp.body)

    case decode_chat_response(body, req) do
      {:ok, response} -> {:ok, response}
      {:error, reason} -> {:error, ReqLLM.Error.Parse.exception(reason: inspect(reason))}
    end
  end

  def decode_response(_req, %HTTPResponse{status: status} = resp) do
    {:error,
     ReqLLM.Error.API.Response.exception(
       reason: "Zephyr API error",
       status: status,
       response_body: resp.body
     )}
  end

  @impl ReqLLM.Provider
  def decode_stream_event(%{data: data}, model) do
    case Jason.decode(data) do
      {:ok, %{"type" => "delta", "text" => text}} when is_binary(text) and text != "" ->
        [ReqLLM.StreamChunk.text(text)]
        
      {:ok, %{"type" => "reasoning", "text" => think}} when is_binary(think) and think != "" ->
        [ReqLLM.StreamChunk.thinking(think)]
        
      {:ok, %{"type" => "tool_call", "name" => name, "arguments" => args}} ->
        [ReqLLM.StreamChunk.tool_call(name, Map.new(args))]
        
      {:ok, %{"type" => "usage", "usage" => usage}} ->
        [ReqLLM.StreamChunk.meta(%{usage: normalize_usage(usage), model: model.model})]
        
      {:ok, %{"type" => "done", "finish_reason" => reason}} ->
        [ReqLLM.StreamChunk.meta(%{
          finish_reason: normalize_finish_reason(reason),
          terminal?: true
        })]
        
      _ ->
        []
    end
  end

  @impl ReqLLM.Provider
  def extract_usage(body, _model) when is_map(body) do
    case body do
      %{"usage" => u} -> {:ok, normalize_usage(u)}
      _ -> {:error, :no_usage}
    end
  end

  @impl ReqLLM.Provider
  def translate_options(:chat, _model, opts) do
    {opts
     |> Keyword.rename(:max_tokens, :max_output_tokens)
     |> Keyword.drop([:presence_penalty]),
     []}
  end

  # Helper functions

  defp encode_part(%ReqLLM.Message.ContentPart{type: :text, text: t}), 
    do: %{"type" => "text", "text" => t}
    
  defp encode_part(%ReqLLM.Message.ContentPart{type: :image_url, url: url}), 
    do: %{"type" => "image_url", "url" => url}
    
  defp encode_part(%ReqLLM.Message.ContentPart{type: :image, data: bin, media_type: mt}), 
    do: %{"type" => "image", "data" => Base.encode64(bin), "media_type" => mt}
    
  defp encode_part(%ReqLLM.Message.ContentPart{type: :file, data: bin, media_type: mt, name: name}), 
    do: %{"type" => "file", "name" => name, "data" => Base.encode64(bin), "media_type" => mt}
    
  defp encode_part(%ReqLLM.Message.ContentPart{type: :thinking, text: t}), 
    do: %{"type" => "thinking", "text" => t}
    
  defp encode_part(%ReqLLM.Message.ContentPart{type: :tool_call, name: n, arguments: a}), 
    do: %{"type" => "tool_call", "name" => n, "arguments" => a}
    
  defp encode_part(%ReqLLM.Message.ContentPart{type: :tool_result, name: n, arguments: a}), 
    do: %{"type" => "tool_result", "name" => n, "result" => a}

  defp decode_chat_response(body, req) do
    with %{"message" => %{"role" => role, "content" => content}} <- body,
         {:ok, message} <- to_message(role, content) do
      {:ok,
       %ReqLLM.Response{
         id: body["id"] || "zephyr_" <> Integer.to_string(System.unique_integer([:positive])),
         model: req.private[:model],
         context: req.private[:context] || ReqLLM.Context.new([]),
         message: message,
         usage: normalize_usage(body["usage"] || %{}),
         stream?: false
       }}
    else
      _ -> {:error, :unexpected_body}
    end
  end

  defp maybe_accept_sse(headers, false), do: headers
  defp maybe_accept_sse(headers, true), do: headers ++ [{"accept", "text/event-stream"}]

  defp maybe_tenant_header(headers, nil), do: headers
  defp maybe_tenant_header(headers, t), do: headers ++ [{"x-zephyr-tenant", t}]

  defp to_message(role, parts) do
    content_parts =
      Enum.flat_map(parts, fn
        %{"type" => "text", "text" => t} -> 
          [%ReqLLM.Message.ContentPart{type: :text, text: t}]
          
        %{"type" => "thinking", "text" => t} -> 
          [%ReqLLM.Message.ContentPart{type: :thinking, text: t}]
          
        %{"type" => "tool_call", "name" => n, "arguments" => a} -> 
          [%ReqLLM.Message.ContentPart{type: :tool_call, name: n, arguments: Map.new(a)}]
          
        %{"type" => "tool_result", "name" => n, "result" => r} -> 
          [%ReqLLM.Message.ContentPart{type: :tool_result, name: n, arguments: Map.new(r)}]
          
        _ -> []
      end)

    {:ok, %ReqLLM.Message{role: String.to_existing_atom(role), content: content_parts}}
  end

  defp encode_tools([]), do: nil
  defp encode_tools(tools) do
    Enum.map(tools, &ReqLLM.Tool.to_schema(&1, :openai))
  end

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  defp ensure_parsed_body(body) when is_binary(body), do: Jason.decode!(body)
  defp ensure_parsed_body(body), do: body

  defp normalize_usage(%{"prompt" => i, "completion" => o}), 
    do: %{input_tokens: i, output_tokens: o, total_tokens: (i || 0) + (o || 0)}
    
  defp normalize_usage(%{"input_tokens" => i, "output_tokens" => o, "total_tokens" => t}), 
    do: %{input_tokens: i || 0, output_tokens: o || 0, total_tokens: t || (i || 0) + (o || 0)}
    
  defp normalize_usage(_), 
    do: %{input_tokens: 0, output_tokens: 0, total_tokens: 0}

  defp normalize_finish_reason("stop"), do: :stop
  defp normalize_finish_reason("length"), do: :length
  defp normalize_finish_reason("tool"), do: :tool_calls
  defp normalize_finish_reason(_), do: :error
end
```

## Working with Canonical Data Structures

### Input: Context to Provider JSON

Always convert `ReqLLM.Context` (list of Messages with ContentParts) to provider JSON.

**Message structure:**
- `role` is `:system` | `:user` | `:assistant` | `:tool`
- `content` is a list of `ContentPart`

**ContentPart variants to handle:**
- `text("...")` - Plain text content
- `image_url("...")` - Image from URL
- `image(binary, mime)` - Base64-encoded image
- `file(binary, name, mime)` - File attachment
- `thinking("...")` - Reasoning tokens (for models that expose them)
- `tool_call(name, map)` - Function call request
- `tool_result(tool_call_id_or_name, map)` - Function call result

### Output: Provider JSON to Response

**Non-streaming:**

Decode provider JSON into a single assistant `ReqLLM.Message` with canonical ContentParts and fill `ReqLLM.Response`:

- `Response.message` is the assistant message
- `Response.usage` is normalized when available
- For object generation, preserve `tool_call`/`tool_result` or JSON content so `ReqLLM.Response.object/1` works consistently

**Streaming (SSE):**

Map each provider event into one or more `ReqLLM.StreamChunk`:

- `:content` — Text tokens
- `:thinking` — Reasoning tokens
- `:tool_call` — Function name + arguments (may arrive in fragments)
- `:meta` — Usage deltas, finish_reason, `terminal?: true` on completion

### Normalization principle

**One conversation model, one streaming shape, one response shape:** Never leak provider specifics to callers; normalize at the adapter boundary.

## Model Metadata Integration

### Add local patch

Create `priv/models_local/<provider>.json` to seed/supplement models before syncing:

```json
{
  "provider": { 
    "id": "acme", 
    "name": "Acme AI" 
  },
  "models": [
    {
      "id": "acme-chat-mini",
      "name": "Acme Chat Mini",
      "type": "chat",
      "capabilities": { 
        "stream": true, 
        "tool_call": true, 
        "vision": true 
      },
      "modalities": { 
        "input": ["text","image"], 
        "output": ["text"] 
      },
      "cost": { 
        "input": 0.00015, 
        "output": 0.0006 
      }
    }
  ]
}
```

### Register models

Model metadata is provided by the `llm_db` dependency. For custom providers not yet in `llm_db`, add a local patch file in `priv/models_local/` when you want registry and tooling support. That is not required just to call a model through an explicit `%LLMDB.Model{}` or `ReqLLM.model!/1`.

### Benefits

The registry enables:

- Validation with `mix mc`
- Model lookup by `"acme:acme-chat-mini"`
- Capability gating in tests

## Testing Strategy

ReqLLM uses the canonical test layout:

- `test/req_llm/`: normal unit and mocked tests, mirroring `lib/req_llm/`; provider tests live in `test/req_llm/providers/`.
- `test/integration/`: opt-in integration tests, excluded by default; run with `mix test test/integration/ --include integration`.
- `test/coverage/`: recorded and live provider coverage, excluded by default; replay with `mix test test/coverage/ --include coverage`.
- `test/contracts/`: extension contract tests.
- `test/release/`: release construction tests.
- `test/support/`: shared test code and fixtures.

Run `mix test` to include existing top-level tests and Mix task tests in `test/mix/`.

For provider development, add normal mocked tests and recorded coverage as follows:

### Core package tests (no API calls)

Under `test/req_llm/` for core types/helpers.

### Provider-specific tests (no API calls)

Under `test/req_llm/providers/`, unit-testing your encoding/decoding and options behavior with small bodies.

**Example:**

```elixir
defmodule Providers.AcmeTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers, only: [decoded_request_body: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Message.ContentPart

  test "prepare_request encodes OpenAI-compatible payload and organization header" do
    ctx = ReqLLM.Context.new([ReqLLM.Context.user([ContentPart.text("Hello")])])
    model = %LLMDB.Model{provider: :acme, id: "acme-chat-mini"}

    assert {:ok, %Request{} = req} =
             ReqLLM.Providers.Acme.prepare_request(:chat, model, ctx,
               api_key: "test-key",
               stream: false,
               temperature: 0.0,
               provider_options: [organization: "org-123"]
             )

    assert Request.get_header(req, "x-acme-organization") == "org-123"
    body = decoded_request_body(req)
    assert body["model"] =~ "acme-chat-mini"
    assert is_list(body["messages"])
  end
end
```

### Recorded and live API coverage tests

Under `test/coverage/` using the fixture system for integration against the high-level API.

**Example:**

```elixir
defmodule Coverage.AcmeChatTest do
  use ExUnit.Case, async: false
  use ReqLLM.Test.LiveFixture, provider: :acme

  test "basic text generation" do
    {:ok, response} =
      use_fixture(:provider, "acme-basic", fn ->
        ReqLLM.generate_text("acme:acme-chat-mini", "Say hi", temperature: 0)
      end)

    assert ReqLLM.Response.text(response) =~ "hi"
  end

  test "streaming tokens" do
    {:ok, sr} =
      use_fixture(:provider, "acme-stream", fn ->
        ReqLLM.stream_text("acme:acme-chat-mini", "Count 1..3", temperature: 0)
      end)

    tokens = ReqLLM.StreamResponse.tokens(sr) |> Enum.take(3)
    assert length(tokens) >= 3
  end
end
```

### Recording fixtures

```bash
# Record fixtures during live test runs
LIVE=true mix test --only provider:acme

# Or use model compatibility tool
mix mc "acme:*" --record
```

### Validate coverage

```bash
# Quick validation
mix mc

# Sample models during development
mix mc --sample
```

## Authentication

### Use ReqLLM.Keys

Always use `ReqLLM.Keys` for key retrieval. Never read `System.get_env/1` directly.

```elixir
api_key = ReqLLM.Keys.get!(model, opts)
```

### Configuration

The DSL's `default_env_key` is the fallback env var name. `ReqLLM.Keys` also supports:

- Application config
- Per-call override via `opts[:api_key]`

### Adding authentication

Set authentication headers in `prepare_request/4` or use `ReqLLM.Provider.Defaults` (which already sets Bearer authorization):

```elixir
alias ReqLLM.HTTP.Request

@impl ReqLLM.Provider
def prepare_request(operation, model_spec, input, opts) do
  with {:ok, model} <- ReqLLM.model(model_spec),
       {:ok, request} <- super(operation, model, input, opts) do
    api_key = ReqLLM.Keys.get!(model, opts)

    {:ok,
     request
     |> Request.put_header("authorization", "Bearer #{api_key}")
     |> Request.put_header("content-type", "application/json")}
  end
end
```

## Error Handling

### Use Splode error types

- `ReqLLM.Error.Auth` - Missing/invalid API keys
- `ReqLLM.Error.API.Request` - HTTP request issues
- `ReqLLM.Error.API.Response` - HTTP response errors
- `ReqLLM.Error.Parse` - JSON/body shape issues

### Example

In `decode_response/2`, return `{:ok, response}` for success or `{:error, exception}` for non-200 or malformed payloads:

```elixir
alias ReqLLM.HTTP.Request
alias ReqLLM.HTTP.Response, as: HTTPResponse

@impl ReqLLM.Provider
def decode_response(%Request{} = req, %HTTPResponse{status: 200} = resp) do
  body = ensure_parsed_body(resp.body)

  case decode_chat_response(body, req) do
    {:ok, response} -> {:ok, response}
    {:error, reason} -> {:error, ReqLLM.Error.Parse.exception(reason: inspect(reason))}
  end
end

def decode_response(_req, %HTTPResponse{status: status} = resp) do
  {:error,
   ReqLLM.Error.API.Response.exception(
     reason: "API error",
     status: status,
     response_body: resp.body
   )}
end
```

The pipeline will propagate errors consistently to callers.

## Response Assembly with ResponseBuilder

### Why ResponseBuilder Exists

Different LLM providers have subtle differences in how they represent responses, tool calls, finish reasons, and metadata. Previously, these differences were handled in multiple places (streaming vs non-streaming, provider-specific decoders), leading to behavioral inconsistencies.

The `ResponseBuilder` behaviour centralizes provider-specific Response assembly logic, ensuring that:

1. **Streaming and non-streaming produce identical Response structs**
2. **Provider quirks are handled in one place per provider**
3. **New providers have a clear extension point**

### How It Works

Both streaming and non-streaming paths converge on `ResponseBuilder`:

1. Decode wire format to `[StreamChunk.t()]`
2. Collect metadata (usage, finish_reason, provider-specific)
3. Call the appropriate builder:

```elixir
builder = ResponseBuilder.for_model(model)
{:ok, response} = builder.build_response(chunks, metadata, opts)
```

### Routing Logic

`ResponseBuilder.for_model/1` routes to provider-specific builders. A built-in
provider module states its builder in an internal `resolved_response_builder/1`
function; other models use the wire protocol rules:

- Anthropic models, and Claude models on Vertex → `Anthropic.ResponseBuilder`
- Google and other Vertex models → `Google.ResponseBuilder`
- xAI, MiniMax, and Reflection models → their own builders
- OpenAI Responses API models, Meta models, and Bedrock Mantle Responses
  models → `OpenAI.ResponsesAPI.ResponseBuilder`
- All others → `Provider.Defaults.ResponseBuilder`

### When to Implement a Custom ResponseBuilder

Most providers can use `Provider.Defaults.ResponseBuilder`. Implement a custom builder when:

- **Content block requirements**: Anthropic requires content blocks to never be empty
- **Provider-specific metadata**: OpenAI Responses API needs to propagate `response_id` for stateless multi-turn
- **Finish reason detection**: Google needs to detect `functionCall` to set correct finish_reason
- **Custom tool call handling**: Provider has non-standard tool call representation

### Example: Custom ResponseBuilder

```elixir
defmodule ReqLLM.Providers.Zephyr.ResponseBuilder do
  @moduledoc "Custom ResponseBuilder for Zephyr provider."

  @behaviour ReqLLM.Provider.ResponseBuilder

  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder

  @impl true
  def build_response(chunks, metadata, opts) do
    # Delegate to default builder for standard processing
    with {:ok, response} <- DefaultBuilder.build_response(chunks, metadata, opts) do
      # Apply provider-specific post-processing
      response = apply_zephyr_quirks(response, metadata)
      {:ok, response}
    end
  end

  defp apply_zephyr_quirks(response, metadata) do
    # Example: Zephyr includes session_id in metadata
    case metadata[:session_id] do
      nil -> response
      sid -> %{response | provider_meta: Map.put(response.provider_meta, :session_id, sid)}
    end
  end
end
```

Then register the builder by adding a `resolved_response_builder/1` function to the provider module (for built-in providers) or by pattern matching on your model in your provider's streaming/non-streaming paths.

## Step-by-Step Example

Let's add a fictional provider called "Acme" from start to finish.

### 1. Create provider module

File: `lib/req_llm/providers/acme.ex`

```elixir
defmodule ReqLLM.Providers.Acme do
  @moduledoc "Acme – OpenAI-compatible chat API."

  use ReqLLM.Provider,
    id: :acme,
    default_base_url: "https://api.acme.ai/v1",
    default_env_key: "ACME_API_KEY"

  use ReqLLM.Provider.Defaults

  alias ReqLLM.HTTP.Request

  @provider_schema [
    organization: [type: :string, doc: "Tenant/Org header"]
  ]

  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, input, opts) do
    with {:ok, request} <- super(operation, model_spec, input, opts) do
      provider_opts = opts[:provider_options] || []

      case provider_opts[:organization] do
        nil -> {:ok, request}
        org -> {:ok, Request.put_header(request, "x-acme-organization", org)}
      end
    end
  end
end
```

### 2. Add model metadata

File: `priv/models_local/acme.json`

```json
{
  "provider": { 
    "id": "acme", 
    "name": "Acme AI" 
  },
  "models": [
    {
      "id": "acme-chat-mini",
      "name": "Acme Chat Mini",
      "type": "chat",
      "capabilities": { 
        "stream": true, 
        "tool_call": true, 
        "vision": true 
      },
      "modalities": { 
        "input": ["text","image"], 
        "output": ["text"] 
      },
      "cost": { 
        "input": 0.00015, 
        "output": 0.0006 
      }
    }
  ]
}
```

### 3. Quick smoke test

```bash
export ACME_API_KEY=sk-...
mix req_llm.gen "Hello" --model acme:acme-chat-mini
```

### 4. Provider unit tests

File: `test/req_llm/providers/acme_test.exs`

```elixir
defmodule Providers.AcmeTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.Helpers, only: [decoded_request_body: 1]

  alias ReqLLM.HTTP.Request
  alias ReqLLM.Message.ContentPart

  test "prepare_request encodes OpenAI-compatible payload and organization header" do
    ctx = ReqLLM.Context.new([ReqLLM.Context.user([ContentPart.text("Hello")])])
    model = %LLMDB.Model{provider: :acme, id: "acme-chat-mini"}

    assert {:ok, %Request{} = req} =
             ReqLLM.Providers.Acme.prepare_request(:chat, model, ctx,
               api_key: "test-key",
               stream: false,
               temperature: 0.0,
               provider_options: [organization: "org-123"]
             )

    assert Request.get_header(req, "x-acme-organization") == "org-123"
    body = decoded_request_body(req)
    assert body["model"] =~ "acme-chat-mini"
    assert is_list(body["messages"])
  end
end
```

### 5. Coverage tests with fixtures

File: `test/coverage/acme_chat_test.exs`

```elixir
defmodule Coverage.AcmeChatTest do
  use ExUnit.Case, async: false
  use ReqLLM.Test.LiveFixture, provider: :acme

  test "basic text generation" do
    {:ok, response} =
      use_fixture(:provider, "acme-basic", fn ->
        ReqLLM.generate_text("acme:acme-chat-mini", "Say hi", temperature: 0)
      end)

    assert ReqLLM.Response.text(response) =~ "hi"
  end

  test "streaming tokens" do
    {:ok, sr} =
      use_fixture(:provider, "acme-stream", fn ->
        ReqLLM.stream_text("acme:acme-chat-mini", "Count 1..3", temperature: 0)
      end)

    tokens = ReqLLM.StreamResponse.tokens(sr) |> Enum.take(3)
    assert length(tokens) >= 3
  end
end
```

### 6. Record fixtures

```bash
# Option 1: During test run
LIVE=true mix test --only provider:acme

# Option 2: Using model compat tool
mix mc "acme:*" --record
```

### 7. Validate models

```bash
# Validate Acme models
mix req_llm.model_compat acme

# List all registered providers/models
mix mc --available
```

## Best Practices

### Simplicity-first and normalization

- Prefer using `ReqLLM.Provider.Defaults`. Only override what the provider truly deviates on
- Keep `prepare_request/4` focused on request construction (`%ReqLLM.HTTP.Request{}`) for both buffered and `stream: true` calls, delegating option validation/defaults to `ReqLLM.Provider.Defaults`

### Code style (from AGENTS.md)

- No comments inside function bodies. Use clear naming and module docs
- Prefer pattern matching to conditionals
- Use `{:ok, result}` | `{:error, reason}` tuples for fallible helpers

### Options translation

- Use `translate_options/3` to rename/drop provider-specific params (e.g., `max_tokens` → `max_output_tokens`)

### Tools and multimodal

- Always map tools via `ReqLLM.Tool.to_schema/2`
- Respect `ContentPart` variants for images/files. Base64 encode if the provider requires it

### Streaming

- Handle `stream: true` inside `prepare_request/4` (adding `stream: true` in the payload and `{"accept", "text/event-stream"}` header when needed)
- Decode events to `StreamChunk` in `decode_stream_event/2` or `/3`
- Emit terminal meta chunk with `finish_reason` and usage if provided

### Testing incrementally

- Start with non-streaming happy path, then add streaming and tools
- Record minimal, deterministic fixtures (`temperature: 0`)

## Advanced Topics

### When to consider the advanced path

- Provider uses non-SSE streaming (binary protocol) or chunked JSON requiring stateful accumulation
- Models with unique parameter semantics that demand `translate_options/3` and capability gating
- Complex multimodal tool invocation requiring custom mapping of multi-part tool args/results

### Advanced implementations

- Implement `parse_stream_protocol/2` for custom binary protocols (e.g., AWS Event Stream)
- Implement `init_stream_state/1`, `decode_stream_event/3`, `flush_stream_state/2` to accumulate partial tool_call args or demultiplex multi-channel events
- Implement `normalize_model_id/1` for regional aliases and `translate_options/3` with warning aggregation
- Provide provider-specific usage accounting that merges multi-phase usage deltas

## Callback Reference

### What to implement and when

**prepare_request/4**
- Build `%ReqLLM.HTTP.Request{}` for both buffered and `stream: true` calls
- Defaults cover `:chat`, `:object`, `:embedding`, `:transcription`, and `:speech`

**build_body/4**
- Transform operation, model, input, and options into provider payload map
- Defaults are OpenAI-compatible; override for custom wire formats

**decode_response/2**
- Map `%ReqLLM.HTTP.Request{}, %ReqLLM.HTTP.Response{}` to `{:ok, response}` or `{:error, exception}`
- Defaults map OpenAI-style bodies; override if your shape differs

**decode_stream_event/2 or /3**
- Map provider events to StreamChunk
- Defaults handle OpenAI-compatible deltas

**extract_usage/2**
- Normalize usage tokens/cost if provider deviates from standard usage shape

**translate_options/3**
- Rename/drop options per model or operation

**ResponseBuilder.build_response/3**
- Build final Response struct from accumulated StreamChunks and metadata
- Defaults handle OpenAI-compatible responses; override for provider-specific quirks
- Required parameters: `chunks` (list of StreamChunk), `metadata` (map with usage, finish_reason, etc.), `opts` (keyword list with `:context` and `:model`)

## Summary

Adding a provider to ReqLLM involves:

1. Creating a provider module with the DSL and behavior implementation
2. Implementing encoding/decoding for the provider's wire format
3. Optionally implementing a custom `ResponseBuilder` for provider-specific response assembly
4. Adding model metadata and syncing the registry
5. Writing tests at all three tiers (core, provider, coverage)
6. Recording fixtures for validation

By following these guidelines and leveraging the defaults, you can add robust, well-tested provider support that maintains ReqLLM's normalization principles across all AI interactions.

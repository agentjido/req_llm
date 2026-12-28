# ReqLLM

[![Hex.pm](https://img.shields.io/hexpm/v/req_llm.svg)](https://hex.pm/packages/req_llm)
[![Hex Docs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/req_llm/)
[![CI](https://github.com/agentjido/req_llm/actions/workflows/ci.yml/badge.svg)](https://github.com/agentjido/req_llm/actions/workflows/ci.yml)
[![License](https://img.shields.io/hexpm/l/req_llm.svg)](https://github.com/agentjido/req_llm/blob/main/LICENSE)
[![Ecosystem](https://img.shields.io/badge/ecosystem-jido.run-0ea5e9.svg)](https://jido.run/ecosystem)
[![Discord](https://img.shields.io/badge/discord-join-5865F2.svg?logo=discord&logoColor=white)](https://jido.run/discord)

ReqLLM is a client library for Elixir applications that call large language
model (LLM) APIs. Every provider has its own request format, authentication,
streaming protocol and usage report. ReqLLM puts Anthropic, OpenAI, Google,
Ollama and other providers behind one set of functions built on Req and Finch,
so the same call works across providers that support the operation.

ReqLLM handles single model calls and does not need Jido. It has no Jido
dependency, and Jido's AI packages use it as their LLM client. Model metadata
such as pricing, context limits and capabilities comes from the
[LLMDB](https://hex.pm/packages/llm_db) catalog, which ReqLLM installs as a
dependency.

[Documentation](https://hexdocs.pm/req_llm/1.33.0/ReqLLM.html) · [Jido ecosystem](https://jido.run/ecosystem)

## Why ReqLLM?

Calling one provider with plain Req is easy. Calling several means writing a
request encoder, authentication, a streaming parser and a usage mapper for
each, then keeping them current. Provider SDK wrappers cover one provider each
and return different structs. ReqLLM does that per-provider work once:

- **One call shape and response struct,** with usage and estimated cost when
  pricing is known ([Quick start](#quick-start), [local model](#call-a-local-or-uncatalogued-model)).
- **Streaming with usage and finish reason** ([example](#stream-text-as-it-arrives)).
- **Schema-validated structured data** ([example](#generate-validated-structured-data)).
- **Tool calls your code controls** ([example](#call-tools-and-continue-the-conversation)).
- **Images, video and evaluation** through the same model specs and keys
  ([images](#generate-an-image), [video](#generate-a-video),
  [evaluation](#evaluate-a-decision-with-an-evaluation-model)).

## Requirements

- Elixir 1.15 or later.
- Credentials for the provider you call. The quick start uses Anthropic and
  reads the key from the `ANTHROPIC_API_KEY` environment variable. Local
  runtimes such as Ollama need no key.

## Installation

Add `req_llm` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:req_llm, "~> 1.33"}
  ]
end
```

Then run `mix deps.get`.

## Quick start

This example sends one text request to Anthropic's `claude-haiku-4-5` model.
**It is a paid API call** that is billed to your Anthropic account.

Set your key in the shell, replacing the placeholder with your Anthropic API
key, and start IEx in your project:

```bash
export ANTHROPIC_API_KEY="replace-with-your-anthropic-api-key"
iex -S mix
```

Run this in IEx:

```elixir
{:ok, response} =
  ReqLLM.generate_text("anthropic:claude-haiku-4-5", "In one sentence, what is the BEAM?")

ReqLLM.Response.text(response)
#=> "The BEAM is the virtual machine that runs Erlang and Elixir."

response.usage.total_tokens
#=> 31
```

The wording and token counts change from call to call. `ReqLLM.Response.text/1`
returns a string. `response.usage` is a map that also contains `input_tokens`,
`output_tokens` and an estimated `total_cost` in USD. If `ANTHROPIC_API_KEY` is
not set, the call raises `ReqLLM.Error.Invalid.Parameter` and the message names
the missing variable.

## How requests work

Every call follows the same path:

```text
model spec + context + options
        |
        v
ReqLLM.model/1 resolves the spec (LLMDB metadata or your full spec)
        |
        v
dedicated provider module, or the shared catalog gateway
        |  encodes the body, adds auth, sends the request
        v
ReqLLM.Response (buffered) or ReqLLM.StreamResponse (streaming)
```

- **Model spec:** a `"provider:model"` string, a `{provider, opts}` tuple, an
  `%LLMDB.Model{}` struct, a plain map, or a router struct that picks a model
  per request. See [Model Specs](https://hexdocs.pm/req_llm/1.33.0/model-specs.html).
- **Context:** a prompt string or a `ReqLLM.Context` of system, user,
  assistant and tool messages. Tools are passed with the `:tools` option.
- **Buffered or streaming:** `generate_*` functions wait for the whole
  response. `stream_text/3` returns a `ReqLLM.StreamResponse` whose tokens
  arrive as they are produced, over Finch.
- **Normalized result:** text, tool calls, finish reason and usage use the
  same structs for every provider. Failures are usually `ReqLLM.Error`
  exceptions.

ReqLLM owns one model interaction: it resolves the model, translates options,
performs one request or stream, and normalizes the result. Your application
or a host such as Jido owns everything across interactions: whether a tool
runs, approvals, appending results and calling the model again, loop limits,
cross-call retries, memory and durable workflows. The
[compatibility policy](https://hexdocs.pm/req_llm/1.33.0/compatibility.html#reqllm-and-jido-ownership)
lists the exact boundary.

## Providers and model support

ReqLLM gets model metadata from LLMDB and sends each request through one of
two integration paths:

- **Dedicated provider module:** a registered ReqLLM module owns the
  provider's authentication, routes, wire format and special behavior.
  `ReqLLM.Providers.list/0` returns the registered providers.
- **Shared catalog gateway:** the provider has no ReqLLM module. LLMDB supplies
  an execution contract (base URL, route, wire protocol, bearer
  authentication) and `ReqLLM.Providers.CatalogGateway` sends the request
  through its shared OpenAI Chat Completions, Cohere-compatible rerank or
  decision evaluation adapter. A dedicated module always takes priority when
  one is registered. A full model spec with such a contract can use this path
  before the model is in the catalog
  ([Model Specs](https://hexdocs.pm/req_llm/1.33.0/model-specs.html#openai-chat-completions-providers-without-a-reqllm-module)).

Representative providers in 1.33.0, grouped by what changes for you:

| Group | Provider IDs | What differs |
| --- | --- | --- |
| Hosted APIs | `anthropic`, `openai`, `google`, `groq`, `mistral`, `xai`, `deepseek` | One API key per provider, read from that provider's environment variable. |
| Gateways | `openrouter`, `zenmux`; catalog gateway: `llmapi`, `albert` | One key reaches many upstream models. Support depends on the gateway's contract. |
| Local runtimes | `ollama`, `lmstudio`, `vllm` | Dedicated modules. Model IDs come from your server, so they need no catalog entry. No key by default. |
| Cloud with extra auth | `amazon_bedrock`, `google_vertex`, `azure` | Cloud credentials. Azure needs a `base_url` for your resource. |

Two cloud providers use optional dependencies that ReqLLM does not install for
you. Without them, ReqLLM raises an error that names the package to add.

| Provider | Add to `deps` | Needed for |
| --- | --- | --- |
| `amazon_bedrock` | `{:ex_aws_auth, "~> 1.6"}` | AWS Signature V4 signing for IAM credentials, STS and batch jobs. Bedrock API keys do not need it. |
| `google_vertex` | `{:goth, "~> 1.4"}` | Application Default Credentials, refresh tokens, workload identity and the metadata server. Service-account JWT signing does not need it. |

Catalog presence, request routing and verified support are separate facts:

- **Catalog presence:** LLMDB lists the model with its pricing, limits and
  capabilities. A model can be listed before ReqLLM has verified it.
- **Request routing:** ReqLLM can build a request for the model through a
  dedicated module or a catalog gateway contract.
- **Verified support:** recorded fixtures prove a tier (First-class,
  Best-effort, Experimental or Unsupported) for one exact model and
  operation. Evidence older than the 90-day freshness window counts as
  missing.

[Model Support Evidence](https://hexdocs.pm/req_llm/1.33.0/model-support.html)
is the dated 1.33.0 snapshot of those tiers, and `mix req_llm.model_support`
inspects current evidence. Provider guides, such as
[Amazon Bedrock](https://hexdocs.pm/req_llm/1.33.0/amazon_bedrock.html) and
[Google Vertex AI](https://hexdocs.pm/req_llm/1.33.0/google_vertex.html),
cover authentication and provider options.

To add a provider, choose the path from the API's behavior. Write a dedicated
module, implementing `ReqLLM.Provider`, when the API needs special
authentication, headers, routes, options or encoding, or when a local runtime
needs local model IDs or optional auth. Use the catalog gateway when the API is
plain OpenAI Chat Completions with bearer auth and LLMDB has a complete
execution contract. See
[Adding a Provider](https://hexdocs.pm/req_llm/1.33.0/adding_a_provider.html).

## Examples

Run each example in `iex -S mix` inside a project that has ReqLLM installed.
Each one names its credentials, cost and side effects first. The `#=>` lines
show the shape of each result. Model output, token counts and IDs change from
call to call.

### Stream text as it arrives

Needs `ANTHROPIC_API_KEY`. **Paid API call.** Prints tokens to the terminal as
they arrive.

```elixir
{:ok, stream} =
  ReqLLM.stream_text("anthropic:claude-haiku-4-5", "Write a haiku about the BEAM.")

stream
|> ReqLLM.StreamResponse.tokens()
|> Stream.each(&IO.write/1)
|> Stream.run()

usage = ReqLLM.StreamResponse.usage(stream)
usage.output_tokens
#=> 18

ReqLLM.StreamResponse.finish_reason(stream)
#=> :stop
```

The stream can be consumed once. `usage/1` and `finish_reason/1` wait for the
metadata that arrives with the last chunk, so they also work from another
process while tokens are still flowing. `ReqLLM.StreamResponse.text/1`
collects the whole text instead. See `ReqLLM.StreamResponse` for the other
access patterns.

### Generate validated structured data

Needs `ANTHROPIC_API_KEY`. **Two paid API calls.**

```elixir
schema = [
  name: [type: :string, required: true],
  age: [type: :pos_integer, required: true]
]

{:ok, response} =
  ReqLLM.generate_object("anthropic:claude-haiku-4-5", "Invent a fictional person.", schema)

ReqLLM.Response.object(response)
#=> %{"age" => 25, "name" => "Mara Quinn"}

output = ReqLLM.Output.array(name: [type: :string, required: true])

{:ok, response} =
  ReqLLM.generate_text("anthropic:claude-haiku-4-5", "Name three Elixir web libraries.",
    output: output
  )

ReqLLM.Response.output(response, output)
#=> [%{"name" => "Phoenix"}, %{"name" => "Plug"}, %{"name" => "Bandit"}]
```

`generate_object/4` returns a map with string keys that passed the schema.
`ReqLLM.Output` descriptors (`object`, `array`, `choice`, `json`) add the same
kind of contract to `generate_text/3` and `stream_text/3`.
`ReqLLM.Response.output_result/2` returns the validity flag, the raw text and
any repairs. See `ReqLLM.Output` and
[Getting Started](https://hexdocs.pm/req_llm/1.33.0/getting-started-1.html#structured-data).

### Call tools and continue the conversation

Needs `ANTHROPIC_API_KEY`. **Two paid API calls.** The tool here returns a
fixed string, so it has no other side effects.

```elixir
weather =
  ReqLLM.tool(
    name: "get_weather",
    description: "Get the current weather for a city",
    parameter_schema: [city: [type: :string, required: true]],
    callback: fn %{city: city} -> {:ok, "18 C and clear in #{city}"} end
  )

model = "anthropic:claude-haiku-4-5"
context = ReqLLM.Context.new([ReqLLM.Context.user("What's the weather in Lisbon?")])
{:ok, response} = ReqLLM.generate_text(model, context, tools: [weather])

[call] = ReqLLM.Response.tool_calls(response)
args = ReqLLM.ToolCall.args_map(call)
#=> %{"city" => "Lisbon"}

# Your code decides whether the tool runs.
{:ok, result} = ReqLLM.Tool.execute(weather, args)
results = [ReqLLM.Context.tool_result(call.id, call.function.name, result)]
{:ok, context} = ReqLLM.Context.append_tool_exchange(context, response, results)

{:ok, final} = ReqLLM.generate_text(model, context, tools: [weather])
ReqLLM.Response.text(final)
#=> "The weather in Lisbon is currently 18°C and clear."
```

The first response has `finish_reason: :tool_calls`. ReqLLM decodes the
call but never runs the tool or calls the model again on its own.
See [Core Concepts](https://hexdocs.pm/req_llm/1.33.0/core-concepts.html#4-tool-calls)
and `ReqLLM.Context`.

### Call a local or uncatalogued model

Free and offline from any hosted provider. Needs [Ollama](https://ollama.com)
running on `localhost:11434` and the model pulled with
`ollama pull qwen2.5:0.5b` (about 400 MB). No API key.

```elixir
model = ReqLLM.model!(%{provider: :ollama, id: "qwen2.5:0.5b"})

{:ok, response} = ReqLLM.generate_text(model, "Reply with one word: hello")

ReqLLM.Response.text(response)
#=> "hello"

response.usage.total_tokens
#=> 37

response.usage.pricing
#=> %{status: :unknown}
```

The reply and token count vary between runs; a small model may answer with
more than one word. A full model spec is a map with at least `provider` and `id`. It skips the
catalog lookup, so it works for local models and for hosted models released
after your LLMDB version. Without catalog pricing the cost is `:unknown`
instead of a guess. The `"ollama:qwen2.5:0.5b"` string also works but logs an
unverified-model warning. For an OpenAI-compatible server, use
`%{provider: :openai, id: "my-model", base_url: "http://localhost:8000/v1"}`.
See [Ollama](https://hexdocs.pm/req_llm/1.33.0/ollama.html) and
[Model Specs](https://hexdocs.pm/req_llm/1.33.0/model-specs.html#full-model-specification-path).

### Generate an image

Needs `OPENAI_API_KEY`. **Paid API call.** Writes `red_square.png` to the
current directory.

```elixir
{:ok, response} =
  ReqLLM.generate_image("openai:gpt-image-1.5", "A flat red square on a white background")

bytes = ReqLLM.Response.image_data(response)
File.write!("red_square.png", bytes)

response.usage.image_usage
#=> %{generated: %{count: 1, size_class: "1024x1024:medium"}}
```

`ReqLLM.stream_image/3` streams preview frames for OpenAI and Azure GPT Image
models. Google image models take the image count from the prompt rather than
an `:n` option. See
[Image Generation](https://hexdocs.pm/req_llm/1.33.0/image-generation-2.html).

### Generate a video

Needs `MINIMAX_API_KEY`. **Paid API calls.** Video generation is asynchronous:
`generate_video/3` submits a task, and `wait_video/3` polls every 10 seconds
for up to 10 minutes by default.

```elixir
{:ok, task} =
  ReqLLM.generate_video(
    "minimax:MiniMax-H3",
    [prompt: "A paper boat drifting down a rainy street"],
    duration: 5,
    resolution: "2K",
    ratio: "16:9"
  )

{:ok, done} = ReqLLM.wait_video("minimax:MiniMax-H3", task.task_id)
done.status
#=> :succeeded

# done.url is the video download URL
```

Hailuo models use MiniMax's V1 API, which returns a `file_id` instead of a URL.
This version also reads `cat.jpg` from the current directory and sends it as
the first frame:

```elixir
model = "minimax:MiniMax-Hailuo-2.3"
image = File.read!("cat.jpg")

{:ok, task} =
  ReqLLM.generate_video(
    model,
    [prompt: "The cat turns its head", first_frame_image: {:upload, image, "image/jpeg"}],
    duration: 6,
    resolution: "768P"
  )

{:ok, done} = ReqLLM.wait_video(model, task.task_id)
{:ok, file} = ReqLLM.retrieve_video_file(model, done.file_id)
# file.url is a time-limited HTTPS download URL
```

Use `{:upload, binary, media_type}` or `{:file, path}` for private images
instead of a public URL. For `MiniMax-H3`, ReqLLM uploads the file to MiniMax
and references it as `mm_file://<file_id>`. For Hailuo models, it sends the
image inline as a base64 data URL. See
`ReqLLM.Video` for `query_video/3`, `upload_file/3` and the content keys.

### Evaluate a decision with an evaluation model

Needs `TYPESAFE_API_KEY`. **Paid API call.** Evaluation models answer named
questions about a text, JSON or context state. They do not need to support
chat. Listing them needs no key and makes no request.

```elixir
ReqLLM.evaluation_models()
#=> ["azure:microsoft-decision-1", "google:gemini-decision-1", "openai:gpt-6-luna",
#=>  "openrouter:typesafe/jev-1.13", "openrouter:~typesafe/jev-latest",
#=>  "typesafe:jev-1.13.0", "typesafe:jev-latest", "typesafe:jev-preview"]

questions = %{
  department: %{
    type: :choice,
    instructions: "Which team should handle this?",
    criteria: %{billing: "Billing and refunds", support: "Other requests"}
  },
  urgent: %{type: :boolean, instructions: "Is this urgent?"}
}

{:ok, result} = ReqLLM.evaluate("typesafe:jev-latest", %{message: "Refund me today"}, questions)
result.object["department"]["choice"]
#=> "billing"

# result.object["urgent"]["probability"] is a float from 0.0 to 1.0
```

Answers use string keys. Choice and score answers can include
`probabilities` and confidence, and `:score` questions take an ordered
`criteria` list. `result.provider_meta.raw_response` keeps the full provider
response, including TypeSafe's `noul` value. The same call works through
OpenRouter with `OPENROUTER_API_KEY`: the moving ID
`openrouter:~typesafe/jev-latest` keeps its leading `~` in the request. With
`OPENAI_API_KEY`, `openai:gpt-6-luna` uses the OpenAI Decisions API. It accepts
`ReqLLM.Context` states with images and
`provider_options: [openai: [safety_identifier: "tenant-123"]]`, returns
refusals as `%{"type" => "refusal"}`, and leaves cost unknown when compute
units have no known tariff. A model that is not in the list needs a full model
spec with evaluation capability and execution metadata. Catalog models without
evaluation support, and gateways without an adapter, return an error before
any HTTP request. Use `generate_object/4`, not an evaluation model, to have a
text model generate JSON. Evaluation models do not generate text or stream.
See [OpenRouter](https://hexdocs.pm/req_llm/1.33.0/openrouter.html),
[OpenAI](https://hexdocs.pm/req_llm/1.33.0/openai.html) and
[Ollama](https://hexdocs.pm/req_llm/1.33.0/ollama.html#local-decision-models)
for each provider's contract.

### Choose models in application code

Needs `OPENAI_API_KEY` and `ANTHROPIC_API_KEY`. **Paid API call** to whichever
model the router picks.

```elixir
defmodule MyApp.ModelRouter do
  @behaviour ReqLLM.Router

  defstruct fast_model: "openai:gpt-4o-mini",
            deep_model: "anthropic:claude-sonnet-4-5"

  @impl true
  def resolve(router, %ReqLLM.Router.Request{routing_context: routing_context}) do
    case routing_context do
      %{mode: :deep} -> ReqLLM.model(router.deep_model)
      _other -> ReqLLM.model(router.fast_model)
    end
  end
end

{:ok, response} =
  ReqLLM.generate_text(%MyApp.ModelRouter{}, "Compare GenServer and Agent.",
    routing_context: %{mode: :deep}
  )

response.model
#=> "claude-sonnet-4-5-20250929"
```

A router is any struct whose module implements `resolve/2` and returns
`{:ok, %LLMDB.Model{}}`. The request has two fields: `context`, the normalized
conversation and tools, and `routing_context`, which ReqLLM passes through
unchanged. ReqLLM adds nothing else, such as the operation, streaming state,
output schema, options or credentials. Put anything the router needs into
`routing_context`. ReqLLM has no built-in selection policy, so the callback can
use local rules, an evaluation model or another service. See `ReqLLM.Router`.

### Customize the Req request

Needs `ANTHROPIC_API_KEY`. **Paid API call.** For non-streaming calls you can
build the provider's `Req.Request`, change it, and send it yourself. This is
the same path `generate_text/3` uses.

```elixir
{:ok, model} = ReqLLM.model("anthropic:claude-haiku-4-5")
{:ok, provider} = ReqLLM.provider(model.provider)
{:ok, request} = provider.prepare_request(:chat, model, "Hello!", temperature: 0.2)

request = Req.Request.put_header(request, "x-request-id", "my-request-id")
request = Req.Request.put_header(request, "x-source", "my-app")

{:ok, %Req.Response{status: 200, body: response}} = Req.request(request)
ReqLLM.Response.text(response)
#=> "Hello! How can I help you today?"
```

The response body is already a `ReqLLM.Response`, because the provider's Req
steps encode the body, add authentication, retry and decode. Add your own Req
steps or middleware the same way. Streaming does not use this path; it goes
through `stream_text/3` and Finch. See `ReqLLM.Provider`.

## Configuration essentials

- **API keys:** ReqLLM checks the per-request `api_key:` option, keys stored
  with `ReqLLM.put_key/2`, application config such as `anthropic_api_key:`,
  then environment variables such as `ANTHROPIC_API_KEY` and `.env` files.
- **`.env` files:** loaded from the current directory under Mix (`mix run`,
  `mix test`, `iex -S mix`) and skipped in releases unless you set
  `load_dotenv: true`. `load_dotenv: false` turns loading off everywhere.
- **Cost:** `response.usage` holds token counts and an estimated USD cost from
  pricing metadata. When usage or the tariff is incomplete, as for local or
  uncatalogued models, `usage.pricing.status` is `:unknown` and the cost
  fields are absent. `response.usage` can be `nil` when the provider reports
  no usage. Costs are estimates, not invoices
  ([Usage and Billing](https://hexdocs.pm/req_llm/1.33.0/usage-and-billing.html),
  [Pricing Policy](https://hexdocs.pm/req_llm/1.33.0/pricing-policy.html)).
- **Telemetry:** every request, including streams, emits
  `[:req_llm, :request, :start | :stop | :exception]`, reasoning events and
  `[:req_llm, :token_usage]`, sharing a `request_id`.
  `ReqLLM.OpenTelemetry.attach/2` adds OpenTelemetry GenAI spans
  ([Telemetry](https://hexdocs.pm/req_llm/1.33.0/telemetry.html)).
- **Transport:** one HTTP/1-only Finch pool per origin with 8 connections by
  default. Streams hold a connection until they finish. A full `:finch`
  config with your own `pools` replaces the pool settings, and one call can
  pass `pool_timeout:` or `finch_name:`.

This `config/runtime.exs` turns off `.env` loading and sizes the pool for
about 32 concurrent requests per provider:

```elixir
import Config

config :req_llm,
  load_dotenv: false,
  stream_pool_size: 32,
  stream_pool_timeout: 300_000
```

The [Configuration](https://hexdocs.pm/req_llm/1.33.0/configuration.html) guide
lists every option, including timeouts and round-robin pool selection.

### HTTP/2 Configuration (Advanced)

**Avoid mixed HTTP/1 and HTTP/2 pools for large prompts.** Because of
[Finch issue #265](https://github.com/sneako/finch/issues/265), mixed ALPN
pools can fail when a request body is larger than 64 KB, and ReqLLM raises an
error that links here. Keep the default `stream_pool_protocols: [:http1]`, or
set `stream_pool_protocols: [:http2]` only when every provider you call
supports HTTP/2.

## When to use something else

ReqLLM makes one model call or stream at a time. It does not run tools on its
own, loop through multiple steps, keep memory or manage workflows. Your
application or a framework built on ReqLLM does that work.

- Use ReqLLM directly when your own code decides what happens between model
  calls.
- Use [Jido](https://hex.pm/packages/jido) for agents that run tools and
  multi-step workflows. Jido calls models through ReqLLM. Use the
  [`langchain`](https://hex.pm/packages/langchain) package if you prefer a
  LangChain-style chain API.
- Use plain [Req](https://hex.pm/packages/req) when you call one provider, need
  none of the normalized structs, and want no catalog dependency.

## Documentation

Start here:

- [Getting Started](https://hexdocs.pm/req_llm/1.33.0/getting-started-1.html):
  first calls, structured data, usage and model specs.
- [`ReqLLM` module](https://hexdocs.pm/req_llm/1.33.0/ReqLLM.html): every
  public function and its options.
- [Core Concepts](https://hexdocs.pm/req_llm/1.33.0/core-concepts.html) and
  [Data Structures](https://hexdocs.pm/req_llm/1.33.0/data-structures.html):
  the architecture and the canonical structs.

Run in production:

- [Configuration](https://hexdocs.pm/req_llm/1.33.0/configuration.html): keys,
  `.env` loading, timeouts and connection pools.
- [Telemetry](https://hexdocs.pm/req_llm/1.33.0/telemetry.html) and
  [Usage and Billing](https://hexdocs.pm/req_llm/1.33.0/usage-and-billing.html):
  events, spans, tokens and cost.
- [Model Support Evidence](https://hexdocs.pm/req_llm/1.33.0/model-support.html):
  verified tiers for each model and operation.

Extend and test:

- [Model Specs](https://hexdocs.pm/req_llm/1.33.0/model-specs.html): every
  model spec form and how ReqLLM resolves it.
- [Adding a Provider](https://hexdocs.pm/req_llm/1.33.0/adding_a_provider.html)
  and [Fixture Testing](https://hexdocs.pm/req_llm/1.33.0/fixture-testing.html):
  provider modules and recorded fixtures.

## Versions and support

- The current release line is 1.x, and the latest release is 1.33.0. Install
  it with `{:req_llm, "~> 1.33"}`.
- ReqLLM follows Semantic Versioning. The
  [compatibility policy](https://hexdocs.pm/req_llm/1.33.0/compatibility.html)
  explains which APIs are stable, experimental or deprecated.
- `mix.exs` requires Elixir `~> 1.15`. CI tests Elixir 1.18 on OTP 27 and 28,
  Elixir 1.19 on OTP 28, and Elixir 1.20 on OTP 29.
- Security fixes ship in the latest release only, and no backport policy is
  published for other fixes. See the
  [changelog](https://hexdocs.pm/req_llm/1.33.0/changelog.html) for releases.
- Report vulnerabilities privately as described in
  [SECURITY.md](https://github.com/agentjido/req_llm/blob/main/SECURITY.md).
  [Published advisories](https://github.com/agentjido/req_llm/security/advisories)
  list affected and fixed versions. For example, 1.29.0 fixed
  [GHSA-6vww-5m28-f26v](https://github.com/agentjido/req_llm/security/advisories/GHSA-6vww-5m28-f26v),
  missing TLS verification for some WebSocket sessions in 1.9.0 through 1.28.0.

## Community and contributing

- Ask questions and talk about building AI tools in Elixir in
  [The Swarm: Elixir AI Collective](https://jido.run/discord) on Discord.
- Report bugs and provider changes in
  [GitHub issues](https://github.com/agentjido/req_llm/issues).
- Read [CONTRIBUTING.md](https://github.com/agentjido/req_llm/blob/main/CONTRIBUTING.md)
  before opening a pull request. Changes to provider behavior need a focused
  regression test, as described in the
  [Fixture Testing guide](https://hexdocs.pm/req_llm/1.33.0/fixture-testing.html).

## License

Copyright 2026 Mike Hostetler. ReqLLM is released under the
[Apache License 2.0](https://github.com/agentjido/req_llm/blob/main/LICENSE).

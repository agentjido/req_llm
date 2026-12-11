# ReqLLM Usage Rules

ReqLLM provides two API layers for AI interactions: high-level convenience functions and low-level `ReqLLM.HTTP` client control over Finch.

## High-Level API

### Text Generation

```elixir
# Simple text generation
ReqLLM.generate_text!("anthropic:claude-haiku-4-5", "Hello world")
#=> "Hello! How can I assist you today?"

# With full response metadata
{:ok, response} = ReqLLM.generate_text("openai:gpt-4", "Hello", temperature: 0.7)
response.usage
#=> %{
#     input_tokens: 8,
#     output_tokens: 12,
#     total_tokens: 20,
#     input_cost: 0.00024,
#     output_cost: 0.00036,
#     total_cost: 0.0006,
#     cost: %{tokens: 0.0006, tools: 0.0, images: 0.0, total: 0.0006}
#   }
```

### Streaming

```elixir
# Returns StreamResponse struct
{:ok, response} = ReqLLM.stream_text("anthropic:claude-haiku-4-5", "Write a story")
response.stream
|> Stream.each(&IO.write(&1.text))
|> Stream.run()
```

### Structured Objects

```elixir
schema = [name: [type: :string, required: true], age: [type: :pos_integer]]
person = ReqLLM.generate_object!("openai:gpt-4", "Generate a person", schema)
#=> %{name: "John Doe", age: 30}
```

### Tools

```elixir
weather_tool = ReqLLM.tool(
  name: "get_weather",
  description: "Get current weather for a location",
  parameter_schema: [location: [type: :string, required: true]],
  callback: {WeatherAPI, :fetch_weather}
)

ReqLLM.generate_text("openai:gpt-4", "What's the weather in Paris?", tools: [weather_tool])
```

### Context & Messages

```elixir
context = ReqLLM.Context.new([
  ReqLLM.Context.system("You are a helpful coding assistant"),
  ReqLLM.Context.user("Explain recursion in Elixir")
])

{:ok, response} = ReqLLM.generate_text("anthropic:claude-haiku-4-5", context)
```

### Model Specifications

```elixir
# String format
ReqLLM.generate_text("anthropic:claude-haiku-4-5", "Hello")

# Tuple format with options
ReqLLM.generate_text({:anthropic, "claude-3-sonnet-20240229", temperature: 0.7}, "Hello")

# Model struct
model = ReqLLM.model!(%{provider: :anthropic, id: "claude-3-sonnet-20240229"})
ReqLLM.generate_text(model, "Hello", max_tokens: 100)
```

### Key Management

```elixir
# Keys loaded from .env under Mix when optional {:dotenvy, "~> 1.2"} is installed
# ANTHROPIC_API_KEY=sk-ant-...
# OPENAI_API_KEY=sk-...

# Optional: Store in application config
ReqLLM.put_key(:anthropic_api_key, "sk-ant-...")
ReqLLM.get_key(:openai_api_key)

# Per-request override
ReqLLM.generate_text("openai:gpt-4", "Hello", api_key: "sk-...")
```

## Low-Level API

### Non-Streaming Requests

Direct HTTP request control via `ReqLLM.HTTP.Request`, `ReqLLM.HTTP.Client`, `ReqLLM.HTTP.Response`, and `decode_response/2`:

```elixir
# Low-level HTTP request execution
with {:ok, model} <- ReqLLM.model("anthropic:claude-haiku-4-5"),
     {:ok, provider_module} <- ReqLLM.provider(model.provider),
     {:ok, %ReqLLM.HTTP.Request{} = request} <-
       provider_module.prepare_request(:chat, model, "Hello!", temperature: 0.7),
     {:ok, %ReqLLM.HTTP.Response{status: 200} = http_response} <-
       ReqLLM.HTTP.Client.request(request),
     {:ok, response} <- provider_module.decode_response(request, http_response) do
  {:ok, response}
end

# Custom headers and :http_options
{:ok, model} = ReqLLM.model("anthropic:claude-haiku-4-5")
{:ok, provider_module} = ReqLLM.provider(model.provider)

{:ok, request} =
  provider_module.prepare_request(:chat, model, "Hello!",
    http_options: [receive_timeout: 60_000]
  )

custom_request =
  request
  |> ReqLLM.HTTP.Request.put_header("x-request-id", "my-id")
  |> ReqLLM.HTTP.Request.put_header("x-source", "my-app")

{:ok, http_response} = ReqLLM.HTTP.Client.request(custom_request)
{:ok, response} = provider_module.decode_response(custom_request, http_response)
```

For full request telemetry (`[:req_llm, :request, ...]`, `[:req_llm, :reasoning, ...]`, and `[:req_llm, :token_usage]`), usage/cost calculation, and deadline tracking on low-level requests, execute planned requests through `ReqLLM.Runtime` or use the high-level APIs.

### Streaming Requests

Streaming and buffered requests share the unified `prepare_request/4` pipeline over Finch (`ReqLLM.HTTP.Client.stream/4` and `ReqLLM.Streaming.start_stream/4`). Attach to ReqLLM's native telemetry events for unified observability across both buffered and streaming requests.

```elixir
# High-level streaming API (recommended)
{:ok, response} = ReqLLM.stream_text("anthropic:claude-haiku-4-5", "Hello")
response.stream |> Stream.each(&IO.write(&1.text)) |> Stream.run()

# Low-level streaming (for advanced use cases)
{:ok, model} = ReqLLM.model("anthropic:claude-haiku-4-5")
{:ok, provider_module} = ReqLLM.provider(model.provider)
context = ReqLLM.Context.new("Hello!")

{:ok, stream_response} =
  ReqLLM.Streaming.start_stream(
    provider_module,
    model,
    context,
    receive_timeout: 60_000
  )

stream_response.stream
|> Stream.each(&IO.write(&1.text))
|> Stream.run()
```

## Error Handling

```elixir
case ReqLLM.generate_text("anthropic:claude-haiku-4-5", "Hello") do
  {:ok, response} -> response.text
  {:error, %ReqLLM.Error.API.RateLimit{retry_after: seconds}} -> 
    :timer.sleep(seconds * 1000)
  {:error, %ReqLLM.Error.API.Authentication{}} -> 
    {:error, :auth_failed}
  {:error, error} -> 
    {:error, :unknown}
end
```

## Essential Options

- `:temperature` - Randomness (0.0-2.0)
- `:max_tokens` - Response length limit
- `:tools` - Function calling definitions
- `:system_prompt` - System message
- `:provider_options` - Provider-specific parameters
- `:http_options` - Finch transport options, custom headers, hooks, and retry settings
- `:api_key` - Override stored key

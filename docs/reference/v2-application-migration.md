---
title: Migrate an application from ReqLLM 1.x to 2.0
status: proposal
last-reviewed: 2026-12-11
---

# Migrate an application from ReqLLM 1.x to 2.0

**Target outcome.** An application that uses the main API with default HTTP
settings should need only a dependency update. A coding agent should be able
to make routine changes in one pass. It should flag changes that require a
decision about application behavior.

This guide compares V1.32.0 (`d1acc6d2`) and V1 main (`cfae953f`) with the
V2 candidate (`bf13684f`). The examples use the candidate API. The
[recommendations](#decisions-for-reqllm-maintainers) are proposals.

## Copy this prompt into your coding agent

Give the agent this document or its path. Run the prompt in the application
repository. Use a V2 release or checkout that is available to the application.

```text
Upgrade this Elixir application to ReqLLM 2.0 using the attached migration guide.
Inspect mix.exs, mix.lock, config, lib, tests, support code and scripts, including
aliases, imports, captures and shared options. Make the smallest changes that
preserve behavior. Keep existing models, prompts, tool IDs, metadata, validation
and error handling. Update only relevant dependencies. Check HTTP mocks before
running tests. Never let a mock fall through to the network. Run only offline
checks. Do not call providers, expose secrets, commit or push. For any change
without an equivalent, leave that part unchanged and report the file, line and
decision needed. Summarize edits, test results and remaining migration risks.
```

## Start with the dependency

| Before in `mix.exs` | After in `mix.exs` | When to change it |
| --- | --- | --- |
| `{:req_llm, "~> 1.32"}` | `{:req_llm, "~> 2.0"}` | When 2.0 is available from Hex |
| ReqLLM supplies Dotenvy | Add `{:dotenvy, "~> 1.2"}` | The application relies on ReqLLM to load `.env` |
| ReqLLM supplies WebSockex | Add `{:websockex, "~> 0.5.1"}` | The application uses WebSocket streaming or Realtime |
| ReqLLM supplies Req | Declare `{:req, "~> 0.7"}` directly if compatible | Other application code still uses Req and has no direct dependency |

Keep an existing path or Git source when testing a candidate. Keep existing
compatible direct dependencies. Check the lockfile for unrelated upgrades.
HTTP and SSE streaming do not require WebSockex.

**Leave working calls alone.** Both V1 baselines expose 87 function and arity
pairs on `ReqLLM`. V2 keeps 83. The four removed pairs are the deprecated
text and object streaming bang functions. Keep `generate_text!`,
`generate_object!` and `stream_image!`. Keep model strings, tuples, model
structs, explicit maps, flat or namespaced `provider_options`, and the default
output validation policy. Do not add `output_validation: :strict` during migration.

## Change HTTP options and test code together

### Ordinary HTTP options

**Before**

```elixir
ReqLLM.generate_text(model, prompt,
  req_http_options: [headers: [{"x-team", "search"}], receive_timeout: 60_000]
)
```

**After**

```elixir
ReqLLM.generate_text(model, prompt,
  http_options: [headers: [{"x-team", "search"}], receive_timeout: 60_000]
)
```

V2 rejects `:req_http_options` on the normal generation path. Check shared
option builders, other operations and config files. Change only options passed
to ReqLLM. Keep the timeout units and header values. Check the resulting request.
If both keys exist, resolve precedence before merging them. Check custom Req
steps, retry functions, adapters and proxy settings individually.

### Buffered tests

**Before** an application uses a registered Req.Test stub.

```elixir
Req.Test.stub(MyApp.LLMStub, fn conn -> Req.Test.json(conn, fixture) end)
opts = [req_http_options: [plug: {Req.Test, MyApp.LLMStub}]]
```

**After** the test supplies a function that returns the same provider JSON.
Here, `fixture` is the decoded provider response map.

```elixir
owner = self()

adapter = fn request ->
  send(owner, {:mock_called, request.method})

  {:ok,
   ReqLLM.HTTP.Response.new(
     status: 200,
     headers: [{"content-type", "application/json"}],
     body: Jason.encode!(fixture)
   )}
end

opts = [http_options: [adapter: adapter]]
```

Use `opts` in the original buffered call. Keep any other options. In ExUnit,
add `assert_receive {:mock_called, :post}` after a POST call. Retain the existing
response assertions. Port request checks from the Plug connection to
`ReqLLM.HTTP.Request`. Use a dummy credential and block external network access
during the test.

**Do not rename the outer key and leave `:plug` inside it.** The candidate can
accept that option and dispatch through Finch when no adapter is present.
`ReqLLM.HTTP.Test` is in the repository's test support files. The Hex package
does not include it.

Streaming adapters have a different interface. A function receives
`request, state, emit`. A module implements `stream(request, arg, state, emit)`.
Preserve the original status, headers, ordered chunks and terminal errors.
If the test uses a streaming Plug or a stateful Req.Test expectation, review it
separately before running it. A buffered response cannot test stream behavior.

## Replace deprecated functions

### Keys, tool calls and Meta

Keep all arguments, including optional arguments. Apply these changes to
captures and pipelines too. Resolve aliases before editing.

| V1 | V2 |
| --- | --- |
| `ReqLLM.Keys.fetch(provider, opts)` | `ReqLLM.Keys.get(provider, opts)` |
| `ReqLLM.Keys.fetch!(provider, opts)` | `ReqLLM.Keys.get!(provider, opts)` |
| `ReqLLM.ToolCall.builtin_flag?(call)` | `ReqLLM.ToolCall.flagged_builtin?(call)` |
| `ReqLLM.Providers.Meta.format_request(ctx, opts)` | `ReqLLM.Providers.Meta.Llama.format_request(ctx, opts)` |
| `Meta.format_llama_prompt(messages)` | `Meta.Llama.format_llama_prompt(messages)` |
| `Meta.parse_response(body, opts)` | `Meta.Llama.parse_response(body, opts)` |
| `Meta.extract_usage(body)` | `Meta.Llama.extract_usage(body)` |
| `Meta.parse_stop_reason(reason)` | `Meta.Llama.parse_stop_reason(reason)` |

Here `Meta` means `ReqLLM.Providers.Meta`. Keep other calls on the original module.

### Assistant messages

These examples use `alias ReqLLM.Context`. Each line in the first block
corresponds to one expression in the second block.

**Before**

```elixir
Context.assistant_with_tools(calls, text)
Context.assistant_tool_call(name, input, id: id, meta: meta)
Context.assistant_tool_calls(entries, meta)
```

**After**

```elixir
Context.assistant(text || "", tool_calls: calls)

Context.assistant("", tool_calls: [{name, input, id: id}], metadata: meta)

Context.assistant("",
  tool_calls: Enum.map(entries, fn entry -> {entry.name, entry.input, id: entry.id} end),
  metadata: meta
)
```

Use `""` for omitted text and `%{}` for omitted metadata. When the old call
omits the ID, use `{name, input}`. Keep the order of calls. Check that each
tool result still refers to its original call ID.

### Streaming

**Before** these V1.32 functions warn and return `:ok`. They do not send a
request. The same rule applies to the functions on `ReqLLM.Generation`.

```elixir
ReqLLM.stream_text!(model, prompt, opts)
ReqLLM.stream_object!(model, prompt, schema, opts)
```

**After** use the following alternatives only when the application intends to
start a request. Confirm that intent before activating a dormant call. Keep a
deliberate no-op as `:ok` if the arguments have no required side effects.

```elixir
with {:ok, stream} <- ReqLLM.stream_text(model, prompt, opts) do
  stream |> ReqLLM.StreamResponse.tokens() |> Enum.each(&IO.write/1)
end
```

```elixir
with {:ok, stream} <- ReqLLM.stream_object(model, prompt, schema, opts),
     {:ok, response} <- ReqLLM.StreamResponse.to_response(stream) do
  {:ok, ReqLLM.Response.object(response)}
end
```

The first example prints text. The second returns the final object or an error.
Use the application's existing output handler. Consume each stream once.
For incremental object handling, preserve the chunk processing logic.

## Check changes that need application knowledge

### Response and context helpers

Check the input type first. A V1 `%ReqLLM.Response{}` with a stream field
differs from a `%ReqLLM.StreamResponse{}`. Changing the module name alone
can cause a function clause error.

| V1 call | V2 candidate action |
| --- | --- |
| `Response.text_stream(response)` | If the producer now returns a StreamResponse, use `StreamResponse.tokens(stream)`. For a legacy response, preserve the empty-stream case and project content chunks. |
| `Response.object_stream(response)` | Preserve the lazy filter below if the caller expects individual tool arguments. |
| `Response.join_stream(response)` | For a StreamResponse, use `StreamResponse.to_response(stream)`. For an already buffered response, retain `{:ok, response}`. |
| `Response.Stream.join(chunks, response)` | Review the original merge of response fields, usage, metadata and errors. No direct equivalent. |
| `Response.decode_object_stream(raw, model, schema)` | V1.32 ignored the schema. Use `Response.decode_response(raw, model)` for the same delegation. Check provider decoding with a fixture. |
| `Response.decode_object(raw, model, schema)` | Retain extraction of the `structured_output` tool call, schema validation and the original error results. Decoding alone omits validation. |
| `Context.wrap(ctx, model)` | Pass `ctx` directly only if the provider has no custom `wrap_context/1`. Review custom wrappers. |
| `ReqLLM.ParamTransform.apply(opts, steps)` | No direct replacement. Preserve transformed options, rule order and warning order. |

For example, replace `Response.object_stream(response)` on a legacy response
with this expression if the caller must retain the V1 result.

```elixir
if response.stream? and not is_nil(response.stream) do
  response.stream
  |> Stream.filter(&(&1.type == :tool_call))
  |> Stream.filter(&(&1.name == "structured_output"))
  |> Stream.map(& &1.arguments)
else
  []
end
```

### Telemetry, configuration and tooling

- V1 reported `transport: :req` for buffered HTTP. V2 reports `:finch` for
  both buffered and streamed HTTP. For buffered request events, replace
  `%{transport: :req}` with `%{mode: :sync, transport: transport}` and guard
  with `when transport in [:req, :finch]` during a mixed rollout.
  Streamed request events have `mode: :stream`.
  Test both paths to prevent double counting. Check `ReqLLM.plan/3` matches too.
- Keep existing `:stream_pool_size`, `:stream_pool_count` and
  `:stream_pool_protocols` settings. V2 accepts them. The corresponding
  `:http_pool_*` settings take precedence.
- V1 supported `schema_cache_eviction_strategy: ReqLLM.Schema.EvictionStrategy.LRU`.
  V2 uses size and entry limits and clears the cache. The default entry limit
  is 512. There is no equivalent LRU setting. Review the workload before
  removing an explicit strategy or its implementation.
- Run `mix req_llm.migration_audit` on V1.32 before the upgrade if available.
  It misses changes introduced by the Finch migration. V2 removes this task
  and `ReqLLM.Migration`. Check CI for billing, model compatibility, model
  support, provider drift and Livebook tasks. V2 keeps those in the maintainer
  checkout only. Preserve CI coverage when replacing a task.

### Custom providers

Keep this work separate from routine application edits. Check the defaults
from `use ReqLLM.Provider` before adding overrides.

| V1 provider code | V2 candidate contract |
| --- | --- |
| `prepare_request/4` returns `{:ok, %Req.Request{}}` | Return `{:ok, %ReqLLM.HTTP.Request{}}` for both paths. Check `opts[:stream]`. |
| `attach/3`, `encode_body/1`, `attach_stream/4` | Move request setup into preparation. Preserve authentication, headers and stream settings. |
| `build_body(request)` | `build_body(operation, model, input, opts)` |
| `decode_response({req, resp})` returns `{req, resp}` on success | `decode_response(req, resp)` returns `{:ok, decoded}` or `{:error, exception}` |
| `Defaults.default_decode_response({req, resp})` | `Defaults.default_decode_response(req, resp)` with the new HTTP structs |

Review direct calls to provider defaults, response builders, `Provider.Options`,
`ReqLLM.Step.*` and `Streaming.Retry`. The experimental Cloudflare Workers AI
`Clairic.extract/3,4` module is absent. Flag it for an explicit product decision.
Do not substitute a different model. Check a custom provider with recorded
buffered success, HTTP error, streamed success and interrupted stream cases.

## Verify the application

1. Record the existing offline test results on V1. Check that the mocks intercept
   requests before running either version. Disable live provider cases.
2. Resolve the selected dependency and review `mix.lock`. Run the project's
   compile and format checks. Run the affected offline tests, then the offline suite.
3. Compare returned values and errors against the same fixtures. Check tool
   IDs, object validation, chunk order, usage and terminal errors. Confirm that
   the test adapter received each expected request.
4. Search again for old calls and configuration. Report unresolved sites by
   file and line. Distinguish a skipped check from a passing check.

## Decisions for ReqLLM maintainers

**Keep the Finch migration and the removals of deprecated aliases.** Reverse
changes that force applications to reproduce library logic or can silently
change execution. These recommendations apply to a future candidate.

| Priority | Decision | Acceptance check |
| --- | --- | --- |
| P0 | Reject unsupported `:plug` before dispatch. Ship a small public test adapter or document both adapter interfaces with working fixtures. | A packaged consumer intercepts buffered and streamed requests. An invalid mock fails before any network access. |
| P0 | Accept `:req_http_options` as a temporary alias for supported options. Normalize once before validation. Reject conflicting values and unsupported Req hooks with a specific error. | Unchanged V1 header, timeout and pool examples work. No Req dependency is needed. |
| P1 | Restore the six Response helpers, `Context.wrap/2` and `ParamTransform.apply/2` for a transition period. Deprecate them with tested replacements. | V1 fixtures retain empty streams, lazy results, validation errors, wrapper output and warnings. |
| P1 | Keep the new provider behavior. Publish a V1 provider and its V2 port side by side. Restore transport-independent option helpers where callers would otherwise copy their logic. | A custom provider passes the same fixture tests on both versions. |
| P1 | Keep Dotenvy and WebSockex optional. Give a clear diagnostic when explicitly requested features lack a dependency. Warn on the removed cache strategy. | A clean consumer can identify the missing dependency or obsolete key without a live call. |
| P1 | Keep accurate Finch telemetry. Document how to identify buffered calls. Update the V1 audit or provide a standalone source check with the same rules as this guide. | A sample app with each breaking pattern produces actionable file and line findings. |
| P2 | Keep deprecated streaming, Context, Keys, ToolCall and Meta aliases removed. Keep the maintainer tasks outside the runtime package. | Run the prompt against example V1 applications. Routine changes compile and pass offline. Ambiguous cases are reported. |

## Evidence

- [V1.32 deprecation ledger](https://github.com/agentjido/req_llm/blob/v1.32.0/priv/deprecations.json),
  [V1 response helpers](https://github.com/agentjido/req_llm/blob/v1.32.0/lib/req_llm/response.ex)
  and [V1 context helpers](https://github.com/agentjido/req_llm/blob/v1.32.0/lib/req_llm/context.ex).
- [V2 dependencies and package contents](../../mix.exs),
  [option validation](../../lib/req_llm/provider/options.ex),
  [HTTP dispatch](../../lib/req_llm/http/client.ex) and
  [repository test adapter](../../test/support/http_stub.ex).
- [Stream projections](../../lib/req_llm/stream_response.ex),
  [provider callbacks](../../lib/req_llm/provider.ex),
  [configuration](../../guides/configuration.md) and
  [V2 contract coverage](v2-compatibility-matrix/README.md).

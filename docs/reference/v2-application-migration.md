---
title: Migrate an application from ReqLLM 1.x to 2.0
status: candidate
last-reviewed: 2026-12-13
---

# Migrate an application from ReqLLM 1.x to 2.0

**Target outcome.** An application that uses the main API with default HTTP
settings should need only a dependency update. A coding agent should be able
to make routine changes in one pass. It should flag changes that require a
decision about application behavior.

The [application contract](../../test/contracts/v1_application_api.txt) covers
399 non-deprecated V1.32.0 function signatures in 31 modules. This includes
all 83 non-deprecated top-level signatures. V2 removes the four deprecated
streaming bang signatures. Check provider extensions separately.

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

Both calls are valid. The V1 name emits a warning.

```elixir
opts = [headers: [{"x-team", "search"}], receive_timeout: 60_000]
ReqLLM.generate_text(model, prompt, req_http_options: opts)
```

For new code, use the V2 name.

```elixir
ReqLLM.generate_text(model, prompt, http_options: opts)
```

Pass one key per call. Both names accept the same keyword list or map with
atom keys. Both use the same headers, timeout settings, retry policies, hooks
and adapters. Rename the outer key to stop the warning. Do not use the alias
to run V1 middleware. Replace `:plug`, request steps, response steps and
error steps before dispatch. Use `:receive_timeout` or `:total_timeout` for
the applicable limit.

### Buffered tests

**Before** an application uses a registered Req.Test stub.

```elixir
Req.Test.stub(MyApp.LLMStub, fn conn -> Req.Test.json(conn, fixture) end)
opts = [req_http_options: [plug: {Req.Test, MyApp.LLMStub}]]
```

**After** the test supplies a function that returns the same provider JSON.
Here, `fixture` is the decoded provider response map.

```elixir
adapter =
  ReqLLM.Test.response(
    status: 200,
    headers: [{"content-type", "application/json"}],
    body: Jason.encode!(fixture)
  )
  |> ReqLLM.Test.capture()

opts = [api_key: "offline", http_options: [adapter: adapter]]
{:ok, response} = ReqLLM.generate_text(model, prompt, opts)
assert_receive {:req_llm_request, %ReqLLM.HTTP.Request{method: :post}}
```

Keep the original response and request checks. Use dummy credentials.
Captured requests include headers and prompts. V2 rejects `:plug` under
either option name. The package includes `ReqLLM.Test`. The repository
also has a private `ReqLLM.HTTP.Test` module for its own suite.

### Streaming and retries

```elixir
adapter = ReqLLM.Test.stream(raw_sse_chunks) |> ReqLLM.Test.capture()
opts = [api_key: "offline", http_options: [adapter: adapter]]
{:ok, stream} = ReqLLM.stream_text(model, prompt, opts)
assert ReqLLM.StreamResponse.text(stream) == expected_text
assert_receive {:req_llm_request, request}
assert Jason.decode!(request.body)["stream"]
```

Use raw binary chunks in wire order. Add `{:error, :closed}` after a chunk
to check a partial stream. Use `ReqLLM.Test.error(reason)` for a buffered
failure. Use `ReqLLM.Test.sequence([first, second])` for retries with the
same adapter type. Each attempt consumes one entry. An extra attempt raises.
Keep the adapter local to the test. Check the number of attempts.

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

Keep these calls in V1 applications. The V2 candidate supports them.

| Existing call | Behavior to verify |
| --- | --- |
| `Response.text_stream/1`, `Response.object_stream/1` | The enumerable stays lazy. A buffered response yields an empty list. |
| `Response.join_stream/1`, `Response.Stream.join/2` | The result retains identity, merges usage and reports stream failures. |
| `Response.decode_object/3` | The function extracts structured tool arguments and validates the schema. |
| `Response.decode_object_stream/3` | As in V1, the function delegates decoding and ignores the schema. |
| `Context.wrap/2` | An optional provider wrapper can replace the context. |
| `ParamTransform.apply/2` | Transformations and warnings retain V1 order. |

These stream helpers accept a `ReqLLM.Response`. Keep the separate
`ReqLLM.StreamResponse` API for values returned by `stream_text` and
`stream_object`. A Google structured stream can now return one synthetic
output when both the provider and transport signal completion. V1 could
return the same output twice.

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
- V2 accepts the V1 FIFO, LRU and custom schema eviction strategies for
  the byte limit. The separate entry limit still resets the cache at the
  next insertion. See [cache settings](../../guides/configuration.md#json-schema-validator-cache).
- Run [the migration audit](../../guides/v2-migration-audit.md) on either
  version. It uses the V1.32.0 ledger. Test transport changes separately.
  V2 includes the compatibility modules and Mix tasks. Billing and some
  other tasks still require repository files or test support.
- Applications can implement `ReqLLM.Telemetry.RequestSource` for their own
  types. The V2 package has no implementation for a Req request.

### Custom providers

Keep this work separate from routine application edits. Check the defaults
from `use ReqLLM.Provider` before adding overrides.

| V1 provider code | V2 candidate contract |
| --- | --- |
| `prepare_request/4` returns `{:ok, %Req.Request{}}` | Return `{:ok, %ReqLLM.HTTP.Request{}}` for both paths. Check `opts[:stream]`. |
| `attach/3`, `encode_body/1` | Move request setup into preparation. Preserve authentication, headers and stream settings. |
| `build_body(request)` | `build_body(operation, model, input, opts)` |
| `decode_response({req, resp})` returns `{req, resp}` on success | `decode_response(req, resp)` returns `{:ok, decoded}` or `{:error, exception}` |
| `Defaults.default_decode_response({req, resp})` | `Defaults.default_decode_response(req, resp)` with the new HTTP structs |

The compiler rejects obsolete overrides when you use `ReqLLM.Provider`.
Registration checks manually defined providers. An invalid configured
provider stops initialization. Correct the reported signature.

An explicit `attach_stream/4` controls the Finch stream. Return
`{:ok, %Finch.Request{}}` or `{:error, reason}`. You can use `super`
to get the default request. Check the final URL, headers and body with
an adapter. Replace direct calls to `ReqLLM.Step.*` with the V2 mechanisms
in the [provider migration plan](../plans/v2-provider-migration.md).
See the [extension example](../../guides/adding_a_provider.md#migrate-a-v1-provider).
The Finch retry helper and experimental `CloudflareWorkersAI.Clairic.extract/3,4`
are available. For Clairic tests, use `:http_options` with a Finch adapter.

Check a custom provider with recorded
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

## Maintainer checks

Run the [offline comparison](../../scripts/compat/README.md) on the candidate.
Keep application tests for custom provider callbacks, mock interception,
telemetry, billing and configured features. The function list covers names
and arities. It cannot establish runtime equivalence.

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

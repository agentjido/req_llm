---
name: reqllm-provider
description: Decide what a new model, operation or provider needs in ReqLLM and plan offline tests for it. Use when asked to add or support a model, provider, endpoint or operation.
---

# ReqLLM provider decision

Find the smallest supported path for a model, operation or provider, and an offline test plan that proves it. Shared model facts belong in [LLMDB](https://github.com/agentjido/llmdb), not here.

Not for: "Why does the Gemini replay fail?" Use `reqllm-fixtures`. "Does this refactor keep 1.x behavior?" Use `reqllm-compatibility`.

## Decide

1. **Collect facts.** Provider ID, model ID, operation, endpoint, auth scheme, request format and streaming needs. Check the locked catalog (`ReqLLM.model/1`, `mix mc --available`), registered modules in `lib/req_llm/providers/` and dispatch in `lib/req_llm/request_plan.ex` and `lib/req_llm/providers/catalog_gateway.ex`. Mark each behavior as evidenced (test or fixture) or assumed.
2. **Pick the route, cheapest first.**
   - No repository change: an [explicit model spec](../../../guides/model-specs.md) for a one-off call, or an existing provider that already handles it. Test current behavior before changing anything.
   - Catalog gateway: an unregistered provider whose model declares `execution.text` with `openai_chat_compatible` and `openai_chat`, plus bearer auth (see "OpenAI Chat Completions providers without a ReqLLM module" in the model specs guide). No gateway contract rules this route out.
   - Provider module: custom auth, endpoint, options, encoding, stream decoding, usage or errors. Use `ReqLLM.Provider.Defaults` and override only those callbacks ([extension decision](../../../guides/provider-extension-decision.md), [adding a provider](../../../guides/adding_a_provider.md)).
3. **Check rejections first.** `catalog_only: true` models and `supported: false` operations are rejected before any request (#1364). Say which error you expect before testing.
4. **Keep priority.** A registered provider module wins over catalog execution metadata. A successful registered fallback says nothing about catalog correctness; test them separately ([prefix resolution](../../../test/req_llm/model_prefix_resolution_test.exs), [gateway](../../../test/req_llm/catalog_gateway_test.exs)).
5. **Return** the route, source and test paths, unresolved operations and any separate LLMDB or fixture work. Do not register unsupported operations, call a live service or record fixtures here.

## Test offline

- Use fake keys and local responses. Assert the request path, `Authorization` header and decoded result.
- Streaming goes through Finch, so a `Req.Test` stub does not prove it. Assert on the request built by `attach_stream/4`, as the gateway stream tests do.
- Cover one error or streaming case and keep the [provider extension contract](../../../test/contracts/provider_extension_contract_test.exs) green for third-party providers.

```bash
mix test test/req_llm/catalog_gateway_test.exs test/req_llm/model_prefix_resolution_test.exs
.agents/verify --quick
mix test --only "contract:provider_extension"
.agents/summarize
```

## Example

Prompt: "Support `friendli:wire-model` for chat and streaming, and add a Friendli transcription endpoint."

Decision:

| Operation | Route | Evidence |
| --- | --- | --- |
| chat | Catalog gateway; the model declares `openai_chat` and bearer auth | Gateway test with fake key: path `/v1/custom/chat/completions`, `Bearer request-key`, decoded text |
| stream | Same gateway via `attach_stream/4` | Built Finch request checked; no `Req.Test` claim |
| object | Rejected: no `execution.object` | Expected error asserted before any request |
| transcription | Needs a provider callback | Unresolved; LLMDB metadata change filed separately |

Result: no new module for chat and stream, 1 focused test file, LLMDB follow-up for transcription, `verify --quick` passed at the run's SHA.

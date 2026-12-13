---
title: Wrapper platform compatibility matrix
status: current
last-reviewed: 2026-12-09
---

# Wrapper platform compatibility matrix

## Purpose

This page records what each wrapper platform selects today. A wrapper
platform has a hosting identity and a wire identity. The hosting identity
tells who serves the request. The wire identity tells which protocol the body
uses. V2 will put both identities in one internal value. The tests on this
page must pass before and after that change.

## Evidence

- Test file: `test/contracts/wrapper_platform_contract_test.exs`.
- Tag: `contract: :provider_extension`. The tests pin provider callback
  outputs, option precedence, and routing. The [compatibility policy](../../../guides/compatibility.md) lists these
  items under "Provider extensions".
- Run: `mix test test/contracts/wrapper_platform_contract_test.exs`.
- The tests are offline. They use fake keys and inline `%LLMDB.Model{}`
  values. They do not use catalog data.
- The Amazon Bedrock rows use a Bedrock API key. They do not need the
  optional `ex_aws_auth` dependency.

## Facts that each row pins

Each row in the table has three tests:

1. Buffered request from `prepare_request(:chat, ...)`: HTTP method, full URL,
   authentication header name and scheme, other required headers, and the
   body keys that identify the wire protocol.
2. Streaming request from `attach_stream/4`: method, full URL, `accept`
   header, authentication header, stream marker in the body, and the same
   body keys.
3. Response builder from `ReqLLM.Provider.ResponseBuilder.for_model/1`, and
   the request plan facts. `RequestPlan.build/3` returns an error for all
   wrapper platforms: "request planning does not define an execution surface".
   `RequestPlan.from_resolved/5` and `RequestPlan.from_stream/4` give
   `surface: :provider`, `api_module` equal to the provider module, and
   `transport: :req` or `:finch`.

## Matrix

| Platform | Wire protocol | Representative model | Facts pinned | Protecting test | Pre-existing or new |
| --- | --- | --- | --- | --- | --- |
| Azure | OpenAI Chat | `gpt-4o`, deployment `contract-deploy` | `/openai/deployments/{deployment}/chat/completions?api-version=2025-04-01-preview`; `api-key` header; body `messages` without `model`; stream `stream_options.include_usage`; Defaults builder; plan | "Azure OpenAI Chat" rows | New. Related: `test/req_llm/providers/azure/provider_routing_test.exs`, `provider_authentication_test.exs`, `provider_streaming_test.exs` |
| Azure | OpenAI Responses | `gpt-5` with `extra.wire.protocol: "openai_responses"` | `/openai/responses?api-version=...`; `api-key`; body `input` and `model`; Responses builder; plan | "Azure OpenAI Responses" rows | New |
| Azure (Foundry) | Anthropic Messages | `claude-sonnet-4-5` | `/anthropic/v1/messages`; `x-api-key`; `anthropic-version: 2023-06-01`; body `messages`, `max_tokens`, `model`; Defaults builder; plan | "Azure Anthropic Messages on Foundry" rows | New. Related: `test/req_llm/providers/azure/provider_streaming_test.exs` |
| Google Vertex | Gemini | `gemini-2.5-flash`, region `us-east5` | `:generateContent` and `:streamGenerateContent` with no query; `authorization: Bearer` added by the `gcp_vertex_auth` request step; body `contents`, no `stream` key; Google builder; plan | "Google Vertex Gemini" rows | New. Related: `test/req_llm/providers/google_vertex_config_test.exs`, `google_vertex_gemini_test.exs` |
| Google Vertex | Anthropic Messages | `claude-sonnet-4-5@20250929` | `publishers/anthropic/...:rawPredict` and `:streamRawPredict`; Bearer; body `anthropic_version`, no `model`; Anthropic builder; plan | "Google Vertex Anthropic" rows | New |
| Google Vertex | OpenAI Chat (MaaS) | `meta/llama-3.3-70b-instruct-maas`, `extra.family: "llama-3.3"` | `endpoints/openapi/chat/completions` for both paths; Bearer; body `messages`, `model`; Google builder; plan | "Google Vertex OpenAI-compatible MaaS" rows | New. Related: `test/req_llm/providers/google_vertex_openai_compat_test.exs` |
| Amazon Bedrock | Anthropic on InvokeModel | `anthropic.claude-haiku-4-5-20251001-v1:0` | `/model/{id}/invoke` and `/invoke-with-response-stream`; `accept: application/vnd.amazon.eventstream`; Bearer API key; body `anthropic_version`, no `model`, no `stream`; Defaults builder; plan | "Amazon Bedrock Anthropic on InvokeModel" rows | New. Related: `test/req_llm/providers/amazon_bedrock/request_routing_test.exs`, `streaming_test.exs` |
| Amazon Bedrock | Bedrock Converse | `mistral.mistral-large-2402-v1:0` | `/model/{id}/converse` and `/converse-stream`; event-stream accept; content blocks `[%{"text" => ...}]`; Defaults builder; plan | "Amazon Bedrock Converse" rows | New. Related: `test/req_llm/providers/amazon_bedrock/converse_test.exs` |
| Amazon Bedrock | Meta formatter on InvokeModel | `meta.llama3-1-8b-instruct-v1:0` | `/model/{id}/invoke`; body `prompt`, no `messages`; Defaults builder; plan | "Amazon Bedrock Meta formatter on InvokeModel" rows | New. Related: `test/req_llm/providers/amazon_bedrock/meta_test.exs` |
| Amazon Bedrock (mantle) | OpenAI Chat | `openai.gpt-oss-120b`, `endpoint: :mantle` | `bedrock-mantle.{region}.api.aws/v1/chat/completions`; Bearer; SSE accept; `stream_options`; Defaults builder; plan | "Amazon Bedrock mantle OpenAI Chat" rows | New. Related: `test/req_llm/providers/amazon_bedrock/mantle_endpoint_test.exs` |
| Amazon Bedrock (mantle) | OpenAI Responses | `openai.gpt-5.4`, `endpoint: :mantle` | `/openai/v1/responses`; Bearer; body `input`, `model`, `store`; Responses builder; plan | "Amazon Bedrock mantle OpenAI Responses" rows | New. Related: `mantle_endpoint_test.exs` |
| Amazon Bedrock (mantle) | Anthropic Messages | `anthropic.claude-haiku-4-5-20251001-v1:0`, `endpoint: :mantle` | `/anthropic/v1/messages`; `x-api-key`; `anthropic-version`; body `model`, no `anthropic_version`; Defaults builder; plan | "Amazon Bedrock mantle Anthropic Messages" rows | New. Related: `mantle_endpoint_test.exs` "authenticates an API key the way each route expects" |
| OpenRouter | OpenAI Chat | `anthropic/claude-sonnet-4.5` | `https://openrouter.ai/api/v1/chat/completions`; Bearer; body from the `llm_encode_body` step; `stream_options`; Defaults builder; plan | "OpenRouter OpenAI Chat" rows | New. Related: `test/req_llm/providers/openrouter_test.exs` |
| Custom provider `:contract_wrapper` | OpenAI Chat through `Provider.Defaults` | `wrapped-model` | default base URL plus `/chat/completions`; Bearer; overridden `build_body/1`; Defaults builder; plan | "Custom provider wrapping OpenAI Chat" rows | New. Related: `test/contracts/provider_extension_contract_test.exs` |

### Option precedence

Each case sends a flat value, a namespaced value, and both values. Each case
checks the buffered request and the streaming request.

| Platform | Option | Observation | Result today |
| --- | --- | --- | --- |
| Azure | `api_version` | `api-version` query | Flat works. Namespaced works. Namespaced wins. |
| Google Vertex | `labels` | body `labels` | Flat works. Namespaced works. Namespaced wins. |
| Google Vertex | `region` and credentials | URL host | Namespaced value is ignored. See "Suspected defects". |
| Amazon Bedrock | `region` | URL host | Flat works. Namespaced works. Namespaced wins. |
| OpenRouter | `openrouter_route` | body `route` | Flat works. Namespaced works. Namespaced wins. |
| Custom provider | `contract_route` | body `route` | Flat works. Namespaced works. Namespaced wins. |

Existing tests already pin top-level over provider option precedence for
Vertex credentials. See `test/req_llm/providers/google_vertex_openai_compat_test.exs`
("top-level credentials take precedence over provider_options for chat") and
`test/req_llm/providers/google_vertex_config_test.exs`. This file does not
repeat them.

## Differences between copies

Each item names both sides and the observable difference. The test named in
the item pins the difference. A deduplication Task must keep each difference
or change it on purpose in a separate behavior change.

1. **`maybe_add_tools`: atom `tool_choice`.**
   `lib/req_llm/providers/anthropic.ex:1245` (line 1288) and
   `lib/req_llm/providers/amazon_bedrock/anthropic.ex:133` (line 155) normalize
   `:auto` to `%{"type" => "auto"}`.
   `lib/req_llm/providers/azure/anthropic.ex:163` (line 185) and
   `lib/req_llm/providers/google_vertex/anthropic.ex:94` (line 109) send the
   raw value `"auto"`. A map `tool_choice` is the same on all four.
   Test: "maybe_add_tools encodes an atom tool_choice differently per Claude copy".
2. **`maybe_add_tools`: stub tools.**
   `lib/req_llm/providers/azure/anthropic.ex:169` and
   `lib/req_llm/providers/amazon_bedrock/anthropic.ex:139` add stub tools from
   tool history when the request has no tools. The result is
   `["lookup", "__tool_result_placeholder__"]`.
   `lib/req_llm/providers/anthropic.ex:1245` and
   `lib/req_llm/providers/google_vertex/anthropic.ex:94` add no tools.
   Test: "maybe_add_tools adds stub tools for tool history only in the Azure and Bedrock copies".
3. **`maybe_add_tools`: server tools.** The native copy at
   `lib/req_llm/providers/anthropic.ex:1245` adds `web_search`, `web_fetch`,
   and `tool_search` tools. The Bedrock copy adds only `tool_search`. The Azure
   and Vertex copies add none. No new test pins this. See "Gaps not covered".
4. **Reasoning translation and `ensure_min_max_tokens` with
   `reasoning_token_budget`.**
   `lib/req_llm/providers/azure/anthropic.ex:300` and
   `lib/req_llm/providers/google_vertex/anthropic.ex:195` raise `max_tokens`
   to budget plus 201 (`azure/anthropic.ex:347`, `google_vertex/anthropic.ex:227`)
   and set `temperature` to 1.0. Budget 4000 with `max_tokens: 1000` gives
   `max_tokens: 4201`, `temperature: 1.0`, and a `thinking` block.
   `lib/req_llm/providers/amazon_bedrock.ex:866` has no
   `ensure_min_max_tokens`. The same input gives `max_tokens: 1000`,
   `temperature: 0.5`, and no `thinking` block.
   Test: "reasoning_token_budget translation and ensure_min_max_tokens differ per Claude copy".
5. **Reasoning translation with `reasoning_effort: :low`.** Native Anthropic
   gives `max_tokens: 1225` and no `temperature`. Azure and Vertex give
   `max_tokens: 1225` and `temperature: 1.0`. Bedrock
   (`amazon_bedrock.ex:866`, line 887) gives `max_tokens: 1000` and a
   1024-token budget. Azure logs a warning when it overrides temperature
   (`azure/anthropic.ex:334`). Vertex sets it with no warning
   (`google_vertex/anthropic.ex:208`). Azure also logs a warning when the
   model has no reasoning support. Vertex and Bedrock do not. The log lines
   are not pinned.
   Test: "reasoning_effort translation differs per Claude copy".
6. **Hand-written OpenAI decode in Bedrock.**
   `lib/req_llm/providers/amazon_bedrock/openai.ex:131` decodes Chat
   Completions by hand. `lib/req_llm/providers/google_vertex/openai_compat.ex:84`
   and `lib/req_llm/providers/azure/openai.ex:300` use
   `ReqLLM.Provider.Defaults.decode_response_body_openai_format/2`
   (`lib/req_llm/provider/defaults.ex:1253`). For the same body, Bedrock gives
   `finish_reason: :stop` for `"content_filter"` (line 239),
   `reasoning_tokens: 0` (line 230), no thinking text, and a context with only
   the assistant message (line 148). Vertex and Azure give `:content_filter`,
   `reasoning_tokens: 2`, the thinking text, and the input context plus the
   assistant message.
   Test: "the hand-written Bedrock OpenAI decode differs from the shared OpenAI decode".
7. **`extract_and_set_object`.** The wrapper copies at
   `lib/req_llm/providers/azure/openai.ex:314`,
   `lib/req_llm/providers/google_vertex/openai_compat.ex:120`,
   `lib/req_llm/providers/amazon_bedrock/openai.ex:173`, and
   `lib/req_llm/providers/amazon_bedrock/converse.ex:332` behave the same. They
   read only the `structured_output` tool call. They return `nil` for JSON
   text content. `lib/req_llm/provider/defaults.ex:2166` and
   `lib/req_llm/providers/anthropic.ex:1974` also read JSON text when a JSON
   schema response format is set.
   Test: "extract_and_set_object copies read only the structured_output tool call".
   The test covers the Azure, Vertex, and Bedrock OpenAI copies. The Converse
   copy and the Defaults side are not pinned here.
8. **`add_stream_options`.** `lib/req_llm/providers/azure/openai.ex:245`,
   `lib/req_llm/providers/openai/chat_api/request.ex:80`,
   `lib/req_llm/providers/openrouter.ex:872`, and
   `lib/req_llm/providers/zenmux.ex:216` behave the same. Each adds
   `stream_options: %{include_usage: true}` when it streams. The stream rows
   for Azure Chat, Vertex MaaS, Bedrock mantle Chat, and OpenRouter pin this.
9. **Response builder for Claude.** `lib/req_llm/provider/response_builder.ex:131`
   selects the Anthropic builder for Vertex Claude.
   `response_builder.ex:123` selects the Defaults builder for Bedrock Claude
   on InvokeModel and on mantle. `response_builder.ex:145` selects the
   Defaults builder for Azure Claude. The matrix rows pin all three.

## Suspected defects

These items are current behavior. The tests pin them. Do not fix them in a
refactor Task.

- Azure Foundry Claude puts `model` in the body twice: the model id as an atom
  key and the deployment as a string key
  (`lib/req_llm/providers/azure.ex:1925`). The JSON has two `"model"` keys.
  Test: "Azure Foundry Claude encodes the model key twice".
- Google Vertex reads credentials and `region` only from top-level options
  and flat `provider_options` (`lib/req_llm/providers/google_vertex.ex:939`,
  line 949). It ignores the `google_vertex:` namespace for them. Other Vertex
  options, such as `labels`, accept the namespace.
- Google Vertex selects the Google builder for OpenAI-compatible MaaS models
  (`response_builder.ex:131`). The wire protocol is OpenAI Chat.
- Azure and Vertex send `tool_choice: "auto"` to an Anthropic Messages
  endpoint. Anthropic expects `{"type": "auto"}`.
- Bedrock Claude with `reasoning_effort: :low` and `max_tokens: 1000` sends a
  1024-token thinking budget that is larger than `max_tokens`.
- The Bedrock hand-written decode maps `content_filter` to `:stop` and drops
  reasoning tokens and thinking text.

## Gaps not covered

- Bedrock IAM SigV4 signing. It needs the optional `ex_aws_auth` dependency
  and runs as a request step. Existing tests in
  `test/req_llm/providers/amazon_bedrock/authentication_test.exs` cover it.
- Bedrock `runtime_api: :compatible` on bedrock-runtime. `mantle_endpoint_test.exs`
  ("bedrock-runtime compatible APIs") covers it.
- Vertex service account and ADC token fetch. The tests use a fixed access
  token.
- Azure traditional, v1 GA, and Foundry path variants other than the two in
  the matrix. Existing Azure routing tests cover them.
- Vertex Mistral (`publishers/mistralai`) and multi-region hosts.
- Bedrock Cohere chat formatter and inference profile ARNs.
- `:object`, embedding, image, OCR, and evaluate operations.
- Server tools in `maybe_add_tools` (difference 3).
- Log output from reasoning translation (difference 5).
- Stream event decoding and stream parsers for each wire protocol.

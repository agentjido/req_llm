---
title: V2 compatibility matrix - public value shapes
status: current
last-reviewed: 2026-12-09
---

# Public value shapes

V2 will change internals. Callers must see the same public values. This page
lists which facts about each public value are pinned by a test.

New tests are in `test/contracts/value_shape_contract_test.exs`. They carry the
tag `contract: :public_api`. Run them with:

```sh
mix test test/contracts/value_shape_contract_test.exs
```

Each pinned struct has two checks. The first compares
`Map.from_struct(struct(Module))` with a literal map. A new, removed, or
re-defaulted field fails. The second checks the enforced keys. It reads them
from the `struct!/2` error message.

## Matrix

"Keys" means the exact key set and the defaults. "Enforced" means the keys that
`struct!/2` requires. "New" means the new contract file. "Pre-existing" means
an older test that already pins the fact.

| Value type | Facts pinned | Protecting test | Origin |
| --- | --- | --- | --- |
| `ReqLLM.Context` | Keys, enforced, equality, Inspect (0, 1, 2, 3 messages), JSON, Enumerable, Collectable | Contract file, groups "struct keys", "equality", "Inspect output", "Jason encoding", "Context Enumerable", "Context Collectable" | New |
| `ReqLLM.Context` | Inspect prefix and redaction | `test/req_llm/context_test.exs` | Pre-existing |
| `ReqLLM.Message` | Keys, enforced, equality, Inspect, JSON | Contract file | New |
| `ReqLLM.Message.ContentPart` | Keys, enforced, equality, Inspect per type, JSON per type (base64 data) | Contract file | New |
| `ReqLLM.Message.ReasoningDetails` | Keys, enforced, JSON (all keys). No custom Inspect. | Contract file | New |
| `ReqLLM.Tool` | Keys, enforced, equality, Inspect. No JSON encoder. | Contract file | New |
| `ReqLLM.ToolCall` | Keys, enforced, equality, Inspect, JSON (OpenAI function shape) | Contract file | New |
| `ReqLLM.ToolResult` | Keys, equality. No JSON encoder. | Contract file | New |
| `ReqLLM.Response` | Keys, enforced, JSON (all keys, without `stream`), Inspect prefix | Contract file | New |
| `ReqLLM.Response` | JSON drops `stream` | `test/req_llm/response_test.exs` | Pre-existing |
| `ReqLLM.Response.OutputItem` | Keys, enforced, JSON | Contract file | New |
| `ReqLLM.StreamResponse` | Keys, enforced. No JSON encoder. | Contract file | New |
| `ReqLLM.StreamResponse` | Key list only | `test/req_llm/stream_event_projection_test.exs` | Pre-existing |
| `ReqLLM.StreamResponse.MetadataHandle` | Not a struct. It is a pid. Public function list, repeated await, idempotent stop. | Contract file | New |
| `ReqLLM.StreamChunk` | Keys, enforced, equality, Inspect per type. No JSON encoder. | Contract file | New |
| `ReqLLM.StreamEvent` | Keys, enforced, equality. No JSON encoder. | Contract file | New |
| `ReqLLM.RerankResponse` | Keys, equality. No JSON encoder. | Contract file | New |
| `ReqLLM.Usage` | Not a struct. The zero shape of `normalize/1` is pinned as a literal map. | Contract file | New |
| `ReqLLM.Output` | Keys, enforced | Contract file | New |
| `ReqLLM.Output.Result` | Keys, enforced. No JSON encoder. | Contract file | New |
| `ReqLLM.Transcription.Result` and `DetailedResult` | Keys, enforced. No JSON encoder (Result). | Contract file | New |
| `ReqLLM.Speech.Result` and `DetailedResult` | Keys, enforced. No JSON encoder (Result). | Contract file | New |
| `ReqLLM.Batch.Job` | Keys, enforced. No JSON encoder. | Contract file | New |
| `ReqLLM.Router.Request` | Keys, enforced | Contract file | New |
| `ReqLLM.Video.Task` and `ReqLLM.Video.File` | Keys, enforced. No JSON encoder (Task). | Contract file | New |
| `ReqLLM.Error.*` classes (`Invalid`, `API`, `Validation`, `Unknown`) | Keys, class value, error class flag | Contract file | New |
| `ReqLLM.Error.*` leaf errors (19 modules) | Keys, defaults, class value, exception flag | Contract file | New |
| `ReqLLM.Error.Invalid.Capability`, `Invalid.Provider` (custom text), `Invalid.Provider.NotImplemented`, `Invalid.ProviderFileReference`, `API.Stream`, `API.Timeout` | `Exception.message/1` and `raise` text | Contract file | New |
| Other leaf errors | `Exception.message/1` | `test/req_llm/error_test.exs` | Pre-existing |
| `ReqLLM.Error.validation_error/3` | Returned struct and message | Contract file and `error_test.exs` | New and pre-existing |

Value types that the contract file lists as "No JSON encoder" have a test
that `Jason.encode!/1` raises `Protocol.UndefinedError`.

## Included structs

The contract file covers every struct in `lib/req_llm/` (outside
`lib/req_llm/providers/`) that has a `@moduledoc` and is a caller-facing value.
The file also checks that each included module keeps a moduledoc.

Error leaf modules: `Invalid.Parameter`, `Invalid.Capability`,
`Invalid.Provider`, `Invalid.Provider.NotImplemented`,
`Invalid.ProviderFileReference`, `Invalid.NotImplemented`, `Invalid.Schema`,
`Invalid.Message`, `Invalid.MessageList`, `Invalid.Content`, `Invalid.Role`,
`API.Request`, `API.Response`, `API.SchemaValidation`, `API.JSONDecode`,
`API.Stream`, `API.Timeout`, `Validation.Error`, and `Unknown.Unknown`.

## Excluded structs

| Struct | Reason |
| --- | --- |
| `ReqLLM.RequestPlan` | `@moduledoc false`. Internal. |
| `ReqLLM.Billing.Component` | `@moduledoc false`. Internal. |
| `ReqLLM.Streaming.Decoder`, `Streaming.WebSocketSession`, `Streaming.HTTP2DuplexSession`, `Streaming.Fixtures` | `@moduledoc false`. Internal transport state. |
| `ReqLLM.StreamServer` | Process state of a GenServer. Not a value. |
| `ReqLLM.Provider.ChunkAccumulator` | Helper for provider authors. The provider extension contract owns it. |
| `ReqLLM.Provider.InProcessStream` | Provider extension boundary. The provider extension contract owns it. |
| `ReqLLM.Kino.ModelPicker` | Livebook widget state. Not a data value. |
| `ReqLLM.OpenAI.Realtime.Event` and `Realtime.Session` | Experimental. See `test/contracts/README.md`. |
| `ReqLLM.OpenAI.Responses.Session` | Process handle for an experimental transport. |
| `ReqLLM.Bedrock.BidiStream`, `BidiStream.Conn`, `NovaSonic.Session` | Transport state for provider-specific streams. |
| `ReqLLM.Router` (options struct inside the macro) | Generated per user module. It has no fixed shape. |
| Structs under `lib/req_llm/providers/` | Provider-owned. Provider tests cover them. |
| `ReqLLM.Step.Error` | Not a defined exception struct. It has no `defstruct`. |

## Gaps not covered

- The `Inspect` output of structs without a custom `Inspect` is pinned only by
  its module prefix. Field order in the default form can differ between Elixir
  versions.
- `Context` Inspect with `config :req_llm, redact_context: true` is covered only
  by `context_test.exs`. The contract file turns the option off.
- `Message`, `ContentPart`, and `ToolCall` JSON is pinned for common content
  types only. Other content part types are not pinned.
- Enforced keys are read from the `struct!/2` error text. A change of the
  Elixir message format would fail those tests.
- `Tool.compiled` is only pinned as a default. The `NimbleOptions` struct that
  `Tool.new!/1` stores in it is not pinned.
- The shape of the `usage` map is pinned for the empty input only. Provider
  inputs are covered by `test/req_llm/usage/normalize_test.exs`.
- `Exception.message/1` is not pinned for leaf errors that the older
  `error_test.exs` already pins exactly.
- Exception structs have no JSON contract. `Jason.encode!/1` on them is not
  tested.
- The `Enumerable.slice/1` result is pinned as it is today, a 2-arity function.
  This makes `Enum.slice/3` and `Enum.at/2` on a `Context` emit a warning. See
  "Suspected defects" in the task report.
- Process behavior of `MetadataHandle` on fetch failure and on a crashed worker
  is not pinned here. It was not checked for exact coverage elsewhere.

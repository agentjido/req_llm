---
title: V2 compatibility matrix - model input and Router
status: current
last-reviewed: 2026-12-09
---

# V2 compatibility matrix - model input and Router

## Purpose

This page lists the tests that protect the accepted model input forms and the
Router behavior. A V2 change must keep these tests green. The code in
`lib/req_llm.ex` and `lib/req_llm/router.ex` is the source of truth.

## Naming

- `NEW` is `test/contracts/model_input_router_contract_test.exs`. It was added
  with this matrix.
- `ReqLLMTest` is `test/req_llm_test.exs`.
- `PrefixTest` is `test/req_llm/model_prefix_resolution_test.exs`.
- `TupleTest` is `test/req_llm/tuple_model_options_test.exs`.
- `RouterTest` is `test/req_llm/router_test.exs`.

## Matrix

| Contract | Protecting test | Status | Notes |
| --- | --- | --- | --- |
| Catalog string `"provider:model"` resolves | ReqLLMTest "resolves anthropic model string spec" | pre-existing | Also ElevenLabs and alias cases. |
| String, at-format, and all tuple forms give an equal model | NEW "equivalent string, at-format, and tuple forms return the same model" | new | PrefixTest checks fields only. TupleTest checks tuples only. |
| At-format, hyphenated provider, and tuple forms resolve prefixes | PrefixTest "all spec forms replace a default profile..." | pre-existing | Several more PrefixTest cases. |
| Two- and three-element tuples give one model | TupleTest "model/1 returns the same model for equivalent tuple identities" | pre-existing | |
| Space after the colon is trimmed | NEW "whitespace after the provider separator is trimmed" | new | |
| Malformed string errors are bare atoms | NEW "malformed strings return bare atom reasons" | new | `:invalid_format`, `:empty_segment`. |
| Unknown provider string error is a bare atom | NEW "an unknown provider string returns a bare atom reason" | new | `:unknown_provider`. ReqLLMTest only matches `{:error, _}`. |
| `model!/1` on a bare atom error | NEW "model!/1 raises UndefinedFunctionError..." | new | See "Suspected defects" in the task report. |
| Unregistered provider in a tuple | NEW "an unregistered provider in a tuple returns an invalid provider error" | new | `ReqLLM.Error.Invalid.Provider`, field `provider`. |
| `model!/1` raises for a tuple error | NEW "model!/1 raises the invalid provider error for tuples" | new | |
| Tuple without id or model raises `KeyError` | NEW "a keyword tuple without an id or model raises KeyError" | new | Current behavior. Not a designed contract. |
| Non-binary tuple id and unsupported values raise `KeyError` | NEW "a three-element tuple with a non-binary model id..." and "unsupported input values raise KeyError" | new | Covers 42, nil, `%URI{}`, and a non-Router struct. |
| Map with id and provider | ReqLLMTest "creates model from map with id and provider" | pre-existing | |
| Map with string keys and provider string | ReqLLMTest "creates model from map with string keys" and "... with provider string" | pre-existing | |
| Map with only `:model`, string `:model` key, id wins over model | NEW "a map with only :model...", "string keys for the model fields...", "an explicit :id wins over :model" | new | |
| Map error structs, tag, and context | NEW "missing provider returns a validation error...", "missing id and model...", "unknown provider strings...", "schema violations..." | new | Tag is `:invalid_model_spec`. ReqLLMTest checks messages only. |
| `model!/1` raises for invalid maps | ReqLLMTest "raises on invalid inline model specs" | pre-existing | NEW adds the schema-violation case. |
| `model!/1` returns a normalized struct | ReqLLMTest "returns a normalized model struct" | pre-existing | |
| Full spec outside the catalog keeps metadata, no warning | NEW "a full spec keeps its routing metadata without a warning" | new | `base_url`, `extra`, `provider_model_id`. |
| Explicit `provider_model_id` kept in a map | NEW "an explicit provider_model_id is kept" and PrefixTest "inline maps and structs keep their explicit route" | new and pre-existing | |
| `%LLMDB.Model{}` is enriched | ReqLLMTest "enriches existing LLMDB.Model structs before returning them" | pre-existing | |
| `%LLMDB.Model{}` keeps routing fields, fills `model`, no warning | NEW "a struct keeps its explicit routing fields..." | new | |
| Unverified model warning, string and two-element tuple | ReqLLMTest "resolves unknown registered provider string specs with a warning" and the tuple twin | pre-existing | |
| Warning is off with `warn_unverified_models: false` | ReqLLMTest "warn_unverified_models: false suppresses..." | pre-existing | |
| Warning for a three-element tuple, hint text, no warning for catalog models and unregistered providers | NEW "model/1 unverified model warning" (3 tests) | new | |
| Inline specs and at-format fallback do not warn | ReqLLMTest "does not warn for explicit inline model specs", PrefixTest "unknown at-format models..." | pre-existing | |
| `openai_codex` catalog fallback and wire protocol | ReqLLMTest "resolves openai_codex string spec via openai catalog fallback" | pre-existing | |
| `openai_codex` fallback for unknown and inline models | NEW "openai_codex fallback marks unknown and inline models..." | new | |
| `github_copilot` fallback | NEW "github_copilot builds an inline OpenAI chat model..." | new | |
| `mistral` fallback, chat and embedding | ReqLLMTest "resolves mistral string spec via inline fallback" and the tuple twin | pre-existing | |
| `minimax` catalog metadata | ReqLLMTest "resolves MiniMax-M3.1-Flash with catalog metadata" | pre-existing | |
| `minimax` inline fallback | NEW "minimax falls back to inline metadata..." | new | Limits 204800 and 2048. |
| `typesafe` disables chat and streaming | NEW "typesafe models disable chat and streaming..." and "typesafe overrides explicit chat..." | new | String, tuple, map, and provider string. |
| OpenAI Responses protocol normalization | ReqLLMTest "normalizes codex model wire protocol..." and "normalizes gpt-4o model wire protocol..." | pre-existing | |
| Legacy `model` field fill | ReqLLMTest "fills the legacy model field for sparse catalog models" | pre-existing | |
| Google tiered pricing, catalog and backfill | ReqLLMTest "model/1 google pricing normalization" (2 tests) | pre-existing | |
| Google tiered pricing for an inline spec | NEW "google tiered pricing is rewritten for inline specs..." | new | `gemini-2.5-pro`, including cache read. |
| Tuple options are defaults, not part of identity | TupleTest, all tests | pre-existing | |
| Router is a struct whose module implements the behaviour | RouterTest "an application struct implements the router behaviour directly" | pre-existing | |
| Router result must be `%LLMDB.Model{}` (`Router.resolve/2`) | RouterTest "router callbacks must return a concrete LLMDB model" | pre-existing | |
| Router request fields and normalization | RouterTest "request normalizes context and exposes only stable routing data" | pre-existing | |
| `routing_context` must be a map (`Request.new/2`) | RouterTest "routing_context must be a map" | pre-existing | |
| All generation forms send one minimal request to the Router | RouterTest "all generation forms send the same minimal request to the router" | pre-existing | |
| Routed model reaches the provider path | RouterTest "generate_text continues through the existing provider path after routing" | pre-existing | |
| Default routing context, system prompt, and context prompt as seen by the Router | NEW "the router receives a normalized request..." (3 tests) | new | |
| Router error terms pass through unchanged | NEW "router errors pass through unchanged for any error term" | new | `generate_text` and `stream_text`. |
| `generate_text!/3` raises the returned exception | NEW "generate_text!/3 raises an exception returned by the router" | new | |
| Invalid Router result through the facade | NEW "an invalid router result becomes a validation error through the facade" | new | Tag `:invalid_router_result`. |
| Invalid routing context and invalid prompt stop before routing | NEW "a non-map routing context..." and "an invalid prompt..." | new | Tag `:invalid_routing_context`. Prompt error is `:invalid_prompt`. |
| `Router.resolve/2` rejects non-structs | NEW "Router.resolve/2 rejects values that are not structs" | new | Tag `:invalid_router`. |
| `model/1` and non-Router structs do not accept a Router | NEW "model/1 does not accept a router" and "a struct without the router behaviour..." | new | Both raise `KeyError`. |
| Routed model is used as returned, routing data not sent | NEW "the routed model is used as returned..." | new | Raw `%LLMDB.Model{}` with `provider_model_id`, system prompt sent once. |

## Gaps not covered

- A successful Router route through `stream_text`, `stream_object`, and
  `generate_object`. These need a Finch stream or a full provider response.
  RouterTest covers only the error stop. Pinning them needs network or a new
  support helper.
- `ReqLLM.plan/3` with a Router. The Router is not accepted by `plan/3` in the
  type. The behavior was not probed.
- Router input to non-generation operations such as `embed`. The first call
  into `model/1` raises `KeyError`. Only `model/1` is pinned.
- Re-resolving an already resolved catalog model. The result is not equal to
  the first result for `openai:gpt-4o-mini`. The cause was not isolated, so
  the behavior is not pinned.
- `%LLMDB.Model{provider: nil, id: nil}` raises `FunctionClauseError` inside
  LLMDB. It is an LLMDB detail, so it is not pinned here.
- Catalog contents. Tests that use catalog models depend on the LLMDB version
  in `deps`. Catalog drift can change values such as the Google rates.
- The text of the unverified-model warning is pinned only in part. Wording
  outside the pinned fragments can change.

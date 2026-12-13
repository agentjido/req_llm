# V2 migration audit

Run `mix req_llm.migration_audit lib test` before you change a V1 application.
Use `--format json` for a machine-readable report. Use `--exclude PATH` to
omit a directory. The audit reads Elixir source without running it. It
returns status 0 for a clean report or advice, 1 for actions and 2 for errors.

## Machine-readable ledger

`ReqLLM.Migration.ledger/0` gives the V1.32.0 records from
`priv/deprecations.json`. These records preserve the original severity of
each finding. They do not define the V2 release exceptions. A clean report
does not prove compatibility with Finch. Check the calls below and test
your HTTP adapters separately.

## Check transport changes separately

Rename `req_http_options` to `http_options` to stop the warning. Both names
use the same validation. Replace plug mocks with `ReqLLM.Test` adapters
before running tests. Check `attach/3`, `encode_body/1`, `build_body/1` and
`decode_response/1` in custom providers. The [provider guide](adding_a_provider.md#migrate-a-v1-provider)
shows the replacements. Compile the application and test each transport
with offline responses. The ledger does not inspect callback behavior.

## Bang streaming APIs

Check the caller's intent before you change `stream_text!` or
`stream_object!`. A V1 call could return without sending a request.
Use `stream_text` or `stream_object` and handle the result tuple. Test with
an offline adapter before you enable a real request.

## Context tool-call helpers

Use `ReqLLM.Context.assistant/2` with `:tool_calls`. Check the order and
identity of the calls. Preserve the text if the old helper received text.

## Key lookup aliases

Use `ReqLLM.Keys.get/1,2` or `get!/1,2`. Check the key source and handle a
missing key. Keep credentials out of the report.

## Tool-call flag helper

Use `ReqLLM.ToolCall.flagged_builtin?/1` for the explicit flag.

## Meta Llama delegates

Use the corresponding functions on `ReqLLM.Providers.Meta.Llama`. Check
the request, response, stop reason and usage for the same input.

## Provider option namespaces

Group options under the provider name. For example, use
`provider_options: [openai: [store: false]]`. Check precedence when a caller
already sets an option at another level.

## Raw stream assumptions

Check direct access to the `stream` field on `ReqLLM.StreamResponse`.
Test completion, cancellation and errors with the stream consumer.

## Provider extension inventory

Check each implementation of `ReqLLM.Provider`. The V2 candidate uses
`ReqLLM.HTTP.Request` and `ReqLLM.HTTP.Response`. A V1 extension that
uses a Req pipeline needs a separate release decision. See the
[provider guide](adding_a_provider.md).

## Structured-output validation default

Set the intended `:output_validation` policy explicitly. Test a valid
object, a malformed object and a schema error.

## Limitations and false positives

The audit checks literal patterns. Dynamic options and indirect calls can
hide a problem. A provider declaration alone produces advice. Review each
match and run consumer tests with your own configuration.

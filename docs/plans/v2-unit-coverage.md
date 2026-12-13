---
title: Reduce V2 complexity and check unit coverage
status: complete
last-reviewed: 2026-12-12
---

# Reduce V2 complexity and check unit coverage

The local `release/v2` branch reached **90.09%** unit coverage across all
333 Elixir files in `lib/`. The tests hit 22,675 of 25,170 executable lines.
This is 22 lines above the 90% threshold. The project owner can review the
changes before a commit. This work did not change CI.

## What changed

The starting point was the working tree after the
[60-round provider review](v2-provider-architecture.md). It included 36
uncommitted paths on top of `ac648e89`. A comparison to that commit alone
would include work from both reviews.

| Measure | Start | Final |
| --- | ---: | ---: |
| Library files | 332 | 333 |
| Library bytes | 3,147,041 | 3,142,596 |
| Total library lines | 96,296 | 96,088 |
| Implementation lines | 64,419 | 64,253 |
| Clauses with complexity above 10 | 16 | 0 |
| Highest clause complexity | 16 | 10 |
| Sum of clause complexity minus one per clause | 8,513 | 8,426 |
| Unit tests passed | 6,132 | 6,255 |
| Library lines covered by unit tests | 21,270 | 22,675 |
| Executable library lines | 25,254 | 25,170 |
| Uncovered library lines | 3,984 | 2,495 |
| Unit coverage | 84.22% | 90.09% |
| Full offline coverage | 85.36% | 90.52% |

The scan used Credo cyclomatic complexity for each `def`, `defp` and
`defmacro` clause. Implementation lines exclude blank lines, comment lines,
documentation, types, callbacks and specifications. ExCoveralls counts
executable lines separately. Line coverage cannot prove that a test checks
each branch.

- [Authentication](../../lib/req_llm/auth.ex) now builds OAuth credentials
  in one place. Evaluation and catalog routing share
  [endpoint checks](../../lib/req_llm/provider/http_request.ex).
- [Schema conversion](../../lib/req_llm/schema.ex) separates scalar values
  from recursive types. The OpenAI and Cerebras adapters share the common
  steps for atom and string keys within each adapter.
- [The Mix task](../../lib/mix/tasks/gen.ex) starts the application, sets
  the log level and handles exit status. The internal
  [command](../../lib/req_llm/generation/command.ex) processes options,
  schemas and responses. Both files count toward library coverage.
- Stream handling now separates event selection from block completion.
  [Usage normalization](../../lib/req_llm/usage/normalize.ex) checks billing
  flags together. [Billing](../../lib/req_llm/billing.ex) uses one rule for
  missing and reported input and output token counts.

## Review points

Each measurement below used only [unit and mocked tests](../../test/AGENTS.md).
The cases use local data, adapters and recorded responses. No live calls ran.

| Check | Passed | Covered / executable | Decision |
| --- | ---: | ---: | --- |
| Start | 6,132 | 21,270 / 25,254 | Prioritize repeated decisions and untested errors. |
| HTTP and provider errors | 6,191 | 22,175 / 25,201 | Test metadata, authorization and response conversion. |
| Provider options and telemetry | 6,208 | 22,330 / 25,183 | Check public entry points and transport failures. |
| Public entry points | 6,230 | 22,490 / 25,183 | Check structured output and stream consumption. |
| Stream and schema checks | 6,242 | 22,588 / 25,177 | Check request headers, media and failed writes. |
| First result above 90% | 6,254 | 22,675 / 25,170 | Review the remaining complex clauses and run all contracts. |
| Final check | 6,255 | 22,675 / 25,170 | Stop. Both goals passed. |

The new tests add 123 cases. The test tree grew by 2,980 lines, including
shared support. The library shrank by 208 lines. No test moved into the
unit suite from another suite. No coverage setting or exclusion changed.

## Behavior and limits

- [Command tests](../../test/req_llm/generation_command_test.exs) found
  two stream errors. Debug text output counted a closed stream a second time.
  It now counts chunks on the first pass. JSON output tried to enumerate the
  response wrapper. It now uses the provider response builder and reports
  a missing object as an error.
- [OpenAI Files tests](../../test/req_llm/providers/openai_files_test.exs)
  check malformed success bodies. A missing file ID could cause a
  `Protocol.UndefinedError` during error formatting. The client now returns
  a request error with the response error as its cause. It retains the body
  type without copying the raw body.
- The first full run rejected a change to the exception for a tuple without
  a model ID. The [model input contract](../../test/contracts/model_input_router_contract_test.exs)
  requires `KeyError` for this case. The original resolver is intact.
  The contract also retains `UndefinedFunctionError` for some invalid
  strings passed to `model!/1`. The [new tests](../../test/req_llm/facade_test.exs)
  check the validation error for a map without a model ID.
- A raw provider option map can return the default for an explicit `false`.
  A normalized keyword list retains `false`. This review kept the current
  lookup behavior. Check affected callers before changing the rule.
- The suite still reports the previous stream test type warning and five
  warnings about an unverified `openai:gpt-4` model. The replay skips and
  exclusions do not establish live provider behavior.

## Verification

| Check | Result |
| --- | --- |
| Unit and mocked tests | 6,255 passed, 10 excluded |
| Full offline tests | 6,988 passed, 68 excluded |
| Full offline coverage run | 6,988 passed, 22,785 / 25,170 library lines covered |
| Recorded replay | 206 passed, 19 skipped |
| Quality | Formatting, compilation, strict Credo and Dialyzer passed |
| Git | Whitespace check passed. No staged changes. |

The [test inventory](../../maintainer/test_inventory.exs) retained every
previous case, outcome and recorded tag. A source comparison found no
previously covered line that stayed unchanged and lost coverage in either
suite. The [request comparison](../../maintainer/request_work.exs) matched
all 32 body hashes and call counts. All 439 inspected `ReqLLM.*` modules
kept their previous functions, callbacks and struct keys. The changes add
one internal command module, one test provider and two internal endpoint
checks.

The local comparison scripts matched 57,999 input cases in 12 groups.
These include expected errors and overlapping cases. They are separate
from the ExUnit count. The scripts compare stable values and omit volatile
fields such as timestamps and stack locations. Raw reports and the starting
snapshot are local files under `tmp/unit90/` and `tmp/unit-coverage-baseline/`.

## Repeat the coverage check

Run these commands from the repository root. The printed ExCoveralls total
for the unit run was 84.2% because it also counted support files. The command
below checks that the report contains every library file exactly once.
It counts numeric entries and tests the threshold before rounding.

```sh
export LIVE=false REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay
export ERL_FLAGS="+S 6:6"
mkdir -p tmp/unit-check
MIX_ENV=test mix coveralls.json --output-dir tmp/unit-check test/req_llm/ --seed 173
elixir -pa '_build/test/lib/*/ebin' -e '
rows = Jason.decode!(File.read!("tmp/unit-check/cov.json"))["source_files"]
lib = Enum.filter(rows, &String.starts_with?(&1["name"], "lib/"))
files = Enum.sort(Path.wildcard("lib/**/*.ex"))
^files = Enum.sort(Enum.map(lib, & &1["name"]))
lines = for row <- lib, n <- row["coverage"], is_integer(n), do: n
hits = Enum.count(lines, &(&1 > 0))
total = length(lines)
IO.inspect(%{files: length(files), covered: hits, executable: total, percent: 100 * hits / total})
if 10 * hits < 9 * total, do: System.halt(1)
'
```

Use separate runs for the full suite and replay. Keep the same environment.

```sh
MIX_ENV=test mix test --seed 0
MIX_ENV=test mix test test/coverage --include coverage --seed 0
MIX_ENV=test mix coveralls.json --seed 173
MIX_ENV=dev mix quality
git diff --check
```

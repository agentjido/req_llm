# Check an application upgrade from V1

Run these checks in the ReqLLM checkout. Use a clean environment with no
provider credentials. Keep live calls disabled. Use the same Elixir and OTP
versions for every build. The first comparison used Elixir 1.20.5 and OTP 29.

## Fast check

```sh
LIVE=false REQ_LLM_FIXTURES_MODE=replay mix test test/contracts/v1_*_test.exs test/req_llm/v1_compatibility_test.exs test/req_llm/v1_finch_test.exs test/req_llm/migration_test.exs
```

The default test suite includes these files. The signature manifest lists
non-deprecated V1.32.0 functions from 31 application modules. It includes
each exported arity for a default argument and excludes hidden functions.
The manifest is a snapshot of V1. Review changes against V1 BEAM exports,
documentation and deprecation metadata. Never derive a new baseline from
the candidate that is under test.

## Check the full V1 API

```sh
bash scripts/compat/run.sh api
```

This command needs the V1.32.0 Git object at `d1acc6d2`, its locked
dependencies in the Hex cache or an existing reference build, and a V2
checkout with locked dependencies in `deps/`. It runs the same provider,
Finch and migration tests in each VM. It builds a local Hex archive and
compiles a production consumer in a temporary directory. The check reads
the tag's `lib/` declarations and the consumer's compiled declarations
from the extracted `lib/` and `maintainer/lib/` sources. It excludes test
support. It also checks the packaged V1 ledger byte for byte.

The [release test](api.exs) verifies the application manifest and checks
the [25 exceptions](../../test/contracts/v1_deprecated.txt) against the
V1 deprecation metadata. Each line pairs one old signature with a public
replacement. A mapping identifies the replacement function. Check the
[migration guide](../../docs/reference/v2-application-migration.md) before
changing arguments or activating a stream.

The [baseline](../../test/contracts/v1_extensions.txt) completes the application
and deprecated lists. The command checks this combined inventory against
the tag. It compares the production package with the
[exact transport changes](../../test/contracts/v1_transport.txt). A new or
stale difference fails. The default checkout test uses the same lists.
Open `tmp/v1-compat/api-differences.tsv` to see all raw differences.
The review covers 197 transport changes and eight [tooling removals](../../test/support/v1_api.ex).
To fail on any of these 205 changes, run
`REQ_LLM_STRICT_V1=1 bash scripts/compat/run.sh api`.

The production consumer builds a provider, delegates to the default stream
builder and checks its own path, body and headers. It tests both HTTP option
names and uses only the shipped `ReqLLM.Test` adapters for these cases.

| Change | Meaning |
| --- | --- |
| `missing` | V2 lacks the V1 module, declaration kind, name or arity. |
| `hidden` | V2 hides a previously visible member or its module. |
| `required` | V2 adds a mandatory callback to an existing interface or makes an optional callback mandatory. |
| `replacement` | A replacement is missing, hidden or deprecated. |

This is a separate release check. It includes members without individual
documentation and experimental members for review. It does not compare
all typespecs, arguments, struct defaults or runtime behavior. Run the
behavior checks below as well.

## Compare the same recordings

```sh
bash scripts/compat/run.sh
```

The script needs the Git objects for V1.32.0 and V1 main at `1d53dd83`,
the locked dependencies in the local Hex cache and a working V2 test
checkout. It uses Git archives in `tmp/v1-compat/`. Each build has its own
dependency directory. The script runs the same probe in three separate VMs.
It uses V1.32.0 recordings for all three. The public probe checks that it
selected the correct recording before dispatch.

This V1 main commit uses the same `llm_db` 2026.12.0 catalog as V2.
The previous reference (`cfae953f`) used 2026.11.6. The new catalog changed
costs in 11 Inference and OpenRouter streams. The same 11 results matched
when we ran the previous V1 code with the new catalog. Keep all usage
fields in the comparison.

The tag identifies changes already present on V1 main. The pass criterion
compares the candidate to V1 main. The comparison requires the same input
paths, the expected baseline size and response count, and matching result
fields. Six Google recordings are a narrow exception. Two identical V1 tool
payloads must become one identical V2 payload. Google and Vertex can assign
a generated tool ID when the recording has none. The probe preserves the
identity relationship between those IDs and hashes explicit IDs. The output
files contain projected fields and hashes. Keep them local.

The decoder check supplies a minimal request. It checks chunk order, usage,
text, reasoning, object, tools, roles and finish reason. The public stream
check includes the stream server and uses fixed prompts and a single schema.
It excludes Bedrock, Vertex, GitHub Copilot, LLMAPI and empty streams.
The two sets overlap. Compare failures separately. A matching error class
does not verify the full error or a successful response.

## Compare HTTP requests on loopback

```sh
bash scripts/compat/run.sh loopback
```

This command also needs local TCP access to 127.0.0.1. It runs 64 calls
per build. It combines OpenAI Chat, OpenAI Responses, Anthropic and Google
with text, reasoning, tool and usage examples, buffered and streamed calls,
and default and V1 HTTP settings. The script checks the request path, custom
header count, response text, reasoning, finish, message roles, usage without
cost, and tool arguments. Each V1 request must contain one test header.
Requests with default settings must omit it. The check fails on a provider
error or a difference among the three builds.

## Count work on each HTTP attempt

Run this V2 check from the repository root after compiling the test build.
Use a separate VM. The trace counters apply to the entire VM.

```sh
MIX_ENV=test HEX_OFFLINE=1 LIVE=false mix compile
env -i HOME="$HOME" PATH="$PATH" MIX_ENV=test LIVE=false \
  REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay \
  elixir -pa '_build/test/lib/*/ebin' scripts/compat/loopback.exs --work
```

The 128 local requests use the same four providers or protocols and four
scenarios as the comparison. They include defaults, the V1 name, a V2
keyword list and a V2 map. Each attempt must extract and merge HTTP options,
resolve Finch settings, build the Finch request and run each hook stage
once. Validation must run once for supplied options and zero times for
defaults. The check reports full URI builds separately. A provider can
need the URL again for pricing. The [HTTP review](../../docs/plans/v2-http-core.md)
lists the limits of the measurement.

## Check a packaged consumer

Run the consumer tests separately with the same locked dependencies.

```sh
bash scripts/compat/package.sh
```

The [script](package.sh) builds a local archive, copies the dependency
sources and lock file to a temporary project, then compiles the package
and a protocol extension in production mode. It removes the temporary
project on exit. The [consumer checks](consumer.exs) run the application
and Finch tests, verify protocol dispatch after consolidation, exercise an
offline adapter and verify the package entry points and dependency ban.
The V1 signature reader is a test helper loaded by the script. The package
does not include the repository's test or fixture support.

This check does not test publication, a live provider or resolution of
different dependency versions.

# Check an application upgrade from V1

Run these checks in the ReqLLM checkout. Use a clean environment with no
provider credentials. Keep live calls disabled. Use the same Elixir and OTP
versions for every build. The first comparison used Elixir 1.20.5 and OTP 29.

## Fast check

```sh
LIVE=false REQ_LLM_FIXTURES_MODE=replay mix test test/contracts/v1_*_test.exs test/req_llm/v1_compatibility_test.exs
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
test checkout. It runs the same alias tests in each VM. It reads BEAM
exports and documentation from modules built from `lib/`. Test support
and maintainer code cannot satisfy a missing package declaration.

The [release test](api.exs) verifies the application manifest and checks
the [25 exceptions](../../test/contracts/v1_deprecated.txt) against the
V1 deprecation metadata. Each line pairs one old signature with a public
replacement. A mapping identifies the replacement function. Check the
[migration guide](../../docs/reference/v2-application-migration.md) before
changing arguments or activating a stream.

The command exits with a failure for each unresolved comparison. Open
`tmp/v1-compat/api-differences.tsv` to see all affected declarations.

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

The script needs the Git objects for V1.32.0 and V1 main at `cfae953f`,
the locked dependencies in the local Hex cache and a working V2 test
checkout. It uses Git archives in `tmp/v1-compat/`. Each build has its own
dependency directory. The script runs the same probe in three separate VMs.
It uses V1.32.0 recordings for all three. The public probe checks that it
selected the correct recording before dispatch.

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

## Check a packaged consumer

Build a local archive, unpack it in a new temporary project and test the
package without the repository's test support on the code path.

```sh
root="$PWD"
app="$(mktemp -d)"
mkdir "$app/pkg"
mix hex.build --output "$app/req_llm.tar"
tar -xOf "$app/req_llm.tar" contents.tar.gz | tar -xz -C "$app/pkg"
cp mix.lock "$app/"
cat > "$app/mix.exs" <<'ELIXIR'
defmodule Consumer.MixProject do
  use Mix.Project
  def project, do: [app: :consumer, version: "0.1.0", deps: [{:req_llm, path: "pkg"}]]
end
ELIXIR
(
  cd "$app"
  export MIX_ENV=prod HEX_OFFLINE=1 LIVE=false
  mix deps.get --only prod --check-locked
  mix compile
  elixir -pa '_build/prod/lib/*/ebin' "$root/scripts/compat/consumer.exs"
)
```

This verifies the archive and its locked dependencies locally. It does
not test publication, a live provider or dependency resolution in an
existing consumer with different version constraints.

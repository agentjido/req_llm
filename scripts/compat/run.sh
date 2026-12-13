#!/usr/bin/env bash
# Run from the ReqLLM checkout. The two reference builds use their own lockfiles.
set -euo pipefail
export MIX_ENV=test HEX_OFFLINE=1 LIVE=false REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay
unset LLMDB_CHECKOUT REQ_LLM_MODELS REQ_LLM_OPERATION REQ_LLM_SAMPLE
root="$(git rev-parse --show-toplevel)"
cd "$root"
out="$root/tmp/v1-compat"
mkdir -p "$out"

build_reference() {
  local ref="$1" target="$out/$1"
  if [[ ! -f "$target/.extracted" ]]; then
    mkdir -p "$target"
    git archive "$ref" README.md mix.exs mix.lock config lib priv test/support | tar -x -C "$target"
    touch "$target/.extracted"
  fi
  (
    cd "$target"
    if [[ ! -d _build/test/lib/req_llm ]]; then
      mix deps.get --only test --check-locked
    fi
    mix compile
  )
}

tag=d1acc6d278ac2fe20ab01dc9226efdc5513f0d3f
main=580b9dc16d55f7503e3a800c08d21cbcf23df7e6
build_reference "$tag"
if [[ "${1:-}" == api ]]; then
  mix compile --warnings-as-errors
  for dir in "$out/$tag" "$root"; do
    (
      cd "$dir"
      env -i PATH="$PATH" HOME="$HOME" LIVE=false REQ_LLM_FIXTURES_MODE=replay ERL_FLAGS="${ERL_FLAGS:-+S 4:4}" \
        elixir -pa '_build/test/lib/*/ebin' -e '
          Application.put_env(:req_llm, :load_dotenv, false)
          {:ok, _} = Application.ensure_all_started(:req_llm)
          ExUnit.start()
          Enum.each(System.argv(), &Code.require_file/1)
        ' "$root/test/contracts/v1_provider_alias_test.exs" "$root/test/req_llm/v1_finch_test.exs" "$root/test/req_llm/migration_test.exs"
    )
  done
  exec bash scripts/compat/package.sh "$out/$tag" "$out/api-differences.tsv"
fi
build_reference "$main"
mix compile --warnings-as-errors

fixtures="$out/$tag/test/support/fixtures"
case "${1:-recordings}" in
  recordings) script=probe; suffix="" ;;
  loopback) script=loopback; suffix="-http" ;;
  *) echo "Usage: bash scripts/compat/run.sh [api|recordings|loopback]" >&2; exit 2 ;;
esac
probe() {
  local dir="$1" label="$2"
  echo "Checking $label"
  (
    cd "$dir"
    env -i PATH="$PATH" HOME="$HOME" MIX_ENV=test LIVE=false \
      REQ_LLM_FIXTURE_REPLAY_ROOT="$fixtures" REQ_LLM_FIXTURES_MODE=replay \
      REQ_LLM_BILLING_MODE=replay ERL_FLAGS="${ERL_FLAGS:-+S 4:4}" \
      elixir -pa '_build/test/lib/*/ebin' "$root/scripts/compat/$script.exs" "$fixtures" "$out/$label$suffix.json"
  )
}

probe "$out/$tag" tag
probe "$out/$main" main
probe "$root" candidate
elixir -pa '_build/test/lib/*/ebin' scripts/compat/compare.exs "$script" \
  "$out/tag$suffix.json" "$out/main$suffix.json" "$out/candidate$suffix.json"

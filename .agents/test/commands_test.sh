#!/usr/bin/env bash
# Usage: .agents/test/commands_test.sh
#
# Offline acceptance tests for the .agents commands. Copies .agents into a
# temporary Git repository and puts stub mix, elixir and erl commands first on
# PATH, so it needs only Bash, Git and python3 or jq. Every stub call is
# logged; the tests check that help, preflight failures and summarize never
# start Mix.
set -uo pipefail

SOURCE_AGENTS=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
PASSES=0
FAILURES=0

check() {
  local description=$1
  shift
  if "$@"; then
    PASSES=$((PASSES + 1))
  else
    FAILURES=$((FAILURES + 1))
    echo "not ok - $description" >&2
  fi
}

json_get() {
  if command -v python3 >/dev/null; then
    python3 -I -c 'import json,sys
v = json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    v = v[int(k)] if k.isdigit() else v[k]
print(json.dumps(v) if isinstance(v, (dict, list, bool)) or v is None else v)' "$1" "$2"
  else
    jq -r ".$2" "$1"
  fi
}

mkdir -p "$WORK/bin"
cat >"$WORK/bin/mix" <<'STUB'
#!/usr/bin/env bash
echo "mix $*" >>"$STUB_LOG"
echo "${REQ_LLM_FIXTURES_MODE:-unset} ${REQ_LLM_BILLING_MODE:-unset} ${REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK:-unset}" >>"$STUB_LOG.mode"
[[ $1 == test ]] || exit "${STUB_CHECK_RC:-0}"
echo "Running ExUnit with seed: 42, max_cases: 1"
echo "ReqLLM.SampleTest [test/sample_test.exs]"
printf '  * test openai text [L#3]\r  * test openai text (1.2ms) [L#3]\n'
printf '  * test gemini rejected response [L#4]\r  * test gemini rejected response (0.4ms) [L#4]\n'
[[ ${STUB_NARROW:-} ]] || printf '  * test anthropic tools [L#5]\r  * test anthropic tools (2.0ms) [L#5]\n'
printf '  * test excluded case [L#6]\r  * test excluded case (excluded) [L#6]\n'
case "${STUB_MODE:-pass}" in
  pass) echo "Result: 3 passed, 10 excluded" ;;
  legacy) echo "3 tests, 0 failures, 10 excluded" ;;
  fail)
    echo "  1) test anthropic tools (ReqLLM.SampleTest)"
    echo "Result: 2/3 passed, 10 excluded"
    exit 7
    ;;
  missing)
    echo "  1) test anthropic tools (ReqLLM.SampleTest)"
    echo "     Run the test once with REQ_LLM_FIXTURES_MODE=record to capture it."
    echo "Result: 2/3 passed, 10 excluded"
    exit 2
    ;;
  empty)
    echo "Result: 0 tests, 13 excluded"
    exit 1
    ;;
  noresult) ;;
  touch) echo changed >>test/support/fixtures/openai/text.json && echo "Result: 3 passed" ;;
esac
STUB
cat >"$WORK/bin/elixir" <<'STUB'
#!/usr/bin/env bash
echo "elixir $1" >>"$STUB_LOG"
printf '%s 29.0.3' "${STUB_ELIXIR:-1.20.2}"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' >"$WORK/bin/erl"
printf '#!/usr/bin/env bash\nexit "${STUB_UNSHARE_RC:-0}"\n' >"$WORK/bin/unshare"
for privileged in sudo apt-get; do
  printf '#!/usr/bin/env bash\necho "%s $*" >>"$STUB_LOG"\nexit 1\n' "$privileged" >"$WORK/bin/$privileged"
done
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/calls.log"
unset REQ_LLM_FIXTURES_MODE LIVE REQ_LLM_FIXTURE_RECORD_ROOT REQ_LLM_MODELS REQ_LLM_SAMPLE \
  REQ_LLM_EXCLUDE REQ_LLM_FIXTURE_REPLAY_ROOT REQ_LLM_INCLUDE_RESPONSES REQ_LLM_AGENT_RUNS \
  REQ_LLM_BILLING_MODE REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK

REPO=$WORK/repo
mkdir -p "$REPO/.agents" "$REPO/deps/jason" "$REPO/test/support/fixtures/openai"
cp -R "$SOURCE_AGENTS/." "$REPO/.agents/"
rm -rf "$REPO/.agents/runs" "$REPO/.agents/test"
printf '%%{\n  "jason": {:hex, :jason, "1.4.4"},\n}\n' >"$REPO/mix.lock"
echo '{}' >"$REPO/test/support/fixtures/openai/text.json"
printf '/.agents/runs/\n/deps/\n' >"$REPO/.gitignore"
git -C "$REPO" init -q
git -C "$REPO" -c user.email=t@example.com -c user.name=t add -A
git -C "$REPO" -c user.email=t@example.com -c user.name=t commit -qm init
cd "$REPO" || exit 1

calls() { wc -l <"$STUB_LOG" 2>/dev/null | tr -d ' ' || echo 0; }
mix_calls() { grep -c '^mix ' "$STUB_LOG" 2>/dev/null || true; }
latest() { echo ".agents/runs/$(cat .agents/runs/latest)"; }
run() {
  OUT=$("$@" 2>&1)
  RC=$?
}

: >"$STUB_LOG"
for command in setup resume preflight verify benchmark summarize; do
  run ".agents/$command" --help
  check "$command --help exits 0" test "$RC" -eq 0
  check "$command --help prints usage" grep -q "^Usage: .agents/$command" <<<"$OUT"
done
check "help never starts the VM or Mix" test "$(calls)" -eq 0

run .agents/setup --bogus
check "setup rejects unknown arguments with 64" test "$RC" -eq 64
check "setup rejects arguments before sudo or apt" test "$(calls)" -eq 0

run .agents/verify --bogus
check "verify rejects unknown arguments with 64" test "$RC" -eq 64
run .agents/verify --seed abc
check "verify rejects a non-numeric seed" test "$RC" -eq 64
run .agents/summarize
check "summarize without runs is a usage error" test "$RC" -eq 64

for unsafe in REQ_LLM_FIXTURES_MODE=record LIVE=true REQ_LLM_FIXTURE_RECORD_ROOT=/tmp/stage \
  REQ_LLM_BILLING_MODE=record REQ_LLM_BILLING_MODE=audit REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK=1 \
  REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK=true \
  REQ_LLM_MODELS=openai:gpt-4o REQ_LLM_SAMPLE=1 REQ_LLM_EXCLUDE=x REQ_LLM_FIXTURE_REPLAY_ROOT=/tmp/x; do
  run env "$unsafe" .agents/preflight
  check "preflight rejects $unsafe" test "$RC" -eq 1
  check "preflight names the fix for $unsafe" grep -q "fix: unset ${unsafe%%=*}" <<<"$OUT"
done
run env REQ_LLM_BILLING_MODE=replay REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK=0 .agents/preflight
check "preflight accepts replay billing and disabled fallback" test "$RC" -eq 0
check "preflight never starts Mix" test "$(mix_calls)" -eq 0

run env REQ_LLM_FIXTURES_MODE=record .agents/verify --quick
check "verify fails on unsafe fixture settings" test "$RC" -eq 1
check "unsafe settings stop before Mix" test "$(mix_calls)" -eq 0
check "unsafe run is saved as failed" test "$(json_get "$(latest)/summary.json" status)" = failed
check "tests after a failed preflight are not_run" test "$(json_get "$(latest)/summary.json" steps.1.status)" = not_run
run env REQ_LLM_FIXTURES_MODE=record .agents/verify --quick --seed 42
check "a run stopped by preflight keeps the requested seed" test "$(json_get "$(latest)/summary.json" seed)" = 42

mv deps/jason deps/jason.off
run .agents/preflight
check "preflight reports unfetched packages" grep -q "fix: mix deps.get" <<<"$OUT"
check "unfetched packages fail preflight" test "$RC" -eq 1
mv deps/jason.off deps/jason

run .agents/verify --quick --seed 42
PASS_RUN=$(latest)
check "quick pass exits 0" test "$RC" -eq 0
check "quick pass prints a short verdict" grep -q "quick verify at .*: passed" <<<"$OUT"
check "seed is passed to mix test" grep -q "^mix test --only architecture --trace --seed 42" "$STUB_LOG"
check "Mix runs with replay fixtures and billing and no credential fallback" test "$(sort -u "$STUB_LOG.mode")" = "replay replay 0"
check "executed tests are counted" test "$(json_get "$PASS_RUN/summary.json" steps.1.counts.tests)" = 3
check "summary schema_version is 1" test "$(json_get "$PASS_RUN/summary.json" schema_version)" = 1
check "summary records scope" test "$(json_get "$PASS_RUN/summary.json" scope)" = quick
check "summary records the seed" test "$(json_get "$PASS_RUN/summary.json" seed)" = 42
check "summary records the sha" test "$(json_get "$PASS_RUN/summary.json" sha)" = "$(git rev-parse HEAD)"
check "summary records dirty state" test "$(json_get "$PASS_RUN/summary.json" dirty)" = false
check "summary records the lockfile digest" grep -q '^sha256:' <<<"$(json_get "$PASS_RUN/summary.json" lock_digest)"
check "summary records tool versions" test "$(json_get "$PASS_RUN/summary.json" tools.elixir)" = 1.20.2
check "log paths are relative" test "$(json_get "$PASS_RUN/summary.json" steps.1.log)" = architecture.log
check "duration is recorded" grep -qE '^[0-9]+$' <<<"$(json_get "$PASS_RUN/summary.json" steps.1.duration_ms)"
check "expected rejections are counted separately" test "$(json_get "$PASS_RUN/summary.json" steps.1.counts.expected_rejections)" = 1
check "case identities are saved" grep -q '^ReqLLM.SampleTest: test anthropic tools$' "$PASS_RUN/architecture.cases"
check "excluded cases are not identities" test "$(wc -l <"$PASS_RUN/architecture.cases" | tr -d ' ')" -eq 3
check "recordings stay unchanged" test "$(json_get "$PASS_RUN/summary.json" steps.2.status)" = passed
check "no machine paths in summary" bash -c "! grep -q '$WORK' '$PASS_RUN/summary.json'"

before=$(calls)
run .agents/summarize --json "$PASS_RUN"
check "summarize --json matches the saved summary" test "$OUT" = "$(cat "$PASS_RUN/summary.json")"
run .agents/summarize "$PASS_RUN"
check "summarize of a current pass exits 0" test "$RC" -eq 0
check "summarize does not start Mix or the VM" test "$(calls)" -eq "$before"

cp -R "$PASS_RUN" "$WORK/unfinished"
sed -i.bak '/^complete=/d' "$WORK/unfinished/meta"
run .agents/summarize "$WORK/unfinished"
check "a run that never finished is incomplete" test "$RC" -eq 2
run .agents/summarize --json "$WORK/unfinished"
check "an unfinished run is incomplete in JSON" test "$(json_get <(echo "$OUT") status)" = incomplete

run env STUB_NARROW=1 .agents/verify --quick
check "narrowed sample reports removed case identities" test "$(json_get "$(latest)/summary.json" steps.1.counts.cases_removed)" = 1

run env STUB_MODE=fail .agents/verify --quick
FAIL_RUN=$(latest)
check "a failed test step keeps its real exit code" test "$RC" -eq 7
check "failed run JSON says failed" test "$(json_get "$FAIL_RUN/summary.json" status)" = failed
check "failed step records exit code" test "$(json_get "$FAIL_RUN/summary.json" steps.1.exit_code)" = 7
check "Elixir 1.20 failure counts are parsed" test "$(json_get "$FAIL_RUN/summary.json" steps.1.counts.failed)/$(json_get "$FAIL_RUN/summary.json" steps.1.counts.tests)" = 1/3
run .agents/summarize "$FAIL_RUN"
check "summarize of a failure exits 1" test "$RC" -eq 1
check "summarize names the first failure and log" grep -q "log: $FAIL_RUN/architecture.log" <<<"$OUT"
check "summarize leaves raw failure output in the log" bash -c '! grep -q "1) test" <<<"$1"' _ "$OUT"

run env STUB_MODE=missing .agents/verify --quick
check "missing recording fails" test "$(json_get "$(latest)/summary.json" status)" = failed
check "missing recordings are counted" test "$(json_get "$(latest)/summary.json" steps.1.counts.missing_recordings)" = 1

run env STUB_MODE=empty .agents/verify --quick
check "empty selection is incomplete" test "$(json_get "$(latest)/summary.json" steps.1.status)" = incomplete
check "empty selection exits 2" test "$RC" -eq 2
run .agents/summarize "$(latest)"
check "summarize of an incomplete run exits 2" test "$RC" -eq 2

run env STUB_MODE=noresult .agents/verify --quick
check "a test run without a result line is incomplete" test "$RC" -eq 2

run env STUB_MODE=legacy .agents/verify --quick
check "legacy ExUnit summary is parsed" test "$(json_get "$(latest)/summary.json" steps.1.counts.passed)" = 3

run env STUB_MODE=touch .agents/verify --quick
check "changed recordings fail the run" test "$(json_get "$(latest)/summary.json" steps.2.status)" = failed
git checkout -q -- test/support/fixtures

: >"$STUB_LOG"
run .agents/verify
FULL_RUN=$(latest)
check "full verify passes with passing stubs" test "$RC" -eq 0
check "full verify runs the contract suites" test "$(grep -c '^mix test --only \(contract\|host_contract\)' "$STUB_LOG")" -eq 3
check "full verify runs quality, compile and plumbline in order" test "$(grep -E '^mix (quality|compile|plumbline)' "$STUB_LOG" | tr '\n' ' ')" = "mix quality mix compile --warnings-as-errors mix plumbline.ci "
check "plumbline reports a skipped base lock comparison" grep -q "base lock comparison not run" <<<"$(json_get "$FULL_RUN/summary.json" steps.8.note)"
check "full scope is recorded" test "$(json_get "$FULL_RUN/summary.json" scope)" = full
check "suite command has no stray spaces" test "$(json_get "$FULL_RUN/summary.json" steps.5.command)" = "mix test"

run env STUB_CHECK_RC=1 .agents/verify
check "failed compile skips plumbline" test "$(json_get "$(latest)/summary.json" steps.8.status)" = not_run
run env STUB_ELIXIR=1.19.5 .agents/verify
check "plumbline needs Elixir 1.20" test "$(json_get "$(latest)/summary.json" steps.8.status)" = incomplete

run .agents/benchmark
check "benchmark without the harness is incomplete" test "$RC" -eq 2
check "benchmark names the missing harness" grep -q "bench/planning/run.sh.*#1393" <<<"$(json_get "$(latest)/summary.json" steps.1.note)"
mkdir -p bench/planning
cat >bench/planning/run.sh <<'STUB'
#!/usr/bin/env bash
echo "harness runs=${1:-20} cases=${PLAN_CASES:-all} mode=$REQ_LLM_FIXTURES_MODE" >>"$STUB_LOG.bench"
echo '{}' >"$PLAN_JSON"
echo "# Planning baseline"
exit "${STUB_BENCH_RC:-0}"
STUB
chmod +x bench/planning/run.sh
run env STUB_UNSHARE_RC=1 .agents/benchmark
check "benchmark without namespaces is incomplete" test "$(json_get "$(latest)/summary.json" steps.1.note)" = "needs unprivileged unshare -rnm; see bench/planning/README.md"
check "benchmark does not start the harness without namespaces" test ! -f "$STUB_LOG.bench"
run .agents/benchmark --runs 5 --cases embed,openai_chat
check "benchmark passes with the harness" test "$RC" -eq 0
check "benchmark passes runs, cases and replay mode" test "$(cat "$STUB_LOG.bench")" = "harness runs=5 cases=embed,openai_chat mode=replay"
check "benchmark keeps the harness JSON in the run" test -f "$(latest)/planning_baseline.json"
check "benchmark records the harness command" test "$(json_get "$(latest)/summary.json" steps.1.command)" = "PLAN_CASES=embed,openai_chat bench/planning/run.sh 5"
run env STUB_BENCH_RC=3 .agents/benchmark
check "unstable counts are incomplete" test "$RC" -eq 2
check "incomplete benchmark keeps the harness exit code" test "$(json_get "$(latest)/summary.json" steps.1.exit_code)" = 3
run env STUB_BENCH_RC=4 .agents/benchmark
check "a DNS lookup fails with its exit code" test "$RC" -eq 4
run .agents/benchmark --runs 0
check "benchmark rejects zero runs" test "$RC" -eq 64
rm -rf bench

echo "local edit" >>test/support/fixtures/openai/text.json
run .agents/verify --quick
DIRTY_RUN=$(latest)
check "a dirty pass records dirty" test "$(json_get "$DIRTY_RUN/summary.json" dirty)" = true
run .agents/summarize "$DIRTY_RUN"
check "a dirty pass is current while the tree is unchanged" test "$RC" -eq 0
echo "another edit" >>test/support/fixtures/openai/text.json
run .agents/summarize --json "$DIRTY_RUN"
check "a different dirty tree makes the pass stale" test "$RC" -eq 3
check "a different dirty tree is stale in JSON" test "$(json_get <(echo "$OUT") stale)" = true
git checkout -q -- test/support/fixtures

run .agents/summarize "$PASS_RUN"
check "the clean pass is current again" test "$RC" -eq 0
echo "defmodule New do end" >new_source.ex
run .agents/summarize --json "$PASS_RUN"
check "a new untracked source file makes a pass stale" test "$RC" -eq 3
check "a new untracked source file is stale in JSON" test "$(json_get <(echo "$OUT") stale)" = true
run .agents/summarize --json "$FAIL_RUN"
check "a stale failed run keeps exit 1" test "$RC" -eq 1
check "a stale failed run is marked stale" test "$(json_get <(echo "$OUT") stale)" = true
rm new_source.ex

mkdir -p "$WORK/outside" "$WORK/elsewhere"
echo one >"$WORK/outside/file"
ln -s "$WORK/outside" linked_dir
run .agents/verify --quick
LINK_RUN=$(latest)
check "an untracked directory symlink is hashed without errors" bash -c '! grep -q "Is a directory" <<<"$1"' _ "$OUT"
run .agents/summarize "$LINK_RUN"
check "a pass with an untracked directory symlink is current" test "$RC" -eq 0
echo two >"$WORK/outside/file"
run .agents/summarize "$LINK_RUN"
check "files behind a symlink out of the checkout are not read" test "$RC" -eq 0
ln -sfn "$WORK/elsewhere" linked_dir
run .agents/summarize "$LINK_RUN"
check "a retargeted untracked symlink makes a pass stale" test "$RC" -eq 3
rm linked_dir

echo same >"$WORK/outside/target"
echo same >"$WORK/elsewhere/target"
ln -s "$WORK/outside/target" linked_file
run .agents/verify --quick
FILE_LINK_RUN=$(latest)
run .agents/summarize "$FILE_LINK_RUN"
check "a pass with an untracked file symlink is current" test "$RC" -eq 0
echo changed >"$WORK/outside/target"
run .agents/summarize "$FILE_LINK_RUN"
check "the contents behind a file symlink out of the checkout are not read" test "$RC" -eq 0
echo same >"$WORK/outside/target"
ln -sfn "$WORK/elsewhere/target" linked_file
run .agents/summarize "$FILE_LINK_RUN"
check "retargeting a file symlink to identical contents makes a pass stale" test "$RC" -eq 3
rm linked_file

run .agents/resume
check "resume matches after a passing preflight" grep -q "match the last passing preflight" <<<"$OUT"
echo '  "req": {:hex, :req, "0.5.0"},' >>mix.lock
run .agents/resume
check "resume flags a changed lockfile" grep -q "Stale caches: lock" <<<"$OUT"
check "resume does not fail on stale caches" test "$RC" -eq 0
run .agents/summarize "$PASS_RUN"
check "an old pass is stale for a changed checkout" test "$RC" -eq 3
check "stale pass says so" grep -q "^stale:" <<<"$OUT"

echo "$PASSES passed, $FAILURES failed"
[[ $FAILURES -eq 0 ]]

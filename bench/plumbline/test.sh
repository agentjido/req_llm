#!/usr/bin/env bash
# Offline checks for run.sh, summary.sh and ci_runs.sh with a fake mix and gh.
# shellcheck disable=SC2016,SC2034 # check evaluates its quoted condition later
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
failures=0

mkdir -p "$work/fake" "$work/project"
cat > "$work/fake/mix" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  plumbline)
    for step in ${FAKE_PLAN:-}; do mix "$step"; echo "$step exited $?"; done
    exit "${FAKE_PLUMBLINE_EXIT:-0}" ;;
  compile) sleep 0.2; echo "compiled in ${MIX_ENV:-dev}" ;;
  test) echo "Finished in 1.5 seconds (0.5s async, 1.0s sync)"; mix nested ;;
  nested) echo "nested ran" ;;
  fail) echo "boom" >&2; exit 7 ;;
  crash) kill -9 "$PPID"; sleep 0.2 ;;
esac
EOF
chmod +x "$work/fake/mix"

check() {
  if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi
}

profile() {
  (cd "$work/project" && PATH="$work/fake:$PATH" GITHUB_STEP_SUMMARY="$work/summary.md" \
    "$here/run.sh" > "$work/out" 2> "$work/err")
}

rm -f "$work/summary.md"
FAKE_PLAN="compile test" profile
code=$?
check "passing assessment exits 0" '[[ $code == 0 ]]'
check "command output passes through" 'grep -q "compiled in dev" "$work/out" && grep -q "nested ran" "$work/out"'
check "each top-level command has a row" 'grep -q "^| mix compile | dev | 0 |" "$work/err" && grep -q "^| mix test | dev | 0 |" "$work/err"'
check "nested mix calls are not rows" '! grep -q "^| mix nested" "$work/err"'
check "ExUnit split is reported" 'grep -q "ExUnit async modules | dev | | 0.5 |" "$work/err" && grep -q "ExUnit sync modules | dev | | 1.0 |" "$work/err"'
check "compile time is measured" '[[ $(awk -F" [|] " "/^[|] mix compile /{print \$4}" "$work/err") > 0.1 ]]'
check "step summary is written" 'grep -q "### Plumbline step profile" "$work/summary.md"'

FAKE_PLAN="compile fail" FAKE_PLUMBLINE_EXIT=1 profile
code=$?
check "failing assessment keeps exit 1" '[[ $code == 1 ]]'
check "failed command shows its exit code" 'grep -q "^| mix fail | dev | 7 |" "$work/err" && grep -q boom "$work/out"'
check "Plumbline sees the command's exit code" 'grep -q "fail exited 7" "$work/out"'

FAKE_PLAN="compile crash" profile
code=$?
check "missing end record blocks a pass with exit 3" '[[ $code == 3 ]] && grep -q "no end record" "$work/err"'

FAKE_PLAN="" profile
code=$?
check "empty profile blocks a pass with exit 3" '[[ $code == 3 ]] && grep -q "no mix commands" "$work/err"'

FAKE_PLAN="crash" FAKE_PLUMBLINE_EXIT=1 profile
code=$?
check "incomplete profile keeps Plumbline's failure" '[[ $code == 1 ]]'

cat > "$work/fake/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  */jobs*) cat <<'JSON'
{"id":1,"name":"Plumbline standard","conclusion":"success","created_at":"2026-01-01T00:00:00Z","started_at":"2026-01-01T00:00:05Z","completed_at":"2026-01-01T00:03:05Z","steps":[{"name":"Set up job","started_at":"2026-01-01T00:00:05Z","completed_at":"2026-01-01T00:00:15Z"},{"name":"Assess with Plumbline","started_at":"2026-01-01T00:00:20Z","completed_at":"2026-01-01T00:02:50Z"}]}
{"id":2,"name":"CI / Test","conclusion":"success","created_at":"2026-01-01T00:00:00Z","started_at":"2026-01-01T00:00:30Z","completed_at":"2026-01-01T00:01:31Z","steps":[]}
{"id":3,"name":"CI / Skipped","conclusion":"skipped","created_at":"2026-01-01T00:00:00Z","started_at":"2026-01-01T00:00:10Z","completed_at":"2026-01-01T00:00:09Z","steps":[]}
JSON
  ;;
  *) echo '{"id":42,"head_sha":"abcdef0123","conclusion":"success","run_started_at":"2026-01-01T00:00:00Z"}' ;;
esac
EOF
chmod +x "$work/fake/gh"

runs=$(PATH="$work/fake:$PATH" "$here/ci_runs.sh" 42)
row=$(sed -n 2p <<< "$runs")
check "ci_runs reports queue, wall, minutes and Plumbline" \
  '[[ "$row" == "$(printf "42\tabcdef0\tsuccess\t30\t35\t185\t4\t5\t180\t150\t0")" ]]'

if (( failures > 0 )); then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"

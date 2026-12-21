#!/usr/bin/env bash
# Production code size and compile-graph references for the M1 comparison.
# Offline: reads git-tracked lib/ files and runs `mix xref` (no tests, no network).
# Usage (from anywhere): bench/planning/reference_metrics.sh
# Output: stdout and tmp/bench/planning/reference_metrics.txt (git-ignored)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
logdir="${BENCH_LOG_DIR:-$repo/tmp/bench/planning}"
cd "$repo"
mkdir -p "$logdir"

planning_surface='lib/req_llm/model_input.ex
lib/req_llm/model_operation.ex
lib/req_llm/provider/adapter.ex
lib/req_llm/provider/options.ex
lib/req_llm/provider/options/
lib/req_llm/provider_dispatch.ex
lib/req_llm/request_plan.ex
lib/req_llm/request_plan/
lib/req_llm/router.ex
lib/req_llm/router/
lib/req_llm/runtime.ex
lib/req_llm/timeout_budget.ex'

size() {
  awk '
    function bump(line) { total++; if (line ~ /^[[:space:]]*$/) return; nonblank++
      if (in_doc) { return }
      if (line ~ /^[[:space:]]*#/) return
      code++
      if (line ~ /^[[:space:]]*(def|defp|defmacro|defmacrop)[[:space:](]/) funs++
      if (line ~ /^[[:space:]]*defmodule[[:space:]]/) mods++ }
    FNR == 1 { in_doc = 0 }
    {
      n = gsub(/"""/, "&")
      if (n % 2 == 1) {
        if (!in_doc) { in_doc = 1; bump($0); next } else { in_doc = 0; total++; if ($0 !~ /^[[:space:]]*$/) nonblank++; next }
      }
      bump($0)
    }
    END { printf "files=%d total_lines=%d nonblank_lines=%d code_lines=%d defs=%d modules=%d\n", NR_FILES, total, nonblank, code, funs, mods }
  ' NR_FILES="$1" "${@:2}"
}

echo "# Reference metrics"
echo "commit: $(git rev-parse HEAD) ($(git rev-parse --abbrev-ref HEAD))"
echo "worktree: $(if [ -z "$(git status --porcelain -- lib mix.exs mix.lock)" ]; then echo "lib/mix clean"; else echo "lib/mix DIRTY"; fi)"
echo "elixir: $(elixir --version | tail -1)"
echo "sha256(mix.lock): $(sha256sum mix.lock | cut -d' ' -f1)"
echo

files=$(git ls-files -- 'lib/*.ex' 'lib/**/*.ex')
count=$(echo "$files" | wc -l)
echo "## Production size (lib/**/*.ex, git-tracked)"
echo "definition: code_lines = non-blank lines that are not '#' comments and not inside \"\"\" heredocs (docs, moduledocs); defs = def/defp/defmacro/defmacrop lines"
echo "all of lib: $(size "$count" $files)"
echo
echo "## Planning surface"
surface_files=$(echo "$planning_surface" | while read -r p; do git ls-files -- "$p"; done | sort -u)
sc=$(echo "$surface_files" | wc -l)
echo "planning surface: $(size "$sc" $surface_files)"
for f in $surface_files; do echo "  $f: $(size 1 "$f")"; done
echo
echo "## Compile graph (MIX_ENV=dev, lib only)"
export MIX_ENV=dev
mix compile >/dev/null 2>&1
stats=$(mix xref graph --format stats 2>&1 | sed -n 1,5p)
echo "$stats"
echo "cycles (all edges):"
mix xref graph --format cycles 2>&1 | grep -E "^Cycle of length|No cycles" | sed 's/^/  /'
echo "cycles (compile-connected): $(mix xref graph --format cycles --label compile-connected 2>&1 | grep -E "^Cycle of length|No cycles" | tr '\n' ';')"
dot="$logdir/xref"
mkdir -p "$dot"
for label in compile-connected compile export; do
  mix xref graph --label "$label" --format dot --output "$dot/$label.dot" >/dev/null 2>&1
  echo "edges with label $label: $(grep -c -- '->' "$dot/$label.dot")"
done
mix xref graph --format dot --output "$dot/all.dot" >/dev/null 2>&1
echo "edges, all labels (compile + export + runtime, as listed in the dot graph): $(grep -c -- '->' "$dot/all.dot")"

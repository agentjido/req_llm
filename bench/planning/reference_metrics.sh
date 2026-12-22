#!/usr/bin/env bash
# Production code size and compile-graph references for the M1 comparison.
# Offline: reads git-tracked lib/ files and runs `mix xref` (no tests, no network).
# Usage (from anywhere): bench/planning/reference_metrics.sh
# Fails (non-zero exit) when mix cannot compile or build the graph; it never reads
# graph files left over from an earlier run.
# Output: stdout and tmp/bench/planning/reference_metrics.txt (git-ignored)
set -euo pipefail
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

report() {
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
  mix compile >/dev/null
  stats=$(mix xref graph --format stats)
  echo "$stats" | grep -q '^Tracked files' || { echo "reference_metrics: unexpected mix xref stats output" >&2; exit 1; }
  echo "$stats" | sed -n 1,5p
  cycles=$(mix xref graph --format cycles)
  echo "cycles (all edges):"
  echo "$cycles" | grep -E "^Cycle of length|No cycles" | sed 's/^/  /'
  connected=$(mix xref graph --format cycles --label compile-connected)
  connected_line=$(echo "$connected" | grep -E "^Cycle of length|No cycles" | tr '\n' ';')
  echo "cycles (compile-connected): $connected_line"

  dot="$logdir/xref"
  rm -rf "$dot"
  mkdir -p "$dot"
  for label in compile-connected compile export; do
    mix xref graph --label "$label" --format dot --output "$dot/$label.dot" >/dev/null
    graph_edges "$dot/$label.dot" "edges with label $label"
  done
  mix xref graph --format dot --output "$dot/all.dot" >/dev/null
  graph_edges "$dot/all.dot" "edges, all labels (compile + export + runtime, as listed in the dot graph)"
}

graph_edges() {
  if [ ! -s "$1" ] || ! head -1 "$1" | grep -q '^digraph'; then
    echo "reference_metrics: mix xref did not write a graph to $1" >&2
    exit 1
  fi
  echo "$2: $(grep -c -- '->' "$1" || true)"
}

report | tee "$logdir/reference_metrics.txt"

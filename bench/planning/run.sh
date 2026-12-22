#!/usr/bin/env bash
# Offline planning baseline: replay mode, provider keys unset, isolated network
# namespace with a logging DNS sink (a lookup fails the run).
# Usage (from anywhere): bench/planning/run.sh [runs]       default runs=20, warmup 2
# Env:   PLAN_CASES=substr,substr   measure only cases whose label contains one of them
#        PLAN_JSON=path             where to write the machine-readable result
# Output: tmp/bench/planning/planning_baseline.log and .json (git-ignored)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
logdir="${BENCH_LOG_DIR:-$repo/tmp/bench/planning}"
if ! unshare -rnm true 2>/dev/null; then
  echo "cannot create an isolated network namespace (unshare -rnm); refusing to run without network isolation" >&2
  exit 2
fi
export PLAN_RUNS="${1:-20}"
export PLAN_JSON="${PLAN_JSON:-$logdir/planning_baseline.json}"
"$here/netlog.sh" planning_baseline mix run bench/planning/planning_baseline.exs
rc=$?
sed -n '/^# Planning baseline/,$p' "$logdir/planning_baseline.log"
exit $rc

#!/usr/bin/env bash
# Runs `mix test --only architecture` offline while inotifywait records every
# fixture file opened. Usage: arch_fixture_reads.sh [seed]
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
logdir="${BENCH_LOG_DIR:-$repo/tmp/bench/planning}"
seed="${1:-7319}"
cd "$repo"
mkdir -p "$logdir"
opens="$logdir/arch_opens_seed$seed.txt"
inotifywait -q -m -r -e open --format '%w%f' \
  test/support/fixtures test/support/rejected_fixtures > "$opens" 2>/dev/null &
watcher=$!
sleep 3
REQ_LLM_REPLAY_EVIDENCE=1 "$here/offline.sh" "arch_seed$seed" mix test --only architecture --seed "$seed"
rc=$?
sleep 1
kill "$watcher"
files="$logdir/arch_files_seed$seed.txt"
grep -E '\.json$' "$opens" | sort -u > "$files"
echo "fixture opens (json, total): $(grep -cE '\.json$' "$opens")"
echo "distinct fixture files: $(wc -l < "$files")"
echo "  under test/support/fixtures: $(grep -c '^test/support/fixtures/' "$files")"
echo "  under test/support/rejected_fixtures: $(grep -c '^test/support/rejected_fixtures/' "$files")"
echo "list: $files"
exit $rc

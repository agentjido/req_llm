#!/usr/bin/env bash
# Runs `mix test --only architecture` offline while inotifywait records every
# fixture file opened. Usage: arch_fixture_reads.sh [seed]
#
# Fails when inotifywait is missing, does not finish setting up its watches, dies
# during the run, or records no fixture opens. Its diagnostics are kept in
# <logdir>/arch_inotify_seed<seed>.err.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
logdir="${BENCH_LOG_DIR:-$repo/tmp/bench/planning}"
seed="${1:-7319}"
cd "$repo"
mkdir -p "$logdir"
opens="$logdir/arch_opens_seed$seed.txt"
errlog="$logdir/arch_inotify_seed$seed.err"
files="$logdir/arch_files_seed$seed.txt"

if ! command -v inotifywait >/dev/null 2>&1; then
  echo "arch_fixture_reads: inotifywait is not installed (inotify-tools)" >&2
  exit 2
fi

watcher=""
cleanup() {
  if [ -n "$watcher" ]; then
    kill "$watcher" 2>/dev/null
    wait "$watcher" 2>/dev/null
  fi
}
trap cleanup EXIT

: > "$opens"
inotifywait -m -r -e open --format '%w%f' \
  test/support/fixtures test/support/rejected_fixtures > "$opens" 2> "$errlog" &
watcher=$!
for _ in $(seq 1 300); do
  grep -q 'Watches established' "$errlog" && break
  kill -0 "$watcher" 2>/dev/null || break
  sleep 0.1
done
if ! grep -q 'Watches established' "$errlog" || ! kill -0 "$watcher" 2>/dev/null; then
  echo "arch_fixture_reads: inotifywait did not start; see $errlog" >&2
  cat "$errlog" >&2
  exit 5
fi

REQ_LLM_REPLAY_EVIDENCE=1 "$here/offline.sh" "arch_seed$seed" mix test --only architecture --seed "$seed"
rc=$?
sleep 1
if ! kill -0 "$watcher" 2>/dev/null; then
  echo "arch_fixture_reads: inotifywait died during the run; see $errlog" >&2
  cat "$errlog" >&2
  exit 5
fi
kill "$watcher" 2>/dev/null
wait "$watcher" 2>/dev/null
watcher=""

grep -E '\.json$' "$opens" | sort -u > "$files" || true
total=$(grep -cE '\.json$' "$opens" || true)
echo "fixture opens (json, total): $total"
echo "distinct fixture files: $(wc -l < "$files")"
echo "  under test/support/fixtures: $(grep -c '^test/support/fixtures/' "$files" || true)"
echo "  under test/support/rejected_fixtures: $(grep -c '^test/support/rejected_fixtures/' "$files" || true)"
echo "list: $files"
if [ "$rc" -eq 0 ] && [ "$total" -eq 0 ]; then
  echo "arch_fixture_reads: the architecture run passed but no fixture was opened; the watcher saw nothing" >&2
  exit 6
fi
exit "$rc"

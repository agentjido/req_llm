#!/usr/bin/env bash
# Runs `mix plumbline` unchanged and reports the wall time of each mix command
# it starts. Exits with Plumbline's status. When Plumbline passes but a timing
# record is missing, exits 3 so an incomplete profile cannot pass.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
real=$(command -v mix) || { echo "run.sh: mix is not on PATH" >&2; exit 2; }
if [[ "$real" == "$here/bin/mix" ]]; then
  echo "run.sh: remove $here/bin from PATH first" >&2
  exit 2
fi

dir=$(mktemp -d)
trap 'rm -rf -- "$dir"' EXIT
: > "$dir/events.tsv"

start=$(date +%s%3N)
PLUMBLINE_REAL_MIX="$real" PLUMBLINE_PROFILE_DIR="$dir" PLUMBLINE_PROFILE_DEPTH=0 \
  PATH="$here/bin:$PATH" "$real" plumbline "$@"
code=$?
total=$(( $(date +%s%3N) - start ))

"$here/summary.sh" "$dir" "$total" >&2
profile=$?

if (( code == 0 && profile != 0 )); then
  exit 3
fi
exit "$code"

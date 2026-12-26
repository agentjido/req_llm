#!/usr/bin/env bash
# Prints the step times that bench/plumbline/bin/mix recorded in DIR.
# Usage: summary.sh DIR TOTAL_MS
# Appends a Markdown table to $GITHUB_STEP_SUMMARY when it is set.
# Exits 3 when DIR has no commands or a command has no end record.
set -uo pipefail

dir=${1:?usage: summary.sh DIR TOTAL_MS}
total=${2:?usage: summary.sh DIR TOTAL_MS}
events="$dir/events.tsv"

rows=$(awk -F'\t' -v dir="$dir" -v cwd="$PWD/" '
  $1 == "start" { order[++n] = $2; begin[$2] = $3; env[$2] = $4; cmd[$2] = $5 }
  $1 == "end"   { finish[$2] = $3; code[$2] = $4 }
  END {
    for (i = 1; i <= n; i++) {
      id = order[i]
      label = "mix " cmd[id]
      while ((p = index(label, cwd)) > 0)
        label = substr(label, 1, p - 1) substr(label, p + length(cwd))
      if (!(id in finish)) { printf "missing\t%s\t%s\n", env[id], label; continue }
      detail = ""
      file = dir "/" id
      while ((getline line < file) > 0) {
        if (match(line, /Finished in [0-9.]+ seconds \([0-9.]+s async, [0-9.]+s sync\)/)) {
          found = substr(line, RSTART, RLENGTH)
          gsub(/[^0-9.]+/, " ", found)
          split(found, w, " ")
          detail = w[1] "\t" w[2] "\t" w[3]
        }
      }
      close(file)
      printf "%d\t%s\t%s\t%s\t%s\n", finish[id] - begin[id], code[id], env[id], label, detail
    }
  }' "$events" 2>/dev/null)

if [[ -z "$rows" ]]; then
  echo "Plumbline profile: no mix commands were recorded in $events" >&2
  exit 3
fi

if grep -q '^missing' <<< "$rows"; then
  echo "Plumbline profile: these commands have no end record:" >&2
  grep '^missing' <<< "$rows" | cut -f2- >&2
  exit 3
fi

report=$(awk -F'\t' -v total="$total" '
  function sec(ms) { return sprintf("%.1f", ms / 1000) }
  function pct(ms) { return total > 0 ? sprintf("%.0f%%", 100 * ms / total) : "-" }
  {
    sum += $1
    label = length($4) > 90 ? substr($4, 1, 87) "..." : $4
    printf "| %s | %s | %s | %s | %s |\n", label, $3, $2, sec($1), pct($1)
    if ($5 != "") {
      outside = $1 - 1000 * $5
      printf "| ↳ ExUnit async modules | %s | | %s | %s |\n", $3, sec(1000 * $6), pct(1000 * $6)
      printf "| ↳ ExUnit sync modules | %s | | %s | %s |\n", $3, sec(1000 * $7), pct(1000 * $7)
      printf "| ↳ Outside ExUnit: start, test loading, cover compile, report | %s | | %s | %s |\n", $3, sec(outside), pct(outside)
    }
  }
  END {
    printf "| Plumbline between commands | | | %s | %s |\n", sec(total - sum), pct(total - sum)
    printf "| **Total** | | | **%s** | 100%% |\n", sec(total)
  }' <<< "$rows")

table=$(printf '| Step | MIX_ENV | Exit | Seconds | Share |\n| --- | --- | --- | ---: | ---: |\n%s\n' "$report")

echo "Plumbline step profile"
echo "$table"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  printf '### Plumbline step profile\n\n%s\n' "$table" >> "$GITHUB_STEP_SUMMARY"
fi

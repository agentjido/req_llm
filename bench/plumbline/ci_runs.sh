#!/usr/bin/env bash
# Compares CI workflow runs by queue delay, wall time, runner minutes and the
# Plumbline job. Reads GitHub's job records with gh; starts no jobs.
# Usage: ci_runs.sh RUN_ID... (set REPO=owner/name to read another repository)
set -euo pipefail

repo=${REPO:-agentjido/req_llm}
if (( $# == 0 )); then
  echo "usage: ci_runs.sh RUN_ID..." >&2
  exit 2
fi

rows=()
for id in "$@"; do
  run=$(gh api "repos/$repo/actions/runs/$id")
  jobs=$(gh api --paginate "repos/$repo/actions/runs/$id/jobs?per_page=100" --jq '.jobs[]' | jq -s .)
  rows+=("$(jq -nr --argjson run "$run" --argjson jobs "$jobs" '
    def t: fromdateiso8601;
    def ran: map(select(.conclusion != "skipped" and .started_at != null and .completed_at != null));
    ($jobs | ran) as $ran
    | ($ran | map(.started_at | t) | min) as $first
    | ($ran | map(select(.name == "Plumbline standard")) | first) as $p
    | [
        $run.id,
        $run.head_sha[0:7],
        $run.conclusion,
        ($ran | map((.started_at | t) - (.created_at | t)) | max),
        ($ran | map((.started_at | t) - (.created_at | t)) | add),
        (($ran | map(.completed_at | t) | max) - ($run.run_started_at | t)),
        (($ran | map((.completed_at | t) - (.started_at | t)) | add) / 60 * 10 | round / 10),
        ($ran | map(((.completed_at | t) - (.started_at | t)) / 60 | ceil) | add),
        (if $p then (($p.completed_at | t) - ($p.started_at | t)) else "-" end),
        (if $p then ([$p.steps[] | select(.name | test("Plumbline")) | select(.started_at and .completed_at)
                      | (.completed_at | t) - (.started_at | t)] | add // "-") else "-" end),
        (if $p then (($ran | map(.completed_at | t) | max) - ($p.completed_at | t)) else "-" end)
      ]
    | @tsv')")
done

header="run\tsha\tresult\tmax_queue_s\tsum_queue_s\twall_s\trunner_min\tbilled_min\tplumbline_job_s\tplumbline_step_s\tlast_job_after_plumbline_s"
printf '%b\n' "$header"
printf '%s\n' "${rows[@]}"
printf '%s\n' "${rows[@]}" | awk -F'\t' '
  { n++; for (i = 4; i <= 11; i++) if ($i != "-") { s[i] += $i; c[i]++ } }
  END {
    printf "mean\t\t"
    for (i = 4; i <= 11; i++) printf "\t%s", c[i] ? sprintf("%.1f", s[i] / c[i]) : "-"
    printf "\n"
  }'

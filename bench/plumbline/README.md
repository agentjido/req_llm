# Plumbline step profile

`mix plumbline` runs its checks as separate `mix` commands and prints only their verdicts, so the CI log shows one opaque step of about three minutes. These scripts time each command without changing the assessment, and compare CI runs by queue delay, wall time and runner minutes. They support #1468.

## Run it

```bash
bench/plumbline/run.sh [mix plumbline options]    # assessment plus a step time table on stderr
bench/plumbline/ci_runs.sh RUN_ID...              # compare CI runs; REPO=owner/name for another repository
bench/plumbline/test.sh                           # offline checks with a fake mix and gh
```

`run.sh` runs the real `mix plumbline` with `bin/` first on `PATH`. `bin/mix` records the start, end, exit code and `MIX_ENV` of each `mix` command that Plumbline or a project check starts, passes output and exit status through unchanged, and leaves nested `mix` calls inside those commands to their parent. For a command that runs ExUnit, the table splits ExUnit's async and sync time from the time spent outside ExUnit (start, test loading, cover compilation and the report). In GitHub Actions the table is also added to the job summary. CI runs the assessment through `run.sh`.

`ci_runs.sh` reads job records with `gh` and prints, per run, the longest and summed job queue delay, wall time from run start to the last job, summed runner minutes, minutes billed per job rounded up, the Plumbline job and step time, and how long the last job finished after Plumbline. Skipped jobs are left out. It starts no jobs.

Exit codes for `run.sh`: Plumbline's own status, `2` when `mix` is missing or the shim is already on `PATH`, `3` when Plumbline passed but no command was recorded or a command has no end record. A missing timing record therefore blocks a pass.

The scripts need Bash 5 or GNU `date`, plus `awk`; `ci_runs.sh` also needs `gh` and `jq`.

## Measured result

Base `2c7ea39` includes #1465 (`15b2aeb`) and #1466 (`19d153a`). Local runs used a 4 CPU Linux orb, the same CPU count as the `ubuntu-24.04` runner.

| Step | Seconds | Share |
| --- | ---: | ---: |
| `mix test --cover` through Plumbline | 140.5 | 70% |
| ↳ ExUnit sync modules | 92.5 | 46% |
| ↳ ExUnit async modules | 35.1 | 18% |
| ↳ outside ExUnit (start, cover compile, report) | 12.9 | 6% |
| `mix credo --strict` | 24.8 | 12% |
| `mix dialyzer` | 18.7 | 9% |
| provider replay check (`mix test --include coverage`) | 3.8 | 2% |
| seven other commands | 9.8 | 5% |
| Plumbline between commands | 2.9 | 1% |
| Total | 200.4 | 100% |

- Cover is not the cost. The same suite took 137.9 s without `--cover` (36.9 s async, 101.0 s sync) and 133.8 s with it; cover adds about 12 s of compilation. The time sits in synchronous test modules that wait on deadlines and timeouts, the subject of #1465 and #1469.
- Nothing in the job repeats another job's work. The shared CI test matrix runs without coverage, so this is the only coverage run. Credo and Dialyzer also run in the shared quality jobs, but they belong to the Plumbline standard; dropping them would weaken it.
- Running Credo and Dialyzer beside the coverage run cut the local wall time from about 190 s to 176 s, a 14 s gain, because CPU contention stretched async tests from 36 s to 58 s. Covered lines stayed at 26386 of 28028 and all 8377 tests passed. That gain does not justify changing Plumbline's run order, so the workflow keeps it.
- On the base, Plumbline was the last job in three of the four CI runs after #1466, so its time sets the workflow wall time.

| Run | Event | Wall s | Runner min | Plumbline job s | Plumbline step s |
| --- | --- | ---: | ---: | ---: | ---: |
| [51950473750](https://github.com/agentjido/req_llm/actions/runs/51950473750) | push `19d153a` | 203 | 14.6 | 201 | 185 |
| [51950722451](https://github.com/agentjido/req_llm/actions/runs/51950722451) | pull request | 222 | 15.9 | 218 | 199 |
| [51951242059](https://github.com/agentjido/req_llm/actions/runs/51951242059) | push `2c7ea39` | 187 | 14.5 | 184 | 164 |

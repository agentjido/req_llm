# Kiln CI

The `Kiln / CI` commit status shows the result of a private Kiln job.
During the pilot, Kiln accepts non-forced pushes by the approved account
to `main` and `kiln/verify-ci`. The job checks the exact source commit.
Keep GitHub-hosted checks enabled for pull requests and forks.

Kiln runs the four partitions from the hosted test workflow. Each partition
gets its own build path and temporary directory. The worker retains the Git
objects for `test/support/fixtures`. A cache hit requires the same fixture
tree as a previous successful run. The test must leave that tree clean.

To repeat the check on Linux, start with a clean checkout.

```sh
unset LIVE
export MIX_ENV=test REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay
export REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK=0
mix deps.get --check-locked
mix format --check-formatted
mix compile --warnings-as-errors
bash .github/scripts/test-partitions.sh
git status --porcelain --untracked-files=all -- test/support/fixtures
```

Expect all four partitions to pass and the last command to print nothing.
Do not supply provider credentials or record new fixtures for this check.

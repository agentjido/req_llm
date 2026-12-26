#!/usr/bin/env bash
# The shared workflow has already compiled MIX_ENV=test with warnings as errors.
set -euo pipefail

# Limit CPU contention while four VMs share the public Linux runner.
export ERL_FLAGS="${ERL_FLAGS:-} +S 2"
partitions=4
logs=$(mktemp -d)
dirs=("$logs")
trap 'rm -rf -- "${dirs[@]}"' EXIT
pids=()

for ((i=1; i<=partitions; i++)); do
  # Keep relative priv links valid and isolate the Mix failure manifests.
  build=$(mktemp -d _build/partition.XXXXXXXX)
  dirs+=("$build")
  cp -a _build/test/. "$build/"
  mkdir "$logs/tmp-$i"
  TMPDIR="$logs/tmp-$i" MIX_BUILD_PATH="$PWD/$build" MIX_TEST_PARTITION="$i" \
    mix test --partitions "$partitions" > "$logs/$i.log" 2>&1 &
  pids+=("$!")
done

status=0
for ((i=1; i<=partitions; i++)); do
  wait "${pids[i-1]}" || status=1
  echo "::group::Test partition $i/$partitions"
  cat "$logs/$i.log"
  echo "::endgroup::"
done
exit "$status"

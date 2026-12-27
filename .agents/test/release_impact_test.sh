#!/usr/bin/env bash
# Run from the repository root after .agents/setup, with full history and tags.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

snapshot() {
  git status --porcelain
  git show-ref --tags
  sha256sum mix.exs CHANGELOG.md
}

preview() {
  env -i PATH="$PATH" HOME="$tmp" LANG=C.UTF-8 .agents/release-impact "$@"
}

snapshot > "$tmp/before"
for ref in aa5b9078 2c7ea395; do
  preview --base "$ref" --json > "$tmp/$ref.json"
  preview --base "$ref" > "$tmp/text" 2>&1
  [[ $(wc -l < "$tmp/text") -le 20 ]]
  if grep -qi 'unknown type' "$tmp/text"; then exit 1; fi
  head -5 "$tmp/text" | grep -F 'Current: 1.33.0 (latest tag: v1.33.0)'
  head -5 "$tmp/text" | grep -F "Base: $(jq -r .base.version "$tmp/$ref.json")"
done

jq -e '.base.level == "major" and .base.version == "2.0.0" and
  [.base.drivers[].sha[:8]] == ["3d8f00f0", "d041c2b4", "cb813347"]' "$tmp/2c7ea395.json"
jq -e '.base.level == "minor" and .base.version == "1.34.0" and
  [.base.drivers[].sha[:8]] == ["225840dd", "4daecedf", "f88a3188"]' "$tmp/aa5b9078.json"

title=$(git show -s --format=%s cb813347)
git show -s --format=%b cb813347 > "$tmp/body"
preview --base aa5b9078 --title "$title" --message-file "$tmp/body" --json |
  jq -e --arg title "$title" '.base.version == "1.34.0" and .with_change.version == "2.0.0" and
    (.with_change.drivers[0] | .subject == $title and .bang and .footer)'
sed '/^BREAKING CHANGE:/,/^$/d' "$tmp/body" > "$tmp/plain"
preview --base aa5b9078 --title "${title/!/}" --message-file "$tmp/plain" --json |
  jq -e '.base.version == "1.34.0" and .base == .with_change'
echo 'BREAKING CHANGE: replace the return type' > "$tmp/footer"
preview --base v1.33.0 --title 'fix: change type' --message-file "$tmp/footer" --json |
  jq -e '.base.level == "none" and .with_change.level == "major" and .with_change.drivers[0].footer_counts'
preview --base aa5b9078 --title 'docs: explain the preview' --json | jq -e '.base == .with_change'
preview --base 53fb4aad --title 'fix!: new incompatible change' --json |
  jq -e '.base.level == "minor" and .base.version == "1.34.0" and
    .with_change.level == "major" and .with_change.version == "2.0.0" and
    [.with_change.drivers[].sha] == [null]'
preview --base 53fb4aad --title 'fix: new change' --message-file "$tmp/footer" --json |
  jq -e '.with_change.level == "major" and .with_change.drivers[0].footer_counts'

snapshot > "$tmp/after"
diff -u "$tmp/before" "$tmp/after"

# Run the release oracle only in a disposable local clone, never in the preview.
git clone -q --shared . "$tmp/oracle"
git -C "$tmp/oracle" remote remove origin
if grep -q '^  @version "1.33.0"' mix.exs; then
  export MIX_DEPS_PATH="$PWD/deps" MIX_ENV=dev HEX_OFFLINE=1
  (
    cd "$tmp/oracle"
    git config user.name "Release test"
    git config user.email "test@example.invalid"
    git config commit.gpgsign false
    git config tag.gpgsign false
    snapshot > "$tmp/original"
    mix git_ops.release --yes --dry-run > "$tmp/current"
    grep -Fx 'Your new version is: 1.34.0' "$tmp/current"
    grep -F 'compare/v1.33.0...v1.34.0' "$tmp/current"
    grep -F '(#1493)' "$tmp/current"
    if grep -Eq 'Breaking Changes|#(1457|1458|1460)\)' "$tmp/current"; then exit 1; fi
    if mix git_ops.release --dry-run --override 2.0.0 > "$tmp/invalid" 2>&1; then exit 1; fi
    grep -qF 'Expected a 1.x version' "$tmp/invalid"
    snapshot > "$tmp/verified"
    diff -u "$tmp/original" "$tmp/verified"

    git checkout -q --detach
    git commit --quiet --allow-empty -m 'fix!: another breaking change'
    if mix git_ops.release --dry-run --override 1.34.0 > "$tmp/blocked" 2>&1; then exit 1; fi
    grep -qF 'Resolve the remaining breaking changes' "$tmp/blocked"
    git checkout -q --detach HEAD^

    mix git_ops.release --yes --override 1.34.0+fixture > "$tmp/fixture"
    test "$(git rev-parse HEAD)" = "$(git rev-parse 'v1.34.0+fixture^{commit}')"
    grep -Fq '@version "1.34.0+fixture"' mix.exs
    grep -Fq 'compare/v1.33.0...v1.34.0+fixture' CHANGELOG.md
    test -z "$(git status --porcelain)"
  )
fi

export MIX_DEPS_PATH="$tmp/oracle/deps" MIX_ENV=dev HEX_OFFLINE=1
for ref in aa5b9078 2c7ea395; do
  git -C "$tmp/oracle" checkout -q --detach "$ref"
  (cd "$tmp/oracle" && mix deps.get --only dev --check-locked && mix git_ops.release --dry-run) \
    > "$tmp/dry" 2>&1 || { tail "$tmp/dry"; exit 1; }
  grep -Fx "Your new version is: $(jq -r .base.version "$tmp/$ref.json")" "$tmp/dry"
done

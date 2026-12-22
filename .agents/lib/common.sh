# shellcheck shell=bash
# Shared helpers for the .agents commands. Source this file; do not run it.
# Everything here is plain Bash and Git so --help, resume and summarize work
# without starting Mix.

AGENTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REPO_ROOT=$(cd "$AGENTS_DIR/.." && pwd)
RUNS_DIR=${REQ_LLM_AGENT_RUNS:-$REPO_ROOT/.agents/runs}
SCHEMA_VERSION=1
FIXTURE_DIR=test/support/fixtures
UNSAFE_ENV="LIVE REQ_LLM_FIXTURE_RECORD_ROOT"
SAMPLE_ENV="REQ_LLM_MODELS REQ_LLM_SAMPLE REQ_LLM_EXCLUDE REQ_LLM_FIXTURE_REPLAY_ROOT REQ_LLM_INCLUDE_RESPONSES"

agent_help() {
  sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "$1"
}

handle_help() {
  local script=$1
  shift
  case "${1:-}" in
    -h | --help)
      agent_help "$script"
      exit 0
      ;;
  esac
}

usage_error() {
  echo "$(basename "$0"): $1 (see --help)" >&2
  exit 64
}

now_ms() {
  if [[ -n ${EPOCHREALTIME:-} ]]; then
    local t=${EPOCHREALTIME/[.,]/}
    echo $((10#${t:0:${#t}-3}))
  else
    echo $(($(date +%s) * 1000))
  fi
}

sha256() {
  if command -v sha256sum >/dev/null; then
    sha256sum | cut -c1-64
  else
    shasum -a 256 | cut -c1-64
  fi
}

lock_digest() {
  if [[ -f $REPO_ROOT/mix.lock ]]; then
    echo "sha256:$(sha256 <"$REPO_ROOT/mix.lock")"
  else
    echo "missing"
  fi
}

git_sha() {
  git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown
}

git_dirty() {
  if [[ -n $(git -C "$REPO_ROOT" status --porcelain 2>/dev/null) ]]; then
    echo true
  else
    echo false
  fi
}

# Untracked symlinks are hashed by their target text, as Git stores them, so
# the digest never reads through a link that may leave the checkout.
worktree_digest() {
  local file path
  {
    git -C "$REPO_ROOT" diff HEAD --binary --no-ext-diff 2>/dev/null
    while IFS= read -r -d '' file; do
      path=$REPO_ROOT/$file
      printf '%s\0' "$file"
      if [[ -L $path ]]; then
        printf 'symlink\0%s' "$(readlink "$path")" | sha256
      else
        sha256 <"$path"
      fi
    done < <(git -C "$REPO_ROOT" ls-files --others --exclude-standard -z 2>/dev/null)
  } | sha256
}

offline_env() {
  export REQ_LLM_FIXTURES_MODE=replay REQ_LLM_BILLING_MODE=replay REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK=0
}

tool_versions() {
  command -v elixir >/dev/null || {
    echo "missing missing"
    return
  }
  elixir -e 'otp = Path.join([:code.root_dir(), "releases", System.otp_release(), "OTP_VERSION"]); v = if File.exists?(otp), do: String.trim(File.read!(otp)), else: System.otp_release(); IO.write("#{System.version()} #{v}")' 2>/dev/null ||
    echo "unknown unknown"
}

inputs_fingerprint() {
  local versions
  versions=$(tool_versions)
  echo "elixir=${versions%% *}"
  echo "otp=${versions##* }"
  echo "lock=$(lock_digest)"
  echo "revision=$(git_sha)"
}

fixture_state() {
  git -C "$REPO_ROOT" status --porcelain -- "$FIXTURE_DIR" | sha256
}

fixture_env_problems() {
  local name value
  case "${REQ_LLM_FIXTURES_MODE:-replay}" in
    replay) ;;
    *) echo "REQ_LLM_FIXTURES_MODE=${REQ_LLM_FIXTURES_MODE} is not replay|unset REQ_LLM_FIXTURES_MODE" ;;
  esac
  case "${REQ_LLM_BILLING_MODE:-replay}" in
    replay) ;;
    *) echo "REQ_LLM_BILLING_MODE=${REQ_LLM_BILLING_MODE} is not replay|unset REQ_LLM_BILLING_MODE" ;;
  esac
  case "${REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK:-0}" in
    0 | false | no | off) ;;
    *) echo "REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK=${REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK} can use real credentials|unset REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK" ;;
  esac
  for name in $UNSAFE_ENV; do
    value=${!name:-}
    case "$value" in
      "" | 0 | false) ;;
      *) echo "$name is set and can record or contact providers|unset $name" ;;
    esac
  done
  for name in $SAMPLE_ENV; do
    [[ -n ${!name:-} ]] && echo "$name is set and changes the fixture-guide sample|unset $name"
  done
  return 0
}

new_run_dir() {
  local scope=$1 id
  id="$(date -u +%Y%m%dT%H%M%SZ)-$(git_sha | cut -c1-7)-$scope-$$"
  RUN_DIR="$RUNS_DIR/$id"
  mkdir -p "$RUN_DIR"
  echo "$id" >"$RUNS_DIR/latest"
  local versions
  versions=$(tool_versions)
  {
    echo "schema_version=$SCHEMA_VERSION"
    echo "sha=$(git_sha)"
    echo "dirty=$(git_dirty)"
    echo "worktree=$(worktree_digest)"
    echo "lock_digest=$(lock_digest)"
    echo "elixir=${versions%% *}"
    echo "otp=${versions##* }"
    echo "scope=$scope"
  } >"$RUN_DIR/meta"
  : >"$RUN_DIR/steps"
}

test_counts() {
  local line word count tests="" passed=0 failed=0 skipped=0 excluded=0 invalid=0
  line=$(grep -E '^Result: |^[0-9]+ (doctests?, )?[0-9]* ?tests?, [0-9]+ failures?' "$1" | tail -1)
  [[ -z $line ]] && return 0
  while read -r count word; do
    case "$word" in
      tests | test) tests=$count ;;
      passed) passed=$count ;;
      failed | failures | failure) failed=$count ;;
      skipped) skipped=$count ;;
      excluded) excluded=$count ;;
      invalid) invalid=$count ;;
    esac
  done < <(sed -E 's#[0-9]+/[0-9]+ passed##' <<<"$line" | grep -oE '[0-9]+ [a-z]+')
  if [[ $line =~ ([0-9]+)/([0-9]+)\ passed ]]; then
    passed=${BASH_REMATCH[1]}
    tests=${BASH_REMATCH[2]}
    failed=$((tests - passed - skipped - invalid))
  fi
  [[ -z $tests ]] && tests=$((passed + failed + skipped + invalid))
  [[ $line == Result:* ]] || passed=$((tests - failed - skipped - invalid))
  echo "tests=$tests,passed=$passed,failed=$failed,skipped=$skipped,excluded=$excluded,invalid=$invalid"
}

executed_cases() {
  awk '
    /^[A-Z][A-Za-z0-9_.]* \[test\// { module = $1; next }
    /^  \* / {
      n = split($0, parts, "\r"); entry = parts[n]
      if (entry ~ /\((excluded|skipped)\)/) next
      sub(/^  \* /, "", entry); sub(/ \([0-9.]+m?s\) \[L#[0-9]+\]$/, "", entry); sub(/ \[L#[0-9]+\]$/, "", entry)
      print module ": " entry
    }
  ' "$1" | sort
}

record_step() {
  printf '%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "$@" >>"$RUN_DIR/steps"
}

run_step() {
  local name=$1 kind=$2 display=$3
  shift 3
  local log="$name.log" started rc=0 status counts="" tests
  echo "==> $name: $display"
  started=$(now_ms)
  (cd "$REPO_ROOT" && "$@") >"$RUN_DIR/$log" 2>&1 || rc=$?
  local duration=$(($(now_ms) - started))
  if [[ $kind == test ]]; then
    counts=$(test_counts "$RUN_DIR/$log")
    tests=$(sed -n 's/^tests=\([0-9]*\).*/\1/p' <<<"$counts")
    if [[ -z $counts && $rc -ne 0 ]]; then
      status=failed
    elif [[ -z $counts || $tests == 0 ]]; then
      status=incomplete
    elif [[ $rc -ne 0 ]]; then
      status=failed
    else
      status=passed
    fi
  elif [[ $rc -eq 0 ]]; then
    status=passed
  else
    status=failed
  fi
  STEP_STATUS=$status
  STEP_COUNTS=$counts
  STEP_LOG=$log
  STEP_RC=$rc
  STEP_DURATION=$duration
}

finish_step() {
  local name=$1 display=$2 note=${3:-}
  record_step "$name" "$STEP_STATUS" "$STEP_RC" "$STEP_DURATION" "$display" "$STEP_LOG" "$STEP_COUNTS" "$note"
  echo "    $STEP_STATUS (exit $STEP_RC)${note:+, $note}"
}

skip_step() {
  record_step "$1" "$2" "" 0 "$3" "" "" "$4"
  echo "==> $1: $2 ($4)"
}

run_status() {
  if ! grep -q '^complete=true$' "$1/meta"; then
    echo incomplete
    return
  fi
  awk -F '\037' '
    $2 == "failed" { failed = 1 }
    $2 == "incomplete" || $2 == "not_run" { incomplete = 1 }
    END { print failed ? "failed" : (incomplete || NR == 0 ? "incomplete" : "passed") }
  ' "$1/steps"
}

run_exit_code() {
  local status
  status=$(run_status "$1")
  case "$status" in
    passed) echo 0 ;;
    incomplete) echo 2 ;;
    failed)
      awk -F '\037' '$2 == "failed" { print ($3 ~ /^[1-9][0-9]*$/ ? $3 : 1); exit }' "$1/steps"
      ;;
  esac
}

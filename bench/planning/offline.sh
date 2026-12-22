#!/usr/bin/env bash
# Usage: offline.sh <logname> <command...>
# Runs a command offline: replay env, no provider keys, and (unless NO_NETNS=1)
# inside a fresh network namespace with only loopback up, so any attempted
# provider connection fails instead of reaching the network.
# Logs go to tmp/bench/planning/<logname>.log (git-ignored).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
logdir="${BENCH_LOG_DIR:-$repo/tmp/bench/planning}"
name="$1"; shift
log="$logdir/$name.log"
mkdir -p "$logdir"
cd "$repo"

for v in $(env | cut -d= -f1 | grep -E '(_API_KEY|_SECRET|_TOKEN|ACCESS_KEY|^AWS_|^AZURE_|^GOOGLE_|^OPENAI|^ANTHROPIC|^GEMINI|^XAI|^GROQ|^OPENROUTER|^CEREBRAS|^MISTRAL|^COHERE|^ELEVENLABS|^MINIMAX|^ZENMUX|^VENICE|^LLMAPI|^DEEPSEEK|^TOGETHER|^FIREWORKS|^PERPLEXITY|^HF_|^HUGGINGFACE)' || true); do
  unset "$v"
done
unset LIVE REQ_LLM_MODELS REQ_LLM_SAMPLE REQ_LLM_EXCLUDE REQ_LLM_FIXTURE_REPLAY_ROOT REQ_LLM_RESPONSES_MODEL REQ_LLM_BILLING_RUN REQ_LLM_INCLUDE_RESPONSES PLUMBLINE_BASE_LOCK
export REQ_LLM_FIXTURES_MODE=replay
export REQ_LLM_BILLING_MODE=replay
export REQ_LLM_FIXTURE_ALLOW_CREDENTIAL_FALLBACK=0
export MIX_ENV="${MIX_ENV:-test}"

{
  echo "## cmd: $*"
  echo "## MIX_ENV=$MIX_ENV REQ_LLM_FIXTURES_MODE=$REQ_LLM_FIXTURES_MODE REQ_LLM_REPLAY_EVIDENCE=${REQ_LLM_REPLAY_EVIDENCE:-} NO_NETNS=${NO_NETNS:-0}"
  echo "## start: $(date -u +%FT%TZ)"
} > "$log"
start=$(date +%s.%N)
if [ "${NO_NETNS:-0}" = "1" ]; then
  "$@" >> "$log" 2>&1
else
  unshare -rn bash -c 'ip link set lo up && exec "$@"' _ "$@" >> "$log" 2>&1
fi
rc=$?
end=$(date +%s.%N)
wall=$(echo "$end - $start" | bc)
echo "## exit: $rc wall_seconds: $wall" >> "$log"
echo "$name exit=$rc wall=${wall}s log=$log"
exit $rc

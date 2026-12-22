#!/usr/bin/env bash
# Runs a command in an isolated network + mount namespace where only loopback
# exists, /etc/resolv.conf points at a local DNS sink that logs every lookup
# and answers NXDOMAIN, and /etc/hosts only maps localhost. Any attempt to
# reach a provider host shows up in <logdir>/<name>.dns.log and cannot connect.
#
# The run fails closed:
#   2  the namespace, loopback or resolver mounts could not be set up
#   4  the command succeeded but the sink recorded a lookup
#   5  the sink did not become ready, or died while the command ran
# Usage: netlog.sh <name> <command...>   (env as in offline.sh)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
logdir="${BENCH_LOG_DIR:-$repo/tmp/bench/planning}"
name="$1"; shift
mkdir -p "$logdir"
dnslog="$logdir/$name.dns.log"
: > "$dnslog"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
inner=$(cat <<'INNER'
set -u
logger_pid=""
cleanup() {
  if [ -n "$logger_pid" ]; then
    kill "$logger_pid" 2>/dev/null
    wait "$logger_pid" 2>/dev/null
  fi
}
trap cleanup EXIT
setup_failed() {
  echo "netlog: $1" >&2
  exit 2
}
ip link set lo up || setup_failed "could not bring up loopback"
printf 'nameserver 127.0.0.1\noptions attempts:1 timeout:1\n' > "$SCRATCH/resolv.conf"
printf '127.0.0.1 localhost\n::1 localhost\n' > "$SCRATCH/hosts"
mount --bind "$SCRATCH/resolv.conf" /etc/resolv.conf || setup_failed "could not mount resolv.conf"
mount --bind "$SCRATCH/hosts" /etc/hosts || setup_failed "could not mount hosts"
python3 -I "$HERE/dns_logger.py" "$DNSLOG" "$SCRATCH/ready" 2>"$SCRATCH/logger.err" &
logger_pid=$!
for _ in $(seq 1 50); do
  [ -e "$SCRATCH/ready" ] && break
  kill -0 "$logger_pid" 2>/dev/null || break
  sleep 0.1
done
if [ ! -e "$SCRATCH/ready" ] || ! kill -0 "$logger_pid" 2>/dev/null; then
  echo "netlog: the DNS sink did not start" >&2
  cat "$SCRATCH/logger.err" >&2
  exit 5
fi
"$@"
rc=$?
if ! kill -0 "$logger_pid" 2>/dev/null; then
  echo "netlog: the DNS sink died while the command ran; lookups may be missing" >&2
  cat "$SCRATCH/logger.err" >&2
  exit 5
fi
exit "$rc"
INNER
)
HERE="$here" DNSLOG="$dnslog" SCRATCH="$scratch" NO_NETNS=1 "$here/offline.sh" "$name" \
  unshare -rnm --propagation private bash -c "$inner" _ "$@"
rc=$?
lookups=$(wc -l < "$dnslog")
echo "dns lookups: $lookups (distinct: $(sort -u "$dnslog" | wc -l))"
sort "$dnslog" | uniq -c | sort -rn | head -40
if [ "$rc" -eq 0 ] && [ "$lookups" -ne 0 ]; then
  echo "the run attempted $lookups hostname lookups; the baseline must stay offline" >&2
  rc=4
fi
exit "$rc"

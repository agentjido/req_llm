#!/usr/bin/env bash
# Runs a command in an isolated network + mount namespace where only loopback
# exists, /etc/resolv.conf points at a local DNS sink that logs every lookup
# and answers NXDOMAIN, and /etc/hosts only maps localhost. Any attempt to
# reach a provider host shows up in <logdir>/<name>.dns.log and cannot connect.
# Exits 4 when the sink recorded a lookup and the command otherwise succeeded.
# Usage: netlog.sh <name> <command...>   (env as in offline.sh)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
logdir="${BENCH_LOG_DIR:-$repo/tmp/bench/planning}"
name="$1"; shift
mkdir -p "$logdir"
dnslog="$logdir/$name.dns.log"
: > "$dnslog"
inner=$(cat <<'INNER'
set -u
ip link set lo up
tmp=$(mktemp -d)
printf 'nameserver 127.0.0.1\noptions attempts:1 timeout:1\n' > "$tmp/resolv.conf"
printf '127.0.0.1 localhost\n::1 localhost\n' > "$tmp/hosts"
mount --bind "$tmp/resolv.conf" /etc/resolv.conf
mount --bind "$tmp/hosts" /etc/hosts
python3 -I "$HERE/dns_logger.py" "$DNSLOG" &
sleep 0.5
"$@"
rc=$?
kill %1
exit $rc
INNER
)
HERE="$here" DNSLOG="$dnslog" NO_NETNS=1 "$here/offline.sh" "$name" \
  unshare -rnm --propagation private bash -c "$inner" _ "$@"
rc=$?
lookups=$(wc -l < "$dnslog")
echo "dns lookups: $lookups (distinct: $(sort -u "$dnslog" | wc -l))"
sort "$dnslog" | uniq -c | sort -rn | head -40
if [ "$rc" -eq 0 ] && [ "$lookups" -ne 0 ]; then
  echo "the run attempted $lookups hostname lookups; the baseline must stay offline" >&2
  rc=4
fi
exit $rc

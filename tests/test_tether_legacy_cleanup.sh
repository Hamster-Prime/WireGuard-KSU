#!/bin/sh
# Exercise actual detached pids, /proc identity and revocation without TUN/root.
# shellcheck disable=SC2034,SC2154
set -e
repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '$0=="case \"$1\" in" {exit} /^load_status_strings$/ {next} {print}' "$repo/wgksu" > "$tmp/lib"
# shellcheck disable=SC1091
. "$tmp/lib"
wg_data=$tmp; log_file=$tmp/log
cc -Wall -Werror -x c -o "$tmp/wgksu-proxy" - <<'EOF'
#include <stdlib.h>
#include <unistd.h>
int main(void) {
  const char *lease = getenv("WGKSU_PROXY_LEASE");
  if (!lease || !getenv("WGKSU_PROXY_TOKEN")) return 1;
  if (write(1, "READY\n", 6) != 6) return 1;
  for (int i=0; i<1000 && !access(lease,F_OK); i++) usleep(20000);
  return 0;
}
EOF
if tether_proxy_tracked; then exit 1; fi
tether_proxy_retire
dir=$tmp/.tether6proxy
[ ! -d "$dir" ]
mkdir -m 700 "$dir"
p=$dir/ncm0
echo old > "$p.lease"
boot=$(cat /proc/sys/kernel/random/boot_id)
WGKSU_PROXY_LEASE="$p.lease" WGKSU_PROXY_TOKEN=old "$tmp/wgksu-proxy" -tun wgp612 -wg wg0 -down ncm0 -source fdee::2 -prefix 240e:12::/64 -mtu 1352 > "$p.ready" &
pid=$!
i=0; while [ ! -s "$p.ready" ] && [ "$i" -lt 20 ]; do sleep 0.05; i=$((i + 1)); done
grep -q READY "$p.ready"
birth=$(tether_proxy_birth "$pid")
printf '%s\n' "$pid $birth $boot old wgp612 ncm0 wg0 fdee::2 240e:12::/64 1352" > "$p.state"
tether_proxy_owned "$p.state"
# Even a corrupted journal pointing to this shell must not signal it.
birth=$(tether_proxy_birth "$$")
printf '%s\n' "$$ $birth $boot old wgp615 other0 wg0 fdee::2 fd01::/64 1352" > "$dir/other0.state"
if tether_proxy_owned "$dir/other0.state"; then exit 1; fi
tether_proxy_retire
wait "$pid" || :
if tether_proxy_tracked; then exit 1; fi
[ ! -d "$dir" ]
echo 'legacy transport worker migration cleanup passed.'

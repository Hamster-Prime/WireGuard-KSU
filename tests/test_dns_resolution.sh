#!/bin/sh
set -e
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' 0 1 2 15
awk '$0 == "case \"$1\" in" {exit} /^case "\${1:-}" in$/ {exit} {print}' "$repo_dir/wgksu" > "$work/lib"
# shellcheck disable=SC1091
. "$work/lib"
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "endpoint lookup has a five-second deadline"
cat > "$work/slow-resolver" <<'SCRIPT'
echo began > "$2"
exec sleep 20
SCRIPT
lookup_deadline=$(($(date +%s) + 5))
export lookup_deadline
rc=0
endpoint_lookup sh "$work/slow-resolver" test "$work/began" >/dev/null 2>&1 || rc=$?
[ "$rc" = 124 ] || [ "$rc" = 143 ] || fail "resolver had no timeout ($rc)"
[ -f "$work/began" ] || fail "deadline test never reached resolver"

echo "endpoint re-resolution pins exactly one answer before publishing it"
wg_data="$work/data"
log_file="$wg_data/error.log"
reresolve_log="$wg_data/reresolve.log"
WG=mock_wg
export wg_data log_file reresolve_log WG
mkdir "$wg_data" "$wg_data/run"
cat > "$wg_data/wg0.conf" <<'CFG'
[Interface]
PrivateKey = dummy
[Peer]
PublicKey = peer+one=
Endpoint = mobile.invalid:5555
CFG
printf '4 192.0.2.1\n' > "$wg_data/endpoint-routes.wg0"
iface_running() { return 0; }
acquire_endpoint_routes_lock() { return 0; }
release_endpoint_routes_lock() { return 0; }
get_underlay_default_route() { echo '30 - wlan0'; }
resolve_host() {
  echo query >> "$work/events"
  echo 192.0.2.2
}
# shellcheck disable=SC2317,SC2329
ip() {
  case "$*" in
    '-4 route show table main 192.0.2.2/32') : ;;
    '-4 route replace 192.0.2.2/32 dev wlan0') echo pinned >> "$work/events" ;;
    '-4 route del 192.0.2.1/32') echo removed-old >> "$work/events" ;;
    '-4 route del 192.0.2.2/32') echo rollback-new >> "$work/events" ;;
    *) fail "unexpected ip $*" ;;
  esac
}
mock_wg() {
  case "$1:$3" in
    show:endpoints)
      if [ -f "$work/updated" ]; then printf 'peer+one=\t192.0.2.2:5555\n'
      else printf 'peer+one=\t192.0.2.1:5555\n'; fi ;;
    set:peer)
      grep -q '^pinned$' "$work/events" || fail "wg endpoint changed before pinning"
      [ "$mode" != reject ] || return 1
      : > "$work/updated"
      echo updated >> "$work/events" ;;
    *) fail "unexpected wg $*" ;;
  esac
}
mode=success
reresolve_dns_locked wg0 >/dev/null
[ "$(grep -c '^query$' "$work/events")" = 1 ] || fail "endpoint was resolved twice"
grep -qx '4 192.0.2.2' "$wg_data/endpoint-routes.wg0" || fail "new endpoint not journaled"
grep -qx removed-old "$work/events" || fail "old route not removed"

echo "failed wg endpoint updates roll back newly created physical routes"
mode=reject
rm "$work/updated"
: > "$work/events"
printf '4 192.0.2.1\n' > "$wg_data/endpoint-routes.wg0"
if reresolve_dns_locked wg0 >/dev/null; then fail "hid a rejected endpoint update"; fi
grep -qx rollback-new "$work/events" || fail "new route left after wg rejected update"
grep -qx '4 192.0.2.1' "$wg_data/endpoint-routes.wg0" || fail "old journal changed on rejection"

echo "active strict DNS resolves domain endpoints through the physical resolver bypass"
: > "$wg_data/run/dns-active"
rm -f "$work/updated" "$work/underlay-query"
: > "$work/events"
mode=success
printf '4 192.0.2.1\n' > "$wg_data/endpoint-routes.wg0"
# The production helper installs a temporary physical resolver exception. Use
# a deterministic stub here so this unit test does not depend on iptables or
# Android resolver binaries.
resolve_host_via_underlay() {
  : > "$work/underlay-query"
  echo 192.0.2.2
}
reresolve_dns_locked wg0 >/dev/null
[ -f "$work/underlay-query" ] || fail "physical resolver bypass was not used"
[ -f "$work/updated" ] || fail "endpoint was not updated from physical resolver"

echo "Android default-table selection prefers current priority 31000 over stale 22000"
ip() {
  [ "$1" = -4 ] && [ "$2" = rule ] || return 1
  cat <<'RULES'
0: from all lookup local
22000: from all fwmark 0x0/0xffff uidrange 10000-19999 lookup app_only
22000: from all fwmark 0x0/0xffff iif lo lookup stale_wifi
31000: from all fwmark 0x0/0xffff iif lo lookup active_mobile
RULES
}
[ "$(get_android_default_table 4)" = active_mobile ] || fail "did not prefer active 31000 default-network table"

echo "unknown transport is encoded as an empty Binder transport array"
service() {
  printf '%s\n' "$*" > "$work/service.args"
  echo 'Result: Parcel(00000000 00000000)'
}
sdk=34
export sdk
dnsresolver_set_servers 100 10.0.0.1 - - -1 1 wlan0 || fail "unknown transport resolver config failed"
grep -q 'i32 0' "$work/service.args" || fail "missing empty transport array size"
if grep -q 'i32 -1' "$work/service.args"; then fail "passed unknown transport -1 to binder"; fi
dnsresolver_set_servers 100 10.0.0.1 - - 99 1 wlan0 || fail "unsupported transport resolver config failed"
grep -q 'i32 0' "$work/service.args" || fail "missing empty transport array for unsupported type"
if grep -q 'i32 99' "$work/service.args"; then fail "passed unsupported transport 99 to binder"; fi

echo "failed readback retains injected DNS journal for subsequent recovery"
boot=$(cat /proc/sys/kernel/random/boot_id)
underlay_dns_state_file="$work/underlay_dns.injected"
wg_data="$work/data"
mkdir -p "$wg_data"
printf 'v2 100 %s wlan0 8.8.8.8 - 10.0.0.1 -\n' "$boot" > "$underlay_dns_state_file"
getprop() { [ "$1" = ro.build.version.sdk ] && echo 34; }
physical_dns_networks() { echo '100 wlan0 9.9.9.9 - 1 1'; }
dumpsys() {
  [ "$1" = dnsresolver ] || return 0
  cat <<'DNS_DUMP'
NetId: 100
  DNS servers:
    9.9.9.9 <no stats>
  Interface names: [wlan0]
DNS_DUMP
}
restore_underlay_dns || fail "restore failed unexpectedly on inconsistent readback"
[ -s "$underlay_dns_state_file" ] || fail "discarded restore journal despite inconsistent resolver readback"
grep -q '^v2 100 ' "$underlay_dns_state_file" || fail "did not preserve pending netId journal row"
echo "all endpoint DNS resolution tests passed"

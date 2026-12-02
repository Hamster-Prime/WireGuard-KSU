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
mkdir "$wg_data"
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
reresolve_dns_locked wg0 >/dev/null
grep -qx rollback-new "$work/events" || fail "new route left after wg rejected update"
grep -qx '4 192.0.2.1' "$wg_data/endpoint-routes.wg0" || fail "old journal changed on rejection"
echo "all endpoint DNS resolution tests passed"

#!/bin/sh
# shellcheck disable=SC2016 # single-quoted bodies are run by "$test_shell" -c

set -eu
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
# Run product scripts under the shell being tested (defaults to sh).
test_shell=${WGKSU_TEST_SHELL:-sh}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' 0 1 2 15
module_data="$tmp/data"
mkdir -p "$module_data"

# Run the real cleanup script against a temporary path by substituting only
# its data-directory literal; absent Android tools naturally become no-ops.
sed "s|/data/adb/wireguard|$module_data|g" "$repo_dir/uninstall.sh" > "$tmp/uninstall.sh"

printf 'keep\n' > "$module_data/dns.foo.conf"
printf 'keep\n' > "$module_data/mtu.bar.conf"
printf 'remove\n' > "$module_data/dns.dns.foo"
printf 'remove\n' > "$module_data/mtu.mtu.bar"
printf 'keep orphan\n' > "$module_data/dns.unowned"
printf 'keep orphan\n' > "$module_data/mtu.unowned"

runtime=".boot_autostart.lock .boot_autostart.done
autotunnel.pid notifwatch.pid autotunnel.pid.identity notifwatch.pid.identity
autotunnel.pid.identity.tmp.42 notifwatch.pid.identity.stop.43 notifwatch.pid.claim.44
autotunnel.pid.claim.lock autotunnel.pid.claim.42
.autotunnel_wake.pid .autotunnel_wake.pid.tmp.45 .reresolve_last.wg0
.companion_install_retry .companion_install_failure_logged .companion_install.lock
.legacy_companion_checked .companion_pending.apk .companion_pending.apk.tmp.46 .notification_state
.notification_blocked .notification_blocked_retry .notif_start_err.47 .notif-events.48"
for name in $runtime; do printf '12345\n' > "$module_data/$name"; done
for lock in notifwatch.pid.claim.lock autotunnel.pid.claim.lock.reap.42.1; do
  mkdir "$module_data/$lock"
  touch "$module_data/$lock/owner"
done
touch "$module_data/notification" "$module_data/reresolve.wg0"
SIGNALS="$tmp/signals" "$test_shell" -c 'kill() { echo "$*" >> "$SIGNALS"; }; . "$1"' sh "$tmp/uninstall.sh"
for name in $runtime notifwatch.pid.claim.lock autotunnel.pid.claim.lock.reap.42.1; do
  [ ! -e "$module_data/$name" ] || { echo "retained $name" >&2; exit 1; }
done
[ ! -e "$tmp/signals" ] || { echo "uninstall signalled stale PID" >&2; exit 1; }
[ -f "$module_data/notification" ] && [ -f "$module_data/reresolve.wg0" ]

[ -f "$module_data/dns.foo.conf" ] || { echo 'uninstall removed dns.* config' >&2; exit 1; }
[ -f "$module_data/mtu.bar.conf" ] || { echo 'uninstall removed mtu.* config' >&2; exit 1; }
[ ! -e "$module_data/dns.dns.foo" ] || { echo 'uninstall retained owned DNS runtime state' >&2; exit 1; }
[ ! -e "$module_data/mtu.mtu.bar" ] || { echo 'uninstall retained owned MTU runtime state' >&2; exit 1; }
[ -f "$module_data/dns.unowned" ] || {
  echo 'uninstall removed unowned DNS wildcard-matching file' >&2
  exit 1
}
[ -f "$module_data/mtu.unowned" ] || {
  echo 'uninstall removed unowned wildcard-matching files' >&2
  exit 1
}
echo 'uninstall preserves config files matching former wildcard patterns'

#!/bin/sh

set -eu
repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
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

sh "$tmp/uninstall.sh"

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

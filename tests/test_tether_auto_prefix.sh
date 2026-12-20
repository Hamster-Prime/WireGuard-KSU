#!/bin/sh
# Fresh IPv4-only installs must not plan prefixes, process even valid old
# declarations, or invoke an RA helper at startup or teardown.
# shellcheck disable=SC2034,SC2317
set -e
repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '$0=="case \"$1\" in" {exit} /^load_status_strings$/ {next} {print}' "$repo/wgksu" > "$tmp/lib"
# shellcheck disable=SC1091
. "$tmp/lib"
wg_data=$tmp; tunnels=wg0; downs=ncm0
echo 'ncm0 fd77:11::/64' > "$wg_data/tether6-ra.wg0"
echo 'fd77:11::/64' > "$wg_data/tether6.wg0"
cat > "$wg_data/wgksu-ra" <<'MOCK'
#!/bin/sh
touch "${0%/*}/unexpected-call"
MOCK
chmod 700 "$wg_data/wgksu-ra"
ip() { touch "$tmp/unexpected-call"; return 1; }
tether_ra_retire
[ ! -e "$tmp/unexpected-call" ]
[ ! -e "$tmp/tether.ra.owned" ]
[ ! -e "$tmp/tether6-auto.ncm0" ]
echo 'fresh installs ignore legacy IPv6 declarations; no prefix or RA setup'

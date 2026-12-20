#!/bin/sh
# Upgrade a live IPv6 configuration from a previous release, without root.
# shellcheck disable=SC2034,SC2317
set -e
repo=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
awk '$0=="case \"$1\" in" {exit} /^load_status_strings$/ {next} {print}' "$repo/wgksu" > "$tmp/lib"
# shellcheck disable=SC1091
. "$tmp/lib"
wg_data=$tmp; log_file=$tmp/log
journal="$tmp/tether.ra.owned"; boot=$(cat /proc/sys/kernel/random/boot_id)
net=fd77:11::/64; addr=fd77:11::1/64
log="$tmp/actions"; export log
cat > "$tmp/wgksu-ra" <<'MOCK'
#!/bin/sh
echo "withdraw $*" >> "$log"
MOCK
chmod 700 "$tmp/wgksu-ra"
ip() {
  case "$*" in
    'link show dev ncm0') echo '32: ncm0: <UP> mtu 1500' ;;
    'link show dev ap0') echo '28: ap0: <UP> mtu 1500' ;;
    '-6 addr show dev ncm0') echo '    inet6 240e:1::1/64 scope global' ;;
    '-6 -o addr show') printf '32: ncm0 inet6 %s scope global\n' "$addr" ;;
    '-6 route show table all') printf '%s dev ncm0 table 97 metric 4242\n' "$net" ;;
    "-6 route del $net dev ncm0 table 97 metric 4242") echo del-route >> "$log" ;;
    "-6 addr del $addr dev ncm0") [ ! -f "$tmp/reject-delete" ] || return 1; echo del-address >> "$log" ;;
    *) echo "unexpected ip $*" >&2; return 1 ;;
  esac
}
cat > "$journal" <<ROWS
# $boot
addr wg0 ncm0 $net $addr 32
route wg0 ncm0 $net $addr 32
adv wg0 ncm0 $net $addr 32
adv wg0 ap0 fd99::/64 fd99::1/64 54
ROWS
# Never send RAs to a recreated link; leave Android's own router alone.
touch "$tmp/reject-delete"
if tether_ra_retire; then echo 'lost failed address deletion' >&2; exit 1; fi
grep -q '^addr ' "$journal"
[ "$(cat "$log")" = "withdraw -iface ncm0 -prefix $net -withdraw -keep-router" ]
rm "$tmp/reject-delete"
tether_ra_retire
[ ! -f "$journal" ]
[ "$(cat "$log")" = "$(printf 'withdraw -iface ncm0 -prefix %s -withdraw -keep-router\ndel-address\ndel-route' "$net")" ]
# Reboot may reuse ifindices: never send packets or delete Android resources.
printf '# other-boot\naddr wg0 ncm0 %s %s 32\n' "$net" "$addr" > "$journal"
: > "$log"
tether_ra_retire
[ ! -s "$log" ] && [ ! -f "$journal" ]
echo 'legacy RA withdrawal, partial cleanup retry and boot/ifindex ownership passed'

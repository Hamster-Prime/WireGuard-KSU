#!/system/bin/sh
# Cleanup on module uninstall
# Note: /data/adb/wireguard is kept to preserve user configs

# Uninstall runs during boot. A PID left by the previous boot can now
# belong to a system service. Only discard the worker claims and state.
wg_data=/data/adb/wireguard
rm -f "$wg_data/.boot_autostart.lock" "$wg_data/.boot_autostart.done"
for pidf in "$wg_data/autotunnel.pid" "$wg_data/notifwatch.pid"; do
  rm -f "$pidf" "$pidf.identity" "$pidf.identity."* "$pidf.claim."[0-9]*
  # flock leaves a file, the mkdir fallback can leave an owner directory.
  rm -rf "$pidf.claim.lock" "$pidf.claim.lock.reap."*
done
rm -f "$wg_data"/.autotunnel_wake.pid "$wg_data"/.autotunnel_wake.pid.tmp.* \
  "$wg_data"/.reresolve_last.* "$wg_data"/.notif_start_err.* \
  "$wg_data"/.notification_blocked* "$wg_data"/.companion_install_retry \
  "$wg_data"/.companion_install_failure_logged "$wg_data"/.companion_install.lock \
  "$wg_data"/.legacy_companion_checked "$wg_data"/.companion_pending.apk.tmp.*

# remove status bar notification companion app cleanly
if command -v am >/dev/null 2>&1; then
  am broadcast --user 0 -n io.github.pengdingkang.wireguardksu.status/.StatusReceiver -a io.github.pengdingkang.wireguardksu.status.CANCEL >/dev/null 2>&1 || true
  am broadcast --user 0 -n com.wireguard.ksu.status/.StatusReceiver -a com.wireguard.ksu.status.CANCEL >/dev/null 2>&1 || true
fi
if command -v pm >/dev/null 2>&1; then
  pm uninstall io.github.pengdingkang.wireguardksu.status >/dev/null 2>&1 || true
  pm uninstall com.wireguard.ksu.status >/dev/null 2>&1 || true
fi

# stop all interfaces cleanly (including endpoint routes and IPv4/IPv6 policy rules)
# Revoke private relay leases even if the manager itself is missing. The
# workers watch these files and close their nonpersistent TUN on removal.
rm -f /data/adb/wireguard/.tether6proxy/*.lease
if [ -f /data/adb/wireguard/wgksu ]; then
  WGKSU_NO_DAEMON=1 WGKSU_NO_NOTIF=1 sh /data/adb/wireguard/wgksu stop >/dev/null 2>&1
fi

# fallback cleanup if wgksu was unavailable
for conf in /data/adb/wireguard/*.conf; do
  [ -f "$conf" ] || continue
  iface=$(basename "$conf" .conf)
  ip link set "$iface" down 2>/dev/null
  ip link del "$iface" 2>/dev/null
done
ip -4 rule del from all lookup main pref 1 2>/dev/null
ip -6 rule del from all lookup main pref 1 2>/dev/null

# Also release a saved DNS policy if configs were deleted before uninstall.
if [ -f /data/adb/wireguard/wgksu ]; then
  sh /data/adb/wireguard/wgksu recover-dns >/dev/null 2>&1
  sh /data/adb/wireguard/wgksu recover-tether >/dev/null 2>&1
fi
# Recover the preference even if the installed script was removed.
offload_backup=/data/adb/wireguard/tether_offload.backup
if [ -f "$offload_backup" ] && [ "$(settings get global tether_offload_disabled 2>/dev/null)" = 1 ]; then
  case "$(cat "$offload_backup")" in
    null) settings delete global tether_offload_disabled >/dev/null && rm -f "$offload_backup" ;;
    0) settings put global tether_offload_disabled 0 >/dev/null && rm -f "$offload_backup" ;;
  esac
fi
# Private DNS is a persistent Android preference (even if the daemon is gone).
pd_backup=/data/adb/wireguard/private_dns.backup
if [ -f "$pd_backup" ] && [ "$(settings get global private_dns_mode 2>/dev/null)" = off ]; then
  case "$(cat "$pd_backup")" in
    null) settings delete global private_dns_mode >/dev/null && rm -f "$pd_backup" ;;
    hostname|opportunistic) settings put global private_dns_mode "$(cat "$pd_backup")" >/dev/null && rm -f "$pd_backup" ;;
  esac
fi

# clean up any leftover global DNS redirect rules
for ipt in iptables ip6tables; do
  command -v "$ipt" >/dev/null 2>&1 || continue
  for spec in filter:FORWARD:WGKSU_TETHER_FWD nat:PREROUTING:WGKSU_TETHER_PRE nat:POSTROUTING:WGKSU_TETHER_POST; do
    table=${spec%%:*}; pair=${spec#*:}; hook=${pair%:*}; chain=${pair#*:}
    n=0; while [ "$n" -lt 16 ] && "$ipt" -w 3 -t "$table" -D "$hook" -j "$chain" 2>/dev/null; do n=$((n + 1)); done
    "$ipt" -w 3 -t "$table" -F "$chain" 2>/dev/null || true
    "$ipt" -w 3 -t "$table" -X "$chain" 2>/dev/null || true
  done
  n=0; while [ "$n" -lt 16 ] && "$ipt" -w 3 -t nat -D OUTPUT -j WGKSU_DNS 2>/dev/null; do n=$((n + 1)); done
  n=0; while [ "$n" -lt 16 ] && "$ipt" -w 3 -t nat -D POSTROUTING -j WGKSU_DNS_POST 2>/dev/null; do n=$((n + 1)); done
  "$ipt" -w 3 -t nat -F WGKSU_DNS 2>/dev/null || true
  "$ipt" -w 3 -t nat -X WGKSU_DNS 2>/dev/null || true
  "$ipt" -w 3 -t nat -F WGKSU_DNS_POST 2>/dev/null || true
  "$ipt" -w 3 -t nat -X WGKSU_DNS_POST 2>/dev/null || true
  n=0; while [ "$n" -lt 16 ] && "$ipt" -w 3 -t filter -D OUTPUT -j WGKSU_DNS_BLOCK 2>/dev/null; do n=$((n + 1)); done
  "$ipt" -w 3 -t filter -F WGKSU_DNS_BLOCK 2>/dev/null || true
  "$ipt" -w 3 -t filter -X WGKSU_DNS_BLOCK 2>/dev/null || true
  n=0; while [ "$n" -lt 16 ] && "$ipt" -w 3 -t mangle -D POSTROUTING -j WGKSU_MSS 2>/dev/null; do n=$((n + 1)); done
  "$ipt" -w 3 -t mangle -F WGKSU_MSS 2>/dev/null || true
  "$ipt" -w 3 -t mangle -X WGKSU_MSS 2>/dev/null || true
done
nft_mark=/data/adb/wireguard/tether.nft6
if [ -f "$nft_mark" ] && command -v nft >/dev/null 2>&1; then
  nft_tables=$(nft list tables ip6 2>/dev/null) && {
    if ! printf '%s\n' "$nft_tables" | grep -Fxq 'table ip6 wgksu_tether6' ||
        nft delete table ip6 wgksu_tether6; then rm -f "$nft_mark"; fi
  }
fi
tether_journal=/data/adb/wireguard/tether.rules
if [ -f "$tether_journal" ]; then
  while read -r family prefix table; do
    case "$family:$prefix" in 4:*|6:*) ;; *) continue ;; esac
    case "${table:-}" in
      ''|*[!0-9]*) ;;
      *)
        if [ "$table" -gt 255 ] && [ -x /data/adb/wireguard/wgksu-policy ]; then
          /data/adb/wireguard/wgksu-policy policy "-$family" rule del pref 0 to "$prefix" lookup "$table" 2>/dev/null || true
          continue
        fi ;;
    esac
    ip "-$family" rule del pref 0 to "$prefix" lookup "${table:-97}" 2>/dev/null || true
  done < "$tether_journal"
fi
rm -f /data/adb/wireguard/tether.active "$tether_journal" "$tether_journal.tmp" /data/adb/wireguard/tether.[46].filter /data/adb/wireguard/tether.[46].nat
rm -f /data/adb/wireguard/tether6-auto.*
rm -f /data/adb/wireguard/.dns-pending /data/adb/wireguard/dns.active /data/adb/wireguard/manual_pause.*
# Remove per-interface runtime state only for interfaces that have an actual
# config. Broad dns.* / mtu.* globs also match valid config files named
# `dns.*` or `mtu.*`, which must survive module removal.
for conf in /data/adb/wireguard/*.conf; do
  [ -f "$conf" ] || continue
  iface=$(basename "$conf" .conf)
  rm -f "/data/adb/wireguard/dns.$iface" "/data/adb/wireguard/mtu.$iface"
done

# remove fallback binaries (keep configs)
rm -f /data/adb/wireguard/wg
rm -f /data/adb/wireguard/wgksu
rm -f /data/adb/wireguard/wgksu-ra
rm -f /data/adb/wireguard/wgksu-proxy /data/adb/wireguard/wgksu-policy /data/adb/wireguard/tether-l3-plan.sh /data/adb/wireguard/tether-check.sh
rm -f /data/adb/wireguard/wgksu-status.apk /data/adb/wireguard/.companion_pending.apk \
  /data/adb/wireguard/.notif-hook.sh /data/adb/wireguard/.companion_ver
rm -f /data/adb/wireguard/.notification_state /data/adb/wireguard/.notification_state.tmp.* /data/adb/wireguard/.notif-events.*

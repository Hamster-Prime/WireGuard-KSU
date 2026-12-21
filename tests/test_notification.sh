#!/bin/sh
# shellcheck disable=SC2030,SC2031 # Boot replay fixture isolates PATH from daemon tests.

set -eu
WGKSU_TEST_LOCALE=zh-CN
export WGKSU_TEST_LOCALE

repo_dir=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd)
test_tmp=$(mktemp -d)
test_data="$test_tmp/data"
test_module="$test_tmp/modules/WireGuard-KSU"
test_bin="$test_tmp/bin"
test_state="$test_tmp/state"
test_notif_dir="$test_tmp/app_files"
test_wgksu="$test_tmp/wgksu"
notif_daemon_pid=""
notif_poll_pid=""

cleanup() {
  if [ -f "$test_state/inotify.pid" ]; then
    kill "$(cat "$test_state/inotify.pid")" 2>/dev/null || true
  fi
  [ -z "$notif_poll_pid" ] || kill "$notif_poll_pid" 2>/dev/null || true
  if [ -n "$notif_daemon_pid" ]; then
    kill "$notif_daemon_pid" 2>/dev/null || true
    wait "$notif_daemon_pid" 2>/dev/null || true
  fi
  rm -rf "$test_tmp"
}
trap cleanup 0 1 2 15

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "$test_data" "$test_module/companion" "$test_bin" "$test_state/ifaces" "$test_notif_dir"
cp -R "$repo_dir/translations" "$test_module/"
# The APK is built at package time, not committed. A nonempty fixture is
# sufficient here because these shell tests validate install/update plumbing.
printf 'test companion APK fixture\n' > "$test_module/companion/wgksu-status.apk"
cp "$repo_dir/tests/helpers/busybox" "$test_bin/busybox"
chmod 755 "$test_bin/busybox"

cat > "$test_data/wg" <<'EOF'
#!/bin/sh
state="$WGKSU_TEST_STATE"
cmd="${1:-}"
shift || true
case "$cmd" in
  setconf) cp "$2" "$state/ifaces/$1.wgconf" ;;
  set) : ;;
  show)
    if [ "${1:-}" = "interfaces" ]; then
      for f in "$state/ifaces"/*.up; do [ -f "$f" ] && basename "$f" .up; done
      exit 0
    fi
    case "${2:-}" in
      allowed-ips) printf 'pub0\t0.0.0.0/0 ::/0\n' ;;
      endpoints) printf 'pub0\t198.51.100.10:51820\n' ;;
    esac
    ;;
esac
EOF
chmod 755 "$test_data/wg"

cat > "$test_bin/ip" <<'EOF'
#!/bin/sh
state="$WGKSU_TEST_STATE"
family=4
case "${1:-}" in
  -4) family=4; shift ;;
  -6) family=6; shift ;;
  -o)
    [ "${2:-} ${3:-}" = 'link show' ] || exit 1
    printf '1: lo: <LOOPBACK,UP> mtu 65536\n'
    [ ! -f "$state/ifaces/wg0.up" ] || printf '10: wg0: <UP> mtu 1420\n'
    exit 0
    ;;
esac
obj="${1:-}"; shift || true
case "$obj" in
  link)
    act="${1:-}"; shift || true
    case "$act" in
      show)
        [ -f "$state/ifaces/$1.exists" ] || exit 1
        mtu=$(cat "$state/ifaces/$1.mtu" 2>/dev/null || echo 1420)
        printf '10: %s: <UP> mtu %s\n' "$1" "$mtu"
        ;;
      add) : > "$state/ifaces/$1.exists" ;;
      set)
        iface="$1"; shift || true
        case "${1:-}" in
          up) : > "$state/ifaces/$iface.up" ;;
          down) rm -f "$state/ifaces/$iface.up" ;;
          mtu) printf '%s\n' "${2:-1420}" > "$state/ifaces/$iface.mtu" ;;
        esac
        ;;
      del) rm -f "$state/ifaces/$1.exists" "$state/ifaces/$1.up" "$state/ifaces/$1.addr4" "$state/ifaces/$1.addr6" ;;
    esac
    ;;
  addr)
    act="${1:-}"; shift || true
    case "$act" in
      add)
        if [ "$family" = "6" ]; then
          printf '    inet6 %s scope global %s\n' "$1" "$3" >> "$state/ifaces/$3.addr6"
        else
          printf '    inet %s scope global %s\n' "$1" "$3" >> "$state/ifaces/$3.addr4"
        fi
        ;;
      show)
        iface=""
        for a in "$@"; do
          case "$a" in dev|scope|global) ;; *) iface="$a"; break ;; esac
        done
        cat "$state/ifaces/$iface.addr${family}" 2>/dev/null || true
        ;;
    esac
    ;;
  route)
    act="${1:-}"; shift || true
    mf="$state/routes${family}.main"
    case "$act" in
      show)
        if [ "$family" = "6" ] && [ "${1:-}" = "table" ] && [ "${2:-}" = "main" ] &&
            [ "${3:-}" = "::/0" ]; then
          # Kernel's IPv6 default isn't in main (it is in Android's net table).
          exit 0
        elif [ "${1:-}" = "table" ] && [ "${2:-}" = "wlan0" ]; then
          [ "$family" = "4" ] && printf 'default via 192.168.1.1 dev wlan0\n'
          [ "$family" = "6" ] && printf 'default via fe80::1 dev wlan0\n'
        elif [ "${1:-}" = "table" ] && [ "${2:-}" = "main" ]; then
          shift 2
          [ -f "$mf" ] || exit 0
          [ -n "${1:-}" ] && grep -E "^(${1}|${1%/*}) " "$mf" || cat "$mf"
        fi
        ;;
      replace|add)
        dst="$1"; shift || true
        touch "$mf"
        grep -v -E "^(${dst}|${dst%/*}) " "$mf" > "$mf.tmp" || true
        printf '%s %s\n' "$dst" "$*" >> "$mf.tmp"
        mv "$mf.tmp" "$mf"
        ;;
      del)
        [ -f "$mf" ] || exit 0
        grep -v -E "^(${1}|${1%/*}) " "$mf" > "$mf.tmp" || true
        mv "$mf.tmp" "$mf"
        ;;
    esac
    ;;
  rule)
    act="${1:-}"; shift || true
    case "$act" in
      show)
        printf '0:\tfrom all lookup local\n'
        table=wlan0
        [ "$(cat "$state/transport" 2>/dev/null)" != mobile ] || table=rmnet1
        printf '22000:\tfrom all fwmark 0x0/0xffff iif lo lookup %s\n' "$table"
        ;;
    esac
    ;;
esac
EOF

cat > "$test_bin/pm" <<'EOF'
#!/bin/sh
state="$WGKSU_TEST_STATE"
printf 'pm %s\n' "$*" >> "$state/pm.log"
case "$1" in
  path)
    if [ "${2:-}" = "--user" ]; then
      [ "$3" = 0 ] || exit 1
      shift 2
    fi
    case "$2" in
      me.weishu.kernelsu) [ "${WGKSU_TEST_PM_HIDE_MANAGER:-0}" != 1 ] || exit 1; echo "package:/data/app/me.weishu.kernelsu/base.apk"; exit 0 ;;
      com.wireguard.ksu.status) [ -f "$state/legacy-companion.installed" ] && echo "package:/data/app/com.wireguard.ksu.status/base.apk" && exit 0; exit 1 ;;
      io.github.pengdingkang.wireguardksu.status) [ -f "$state/companion.installed" ] && echo "package:/data/app/io.github.pengdingkang.wireguardksu.status/base.apk" && exit 0; exit 1 ;;
      *) exit 1 ;;
    esac
    ;;
  install)
    : > "$state/companion.installed"
    exit 0
    ;;
  uninstall)
    [ "$2" != com.wireguard.ksu.status ] || rm -f "$state/legacy-companion.installed"
    exit 0
    ;;
  grant) exit 0 ;;
esac
EOF

cat > "$test_bin/am" <<'EOF'
#!/bin/sh
if [ "${1:-}" = start ]; then
  printf '%s\t%s\n' "$(readlink /proc/$$/fd/0)" "$*" >> "$WGKSU_TEST_STATE/am-stdin.log"
fi
printf 'am %s\n' "$*" >> "$WGKSU_TEST_STATE/am.log"
if [ "${1:-}" = broadcast ]; then
  if [ -f "$WGKSU_TEST_STATE/no-ack" ]; then echo 'Broadcast completed: result=0'
  else echo 'Broadcast completed: result=7135'; fi
  exit 0
fi
if [ "${WGKSU_TEST_CUSTOM_MANAGER:-0}" = 1 ] && [ "${1:-}" = start ]; then
  case " $* " in
    *" -n org.hidden.control/.ui.custom.WebUIActivity "*) exit 0 ;;
    *) echo "SecurityException: Permission Denial: not exported" >&2; exit 0 ;;
  esac
fi
case " $* " in
  *" --activity-new-task "*)
    echo "java.lang.IllegalArgumentException: Unknown option: --activity-new-task" >&2
    exit 1
    ;;
esac
if [ "${WGKSU_TEST_FAIL_ALL_COMP:-0}" = "1" ] && [ "${1:-}" = "start" ]; then
  case " $* " in
    *" -n "*)
      echo "SecurityException: Permission Denial: not exported" >&2
      exit 0
      ;;
  esac
fi
if [ "${WGKSU_TEST_FAIL_FIRST_AM:-0}" = "1" ] && [ "${1:-}" = "start" ]; then
  case " $* " in
    *" me.weishu.kernelsu/.ui.webui.WebUIActivity "*)
      echo "Error type 3: Activity class {me.weishu.kernelsu/me.weishu.kernelsu.ui.webui.WebUIActivity} does not exist." >&2
      exit 0
      ;;
  esac
fi
exit 0
EOF

cat > "$test_bin/appops" <<'EOF'
#!/bin/sh
printf 'appops %s\n' "$*" >> "$WGKSU_TEST_STATE/appops.log"
exit 0
EOF

cat > "$test_bin/cmd" <<'EOF'
#!/bin/sh
if [ "${WGKSU_TEST_CUSTOM_MANAGER:-0}" = 1 ] && [ "$1" = package ] && [ "$2" = query-activities ]; then
  printf '    org.hidden.control/.MainActivity\n'
  exit 0
fi
if [ "$1" = "wifi" ] && [ "$2" = "status" ]; then
  printf 'Wifi is enabled\nWifi is connected to "%s"\n' "${WGKSU_TEST_WIFI_SSID:-Coffee_Guest}"
fi
EOF

cat > "$test_bin/dumpsys" <<'EOF'
#!/bin/sh
case "$1" in
  connectivity)
    printf 'connectivity\n' >> "$WGKSU_TEST_STATE/dumpsys.log"
    case "$(cat "$WGKSU_TEST_STATE/transport" 2>/dev/null || echo wifi)" in
      wifi)
        printf 'Active default network: 100\n'
        printf 'NetworkAgentInfo{network{100} ni{[type: WIFI[], state: CONNECTED/CONNECTED]} lastValidated 100 lp{InterfaceName: wlan0} nc{[ Transports: WIFI Capabilities: INTERNET&NOT_VPN&VALIDATED ]}}\n'
        ;;
      mobile)
        printf 'Active default network: 101\n'
        printf 'NetworkAgentInfo{network{101} ni{MOBILE[LTE] CONNECTED} lp{InterfaceName: rmnet1} nc{[ Transports: CELLULAR Capabilities: INTERNET&NOT_VPN&VALIDATED ]}}\n'
        ;;
      none) printf 'Active default network: none\n' ;;
    esac
    ;;
  dnsresolver) exec "$(dirname "$0")/render-resolver" ;;
  package)
    if [ "${2:-}" = "me.weishu.kernelsu" ]; then
      printf '  Activity Resolver Table:\n    me.weishu.kernelsu/.ui.custom.WebUIActivity filter 1234\n'
    elif [ "${WGKSU_TEST_CUSTOM_MANAGER:-0}" = 1 ] && [ "${2:-}" = org.hidden.control ]; then
      printf '  Activity Resolver Table:\n    org.hidden.control/.ui.custom.WebUIActivity filter 5678\n'
    fi
    ;;
  deviceidle) : ;;
esac
EOF



for bin in iptables ip6tables iptables-restore ip6tables-restore; do
  cp "$repo_dir/tests/helpers/mock-xtables.py" "$test_bin/$bin"
done

cp "$repo_dir/tests/helpers/mock-resolver.py" "$test_bin/service"
cp "$repo_dir/tests/helpers/render-resolver.py" "$test_bin/render-resolver"
cp "$repo_dir/tests/helpers/mock-settings" "$test_bin/settings"

chmod 755 "$test_bin/"*

sed -e "s|^wg_data=.*|wg_data=\"$test_data\"|" \
    -e "s|^wg_module=.*|wg_module=\"$test_module\"|" \
    "$repo_dir/wgksu" > "$test_wgksu"
chmod 755 "$test_wgksu"

run_wgksu() {
  PATH="$test_bin:$PATH" \
    WGKSU_SELF="$test_wgksu" \
    WGKSU_NO_DAEMON=1 \
    WGKSU_NOTIF_DIR="$test_notif_dir" \
    WGKSU_TEST_STATE="$test_state" \
    WGKSU_TEST_LOCALE=zh-CN \
    WGKSU_TEST_WIFI_SSID="${WGKSU_TEST_WIFI_SSID:-Coffee_Guest}" \
    sh "$test_wgksu" "$@"
}

cat > "$test_state/dumpsys.dnsresolver" <<'DNS'
NetId: 100
  No DNS servers defined
  Interface names: [wlan0]
NetId: 101
  No DNS servers defined
  Interface names: [rmnet1]
DNS

cat > "$test_data/wg0.conf" <<'EOF'
[Interface]
PrivateKey = priv0
Address = 10.10.10.4/32, fd42::2/128
DNS = 10.10.10.1

[Peer]
PublicKey = pub0
Endpoint = 198.51.100.10:51820
AllowedIPs = 0.0.0.0/0, ::/0
EOF

# Model Android's existing underlay default route; full-tunnel AllowedIPs must
# be represented by split /1 routes rather than replacing that route.
printf 'default via 192.168.1.1 dev wlan0\n' > "$test_state/routes4.main"
printf 'default via fe80::1 dev wlan0\n' > "$test_state/routes6.main"

echo "1. Starting wg0 auto-installs companion APK, grants POST_NOTIFICATIONS, and broadcasts running state"
run_wgksu start wg0 >/dev/null
[ "$(run_wgksu notification status)" = "0" ] || fail "notifications should default to disabled"
[ ! -f "$test_state/companion.installed" ] || fail "default-disabled notifications installed companion"
touch "$test_state/legacy-companion.installed"
run_wgksu notification enable
grep -q 'com.wireguard.ksu.status.CANCEL' "$test_state/am.log" || fail "legacy notification was not cancelled"
grep -q '^pm uninstall com.wireguard.ksu.status$' "$test_state/pm.log" || fail "legacy companion was not uninstalled"
[ ! -f "$test_state/legacy-companion.installed" ] || fail "legacy companion mock remains installed"
grep -q 'pm install -r -g .*wgksu-status.apk' "$test_state/pm.log" || fail "companion APK was not auto-installed"
grep -q 'pm grant io.github.pengdingkang.wireguardksu.status android.permission.POST_NOTIFICATIONS' "$test_state/pm.log" || fail "POST_NOTIFICATIONS not granted"
grep -q 'io.github.pengdingkang.wireguardksu.status.UPDATE.*--es state running.*--es iface wg0.*--es ip4 10.10.10.4.*--es ip6 fd42::2.*--es dns 10.10.10.1' "$test_state/am.log" || fail "missing running notification broadcast: $(cat "$test_state/am.log")"

echo "1b. Companion updates with the same APK length are detected by content"
install_count=$(grep -c '^pm install' "$test_state/pm.log")
apk_size=$(wc -c < "$test_module/companion/wgksu-status.apk")
printf 'Q' | dd of="$test_module/companion/wgksu-status.apk" bs=1 count=1 conv=notrunc 2>/dev/null
[ "$(wc -c < "$test_module/companion/wgksu-status.apk")" = "$apk_size" ] || fail "APK fixture length changed"
run_wgksu notification sync
[ "$(grep -c '^pm install' "$test_state/pm.log")" -gt "$install_count" ] || fail "same-length companion update was skipped"

echo "1c. Same status across reboot: wait for unlock and retry dropped broadcasts until acknowledged"
(
  export WGKSU_TEST_STATE="$test_state" WGKSU_NO_DAEMON=1 WGKSU_NOTIF_DIR="$test_notif_dir"
  PATH="$test_bin:$PATH"
  export PATH
  export busybox="$test_bin/busybox"
  awk '$0=="case \"$1\" in" {exit} {print}' "$test_wgksu" > "$test_tmp/notif-lib"
  # shellcheck disable=SC1091
  . "$test_tmp/notif-lib"
  # Keep the payload identical throughout this test; exercise actual boot
  # cache, ordered-broadcast and backoff code with deterministic services.
  # shellcheck disable=SC2317,SC2329
  load_status_strings() { export status_locale=zh; }
  # shellcheck disable=SC2317,SC2329,SC2034
  detect_network_state() { net_transport=mobile; net_sim_slot=unknown; }
  # shellcheck disable=SC2317,SC2329
  primary_iface_name() { echo wg0; }
  # shellcheck disable=SC2317,SC2329
  iface_running() { return 1; }
  # shellcheck disable=SC2317,SC2329
  get_notif_block_label() { :; }
  # shellcheck disable=SC2317,SC2329
  getprop() { [ "$1" != sys.user.0.ce_available ] || echo "$ce"; }
  ce=true
  sync_status_notification "" initial
  notif_state_file="$test_data/.notification_state"
  sed '1s/.*/previous-boot/' "$notif_state_file" > "$test_tmp/old-state"
  cp "$test_tmp/old-state" "$notif_state_file"
  : > "$test_state/am.log"
  ce=false
  sync_status_notification "" changed
  [ ! -s "$test_state/am.log" ] || fail "UPDATE sent before unlock"
  ce=true
  : > "$test_state/no-ack"
  turn=0
  while [ "$(wc -l < "$test_state/am.log")" -lt 7 ]; do
    turn=$((turn+1)); [ "$turn" -lt 100 ] || fail "gave up retrying unchanged state"
    sync_status_notification "" changed
  done
  [ "$turn" -gt 7 ] || fail "missing backoff on lost deliveries"
  cmp -s "$test_tmp/old-state" "$notif_state_file" || fail "cached result=0 as delivered"
  rm "$test_state/no-ack"
  while cmp -s "$test_tmp/old-state" "$notif_state_file"; do
    turn=$((turn+1)); [ "$turn" -lt 130 ] || fail "did not retry after service recovered"
    sync_status_notification "" changed
  done
  [ "$(wc -l < "$test_state/am.log")" = 8 ] || fail "wrong number of actual deliveries"
  sync_status_notification "" changed
  [ "$(wc -l < "$test_state/am.log")" = 8 ] || fail "duplicate replay after ACK"
)

echo "2. Notification one-tap STOP stops wg0 and updates notification to stopped"
: > "$test_state/am.log"
printf 'stop\n' > "$test_notif_dir/action.req"
run_wgksu notif-handle
[ ! -f "$test_state/ifaces/wg0.up" ] || fail "one-tap stop did not stop wg0"
grep -q 'io.github.pengdingkang.wireguardksu.status.UPDATE.*--es state stopped' "$test_state/am.log" || fail "missing stopped broadcast after one-tap stop"

echo "3. Notification one-tap START on blacklisted Wi-Fi refuses start and sends Toast explanation"
cat > "$test_data/autotunnel.wg0" <<'EOF'
AUTOTUNNEL_ENABLED=1
WIFI_MODE=exclude
MOBILE_SIM1=on
MOBILE_SIM2=off
EOF
printf 'Home_5G\n' > "$test_data/autotunnel.wg0.ssids"
: > "$test_state/am.log"
printf 'start\n' > "$test_notif_dir/action.req"
WGKSU_TEST_WIFI_SSID="Home_5G" run_wgksu notif-handle
[ ! -f "$test_state/ifaces/wg0.up" ] || fail "one-tap start bypassed Wi-Fi blacklist!"
grep -q -- '--es toast .*已拒绝启动' "$test_state/am.log" || fail "missing refusal toast in broadcast: $(cat "$test_state/am.log")"

echo "3b. Notification one-tap STOP with Auto-Tunnel sets paused state, and RESUME-AUTO clears pause & resumes"
WGKSU_TEST_WIFI_SSID="Coffee_Guest" run_wgksu start wg0 >/dev/null
: > "$test_state/am.log"
printf 'stop\n' > "$test_notif_dir/action.req"
WGKSU_TEST_WIFI_SSID="Coffee_Guest" run_wgksu notif-handle
[ ! -f "$test_state/ifaces/wg0.up" ] || fail "notification stop did not stop wg0"
[ -f "$test_data/manual_pause.wg0" ] || fail "notification stop did not set manual_pause.wg0"
grep -q 'io.github.pengdingkang.wireguardksu.status.UPDATE.*--es state paused' "$test_state/am.log" || fail "notification did not broadcast paused state: $(cat "$test_state/am.log")"
: > "$test_state/am.log"
printf 'resume-auto\n' > "$test_notif_dir/action.req"
WGKSU_TEST_WIFI_SSID="Home_5G" run_wgksu notif-handle
[ ! -f "$test_data/manual_pause.wg0" ] || fail "notification resume-auto did not clear manual_pause.wg0"
grep -q -- '--es toast 已恢复网络自动启停' "$test_state/am.log" || fail "missing resume toast: $(cat "$test_state/am.log")"

echo "4. Notification one-tap OPEN-PANEL launches KernelSU WebUIActivity directly with module ID"
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
run_wgksu notif-handle
grep -q 'am start --user 0 -n me.weishu.kernelsu/.ui.webui.WebUIActivity -d ksu://webui?id=WireGuard-KSU --es id WireGuard-KSU' "$test_state/am.log" || fail "open-panel did not launch KernelSU WebUIActivity: $(cat "$test_state/am.log")"

echo "4a. Failure to enumerate the installed manager must not block a working direct WebUI launch"
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_PM_HIDE_MANAGER=1 run_wgksu notif-handle
grep -q 'am start --user 0 -n me.weishu.kernelsu/.ui.webui.WebUIActivity' "$test_state/am.log" ||
  fail "explicit WebUI launch was skipped because package discovery failed"

echo "4b. OPEN-PANEL detects am start Error: (exit 0) and falls back to exact WebUIActivity from dumpsys package"
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_FAIL_FIRST_AM=1 run_wgksu notif-handle
grep -q 'am start --user 0 -n me.weishu.kernelsu/.ui.custom.WebUIActivity' "$test_state/am.log" || fail "open-panel did not fall back to exact dumpsys WebUIActivity: $(cat "$test_state/am.log")"

echo "4c. OPEN-PANEL falls back to KernelSU intent_token ksu://webui deeplink when direct WebUIActivity fails"
mkdir -p "$test_tmp/prefs/me.weishu.kernelsu/shared_prefs"
cat > "$test_tmp/prefs/me.weishu.kernelsu/shared_prefs/settings.xml" <<'EOF'
<?xml version='1.0' encoding='utf-8' standalone='yes' ?>
<map>
    <string name="intent_token">deadbeef0123456789</string>
</map>
EOF
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_FAIL_ALL_COMP=1 WGKSU_KSU_PREFS_ROOT="$test_tmp/prefs" run_wgksu notif-handle
grep -q 'am start --user 0 -a android.intent.action.VIEW -d ksu://webui?id=WireGuard-KSU&token=deadbeef0123456789 -p me.weishu.kernelsu' "$test_state/am.log" || fail "open-panel did not fall back to intent_token deeplink: $(cat "$test_state/am.log")"

echo "4d. If all WebUI launches fail, report the failure instead of opening the manager home"
cat > "$test_bin/monkey" <<'EOF'
#!/bin/sh
touch "$WGKSU_TEST_STATE/monkey.called"
EOF
chmod +x "$test_bin/monkey"
: > "$test_state/am.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_FAIL_ALL_COMP=1 WGKSU_KSU_PREFS_ROOT="$test_tmp/no-manager-link" run_wgksu notif-handle
[ ! -e "$test_state/monkey.called" ] || fail "manager home launched instead of module WebUI"
grep -q -- '--es toast .*无法打开控制面板' "$test_state/am.log" || fail "missing actionable WebUI failure"
echo "4e. Indented query results discover a custom manager with no known package keyword"
: > "$test_state/am.log"
: > "$test_state/am-stdin.log"
printf 'open-panel\n' > "$test_notif_dir/action.req"
WGKSU_TEST_CUSTOM_MANAGER=1 WGKSU_KSU_PREFS_ROOT="$test_tmp/no-manager-link" run_wgksu notif-handle
grep -q 'am start --user 0 -n org.hidden.control/.ui.custom.WebUIActivity ' "$test_state/am.log" ||
  fail "indented query-activities output did not discover the custom manager"
grep -q '^/dev/null[[:space:]]start --user 0 -n org.hidden.control/.ui.custom.WebUIActivity ' "$test_state/am-stdin.log" ||
  fail "dynamic manager launch inherited discovery input instead of /dev/null: $(cat "$test_state/am-stdin.log")"
if grep -q -- '--es toast .*无法打开控制面板' "$test_state/am.log"; then
  fail "successful custom manager launch was reported as failed"
fi

echo "5. Status polling refreshes handoffs while the tunnel lock is held, and refreshes stopped/offline state"
rm -f "$test_data/autotunnel.wg0" "$test_data/manual_pause.wg0"
run_wgksu start wg0 >/dev/null
tail -n 1 "$test_state/am.log" | grep -q -- '--es state running.*--es net Wi-Fi' ||
  fail "expected Wi-Fi notification before handoff"

# Advance only the status poller's three-second cadence. Keep the real CLI,
# network detection and broadcasts, and hold the tunnel transaction lock so
# accidental dependencies on route repair/DNS would time out this test.
status_watch_runner="$test_tmp/test-status-watch"
cat > "$status_watch_runner" <<'EOF'
status_watch_tick=0
# Inspect exactly what was broadcast on this tick before clearing its log.
expect_update() {
  if [ "$1" = unchanged ]; then
    [ ! -s "$WGKSU_TEST_STATE/am.log" ] && return 0
  elif [ "$(wc -l < "$WGKSU_TEST_STATE/am.log")" -eq 1 ] &&
      grep -q -- "\.UPDATE .*--es state $1 .*--es net $2" "$WGKSU_TEST_STATE/am.log"; then
    : > "$WGKSU_TEST_STATE/am.log"
    return 0
  fi
  echo "FAIL: status poll $status_watch_tick expected $*; got: $(cat "$WGKSU_TEST_STATE/am.log")" >&2
  exit 1
}
sleep() {
  [ "$1" = 3 ] || { command sleep "$@"; return; }
  status_watch_tick=$((status_watch_tick + 1))
  case "$status_watch_tick" in
    1)
      : > "$WGKSU_TEST_STATE/am.log"
      printf 'mobile\n' > "$WGKSU_TEST_STATE/transport"
      ;;
    2)
      expect_update running 移动数据
      : > "$WGKSU_TEST_STATE/dumpsys.log"
      ;;
    3)
      expect_update unchanged
      [ ! -s "$WGKSU_TEST_STATE/dumpsys.log" ] || { echo 'unchanged tick re-queried ConnectivityService' >&2; exit 1; }
      sh "$WGKSU_SELF" notification sync
      expect_update running 移动数据
      ;;
    4)
      expect_update unchanged
      rm -f "$WGKSU_TEST_STATE/ifaces/wg0.up" "$WGKSU_TEST_STATE/ifaces/wg0.exists"
      ;;
    5)
      expect_update stopped 移动数据
      printf 'wifi\n' > "$WGKSU_TEST_STATE/transport"
      ;;
    6)
      expect_update stopped Wi-Fi
      printf 'none\n' > "$WGKSU_TEST_STATE/transport"
      : > "$WGKSU_TEST_STATE/dumpsys.log"
      ;;
    7|8)
      expect_update unchanged
      [ ! -s "$WGKSU_TEST_STATE/dumpsys.log" ] || { echo 'stable netd signature caused early full sampling' >&2; exit 1; }
      ;;
    9)
      # netd can retain the old Wi-Fi rule and route during a disconnect.
      # The bounded full sample must clear it even without a kernel event.
      expect_update stopped ' --es blocked'
      ;;
    10)
      expect_update unchanged
      : > "$WGKSU_TEST_STATE/status-watch-complete"
      exit 0
      ;;
  esac
}
EOF
cat "$test_wgksu" >> "$status_watch_runner"
exec 8>>"$test_data/tunnel-state.lock.fd"
flock -n 8 || fail "failed to hold tunnel transaction lock"
PATH="$test_bin:$PATH" \
  WGKSU_SELF="$test_wgksu" \
  WGKSU_NO_DAEMON=1 \
  WGKSU_NOTIF_DIR="$test_notif_dir" \
  WGKSU_TEST_STATE="$test_state" \
  timeout 15 sh "$status_watch_runner" notif-status-watch "$$" ||
  fail "status polling failed or waited for the tunnel transaction lock"
[ -f "$test_state/status-watch-complete" ] || fail "status watcher did not complete its polling checks"
flock -u 8
exec 8>&-

echo "6. The real notification daemon refreshes while inotify is blocked, then stops polling on disable"
mv "$test_bin/busybox" "$test_bin/busybox-base"
cat > "$test_bin/busybox" <<'EOF'
#!/bin/sh
case "${1:-}" in
  --list) printf '%s\n' flock sh inotifyd ;;
  inotifyd)
    printf '%s\n' "$$" > "$WGKSU_TEST_STATE/inotify.pid"
    exec sleep 30
    ;;
  *) exec "$(dirname "$0")/busybox-base" "$@" ;;
esac
EOF
chmod 755 "$test_bin/busybox"
start_notification_daemon() {
  rm -f "$test_state/inotify.pid"
  : > "$test_state/am.log"
  PATH="$test_bin:$PATH" \
    WGKSU_SELF="$test_wgksu" \
    WGKSU_NO_DAEMON=0 \
    WGKSU_NOTIF_DIR="$test_notif_dir" \
    WGKSU_TEST_STATE="$test_state" \
    WGKSU_TEST_LOCALE=zh-CN \
    sh "$test_wgksu" notif-watch &
  notif_daemon_pid=$!
  wait_tries=0
  while [ ! -f "$test_state/inotify.pid" ]; do
    wait_tries=$((wait_tries + 1))
    [ "$wait_tries" -lt 50 ] || fail "notification daemon did not start the inotify listener"
    sleep 0.1
  done
  notif_inotify_pid=$(cat "$test_state/inotify.pid")
  [ -p "$test_data/.notif-events.$notif_daemon_pid" ] || fail "missing notification event FIFO"
  notif_poll_pid=$(ps -eo pid=,ppid=,args= | awk -v parent="$notif_daemon_pid" '
    $2 == parent && /notif-status-watch/ { print $1; exit }
  ')
  [ -n "$notif_poll_pid" ] || fail "notification daemon did not launch an independent status worker"
}

wait_for_daemon_shutdown() {
  wait_tries=0
  while kill -0 "$notif_daemon_pid" 2>/dev/null || kill -0 "$notif_poll_pid" 2>/dev/null ||
      kill -0 "$notif_inotify_pid" 2>/dev/null; do
    wait_tries=$((wait_tries + 1))
    [ "$wait_tries" -lt 50 ] || fail "notification daemon, poller or inotify remained after shutdown"
    sleep 0.1
  done
  [ ! -e "$test_data/.notif-events.$notif_daemon_pid" ] || fail "shutdown left notification event FIFO behind"
  [ ! -e "$test_data/notifwatch.pid" ] || fail "shutdown left notification daemon PID file behind"
  notif_poll_pid=""
  wait "$notif_daemon_pid" 2>/dev/null || true
  notif_daemon_pid=""
}

wait_for_notification() {
  wait_tries=0
  while ! grep -q -- "$1" "$test_state/am.log"; do
    wait_tries=$((wait_tries + 1))
    [ "$wait_tries" -lt 50 ] || fail "timed out waiting for notification: $1"
    sleep 0.1
  done
}
printf 'wifi\n' > "$test_state/transport"
start_notification_daemon
wait_for_notification '--es state stopped.*--es net Wi-Fi'

echo "6a. A real daemon open-panel event isolates Android commands from its event FIFO"
: > "$test_state/am-stdin.log"
kill -0 "$notif_inotify_pid" 2>/dev/null || fail "inotify listener is not blocked"
printf 'open-panel\n' > "$test_notif_dir/action.req"
printf 'c %s action.req\n' "$test_notif_dir" > "$test_data/.notif-events.$notif_daemon_pid"
wait_for_notification 'am start --user 0 -n me.weishu.kernelsu/.ui.webui.WebUIActivity '
grep -q '^/dev/null[[:space:]]start --user 0 -n me.weishu.kernelsu/.ui.webui.WebUIActivity ' "$test_state/am-stdin.log" ||
  fail "daemon panel launch inherited its event FIFO instead of /dev/null: $(cat "$test_state/am-stdin.log")"
[ ! -f "$test_notif_dir/action.req" ] || fail "daemon did not consume the panel action"
kill -0 "$notif_inotify_pid" 2>/dev/null || fail "daemon panel action interrupted inotify"

: > "$test_state/am.log"
printf 'mobile\n' > "$test_state/transport"
wait_for_notification '--es state stopped.*--es net 移动数据'

run_wgksu notification disable
[ "$(run_wgksu notification status)" = "0" ] || fail "notification status should be 0"
grep -q 'io.github.pengdingkang.wireguardksu.status.CANCEL' "$test_state/am.log" || fail "disabling notification did not broadcast CANCEL"
: > "$test_state/am.log"
printf 'wifi\n' > "$test_state/transport"
wait_for_daemon_shutdown
[ ! -s "$test_state/am.log" ] || fail "disabled status worker sent another notification"

echo "7. SIGTERM also reaps both notification workers and removes the FIFO"
printf 'NOTIFICATION_ENABLED=1\n' > "$test_data/notification"
start_notification_daemon
wait_for_notification '--es state stopped.*--es net Wi-Fi'
kill -TERM "$notif_daemon_pid"
wait_for_daemon_shutdown

echo "all native status notification tests passed"

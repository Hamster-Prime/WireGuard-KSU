#!/sbin/sh

### INSTALLATION ###

resolve_install_locale() {
  locale_candidate=$(printf '%s' "$1" | cut -d',' -f1 | tr '_' '-')
  locale_language=$(printf '%s' "$locale_candidate" | cut -d'-' -f1 | tr '[:upper:]' '[:lower:]')
  case "$locale_language" in
    en|ru|zh) install_locale="$locale_language"; return 0 ;;
  esac
  return 1
}

resolve_install_locale "$(settings get system system_locales 2>/dev/null)" ||
  resolve_install_locale "$(getprop persist.sys.locale 2>/dev/null)" ||
  resolve_install_locale "$(getprop ro.product.locale 2>/dev/null)" ||
  resolve_install_locale "$(
    cmd activity get-config 2>/dev/null |
      grep -m1 '^config:' |
      sed 's/^config:[[:space:]]*//' |
      tr '-' '\n' |
      grep -m1 -E '^[a-zA-Z]{2,3}$' ||
      :
  )" ||
  install_locale="en"

install_strings="$MODPATH/translations/$install_locale/strings.sh"
if [ ! -f "$install_strings" ]; then
  install_locale="en"
  install_strings="$MODPATH/translations/$install_locale/strings.sh"
fi
if [ ! -f "$install_strings" ]; then
  abort "ERROR: installer translations are missing"
fi
# shellcheck source=translations/en/strings.sh
# shellcheck disable=SC1090
. "$install_strings"

if [ "$BOOTMODE" != true ]; then
  ui_print "-----------------------------------------------------------"
  ui_print "! $install_manager_required"
  ui_print "! $install_recovery_unsupported"
  abort "-----------------------------------------------------------"
fi

if [ "$KSU" = true ] && [ "$KSU_VER_CODE" -lt 10670 ]; then
  abort "$install_error_ksu_update"
fi

if [ "$API" -lt 28 ]; then
  ui_print "! $install_unsupported_sdk $API"
  abort "! $install_minimum_sdk"
else
  ui_print "- $install_device_sdk $API"
fi

# detect environment
if [ "$KSU" = true ]; then
  root_framework=kernelsu
  ui_print "- $install_kernelsu_version $KSU_VER ($KSU_VER_CODE)"
elif [ "$APATCH" = true ]; then
  root_framework=apatch
  ui_print "- $install_apatch_detected"
else
  root_framework=magisk
  ui_print "- $install_magisk_version $MAGISK_VER ($MAGISK_VER_CODE)"
fi

# check kernel WireGuard support
if [ -f /proc/config.gz ]; then
  if zcat /proc/config.gz | grep -q 'CONFIG_WIREGUARD=y'; then
    ui_print "- $install_kernel_wg_supported"
  else
    ui_print "- $install_kernel_wg_missing"
    ui_print "- $install_kernel_wg_required"
  fi
else
  ui_print "- $install_kernel_config_unavailable"
fi

ui_print "- $install_module_installing"

# data directory for config
wg_data="/data/adb/wireguard"
if [ ! -d "$wg_data" ]; then
  mkdir -p "$wg_data"
  set_perm "$wg_data" 0 0 0700
fi
printf '%s\n' "$root_framework" > "$wg_data/root_framework" || abort "! $install_error_framework_save"

# generate initial config with keypair if no configs exist
if ! ls "$wg_data"/wg*.conf >/dev/null 2>&1; then
  privkey=$("$MODPATH/wg" genkey)
  pubkey=$(echo "$privkey" | "$MODPATH/wg" pubkey)
  cat > "$wg_data/wg0.conf" <<EOF
[Interface]
PrivateKey = ${privkey}
Address = 10.0.0.2/24
# DNS = 10.0.0.1
# MTU = 1420

[Peer]
PublicKey = REPLACE_WITH_SERVER_PUBLIC_KEY
Endpoint = REPLACE_WITH_SERVER_IP:51820
AllowedIPs = 10.0.0.0/24
PersistentKeepalive = 25
EOF
  chmod 600 "$wg_data/wg0.conf"
  ui_print "- $install_config_generated"
  ui_print "- $install_public_key $pubkey"
  ui_print "- $install_config_edit_hint"
else
  ui_print "- $install_existing_config"
fi

# install default module settings if not exists
if [ ! -f "$wg_data/autostart" ]; then
  echo "AUTO_START=1" > "$wg_data/autostart"
  set_perm "$wg_data/autostart" 0 0 0644
  ui_print "- $install_autostart_default"
fi

# install binaries
ui_print "- $install_binaries_installing"
# Older releases enabled notifications by default and installed this APK.
# Preserve that choice on upgrade if there is no explicit preference. The
# package is the strongest signal; the old state/PID/APK also cover users who
# removed the app after an earlier upgrade. Fresh installs remain opt-in.
legacy_notif_installed=0
if command -v pm >/dev/null 2>&1 && pm path --user 0 com.wireguard.ksu.status >/dev/null 2>&1; then
  legacy_notif_installed=1
fi
if [ ! -f "$wg_data/notification" ] && {
    [ "$legacy_notif_installed" = 1 ] ||
    [ -f "$wg_data/.notification_state" ] ||
    [ -f "$wg_data/notifwatch.pid" ] ||
    [ -f "$wg_data/wgksu-status.apk" ];
  }; then
  printf 'NOTIFICATION_ENABLED=1\n' > "$wg_data/notification"
  chmod 644 "$wg_data/notification" 2>/dev/null || true
fi

# Android cannot migrate the package name, so cancel and remove the old
# companion. The boot notification watcher installs the renamed companion.
if [ "$legacy_notif_installed" = 1 ]; then
  if command -v am >/dev/null 2>&1; then
    am broadcast --user 0 -n com.wireguard.ksu.status/.StatusReceiver \
      -a com.wireguard.ksu.status.CANCEL >/dev/null 2>&1 || true
  fi
  pm uninstall com.wireguard.ksu.status >/dev/null 2>&1 || true
fi
# Earlier revisions also kept that legacy APK in the data directory. It must
# never be installed again: it cannot provide the renamed receiver package.
rm -f "$wg_data/wgksu-status.apk"
# overlay mount
mkdir -p "$MODPATH/system/bin"
cp -f "$MODPATH/wg" "$MODPATH/system/bin/"
cp -f "$MODPATH/wgksu" "$MODPATH/system/bin/"
# fallback: also install to data dir (works without overlay/magic mount)
cp -f "$MODPATH/wg" "$wg_data/wg"
cp -f "$MODPATH/wgksu" "$wg_data/wgksu"
if ! cp -f "$MODPATH/wgksu-ra" "$wg_data/wgksu-ra" || ! chmod 755 "$wg_data/wgksu-ra"; then
  abort "! Cannot install wgksu-ra"
fi
if ! cp -f "$MODPATH/wgksu-policy" "$wg_data/wgksu-policy" || ! chmod 755 "$wg_data/wgksu-policy" ||
    ! cp -f "$MODPATH/scripts/tether6-check.sh" "$wg_data/tether-check.sh"; then
  abort "! Cannot install IPv6 routing helpers"
fi
chmod 755 "$wg_data/wg" "$wg_data/wgksu"
# Never leave an old transport worker serving traffic after an L3 upgrade.
# Revocation closes its nonpersistent TUN; reconciliation cleans owned rules.
rm -f "$wg_data/wgksu-proxy" "$wg_data"/.tether6proxy/*.lease "$wg_data/tether-l3-plan.sh"
# Stop old-generation daemons before the new wgksu performs PackageManager work.
stop_old_notification_workers() {
  upgrade_proc_starttime() (
    ups_root="$1"
    ups_pid="$2"
    ups_line=$(cat "$ups_root/$ups_pid/stat" 2>/dev/null) || return 1
    case "$ups_line" in *") "*) ups_fields=${ups_line##*) } ;; *) return 1 ;; esac
    # shellcheck disable=SC2086 # /proc/stat fields are whitespace-delimited numeric tokens.
    set -- $ups_fields
    [ "$#" -ge 20 ] || return 1
    shift 19
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$1"
  )

  upgrade_worker_matches() {
    uw_pid="$1"
    uw_marker="$2"
    uw_start="$3"
    uw_root="$4"
    [ -r "$uw_root/$uw_pid/cmdline" ] || return 1
    [ -n "$uw_start" ] || return 1
    [ "$(upgrade_proc_starttime "$uw_root" "$uw_pid" 2>/dev/null)" = "$uw_start" ] || return 1
    # shellcheck disable=SC2002 # Cat keeps a disappearing proc file from causing a redirection diagnostic.
    cat "$uw_root/$uw_pid/cmdline" 2>/dev/null | tr '\000' '\n' |
      awk -v script="${MODPATH:-/data/adb/modules_update/WireGuard-KSU}/wgksu" -v data="$wg_data/wgksu" -v sys="/system/bin/wgksu" \
        -v legacy="/data/adb/wireguard/wgksu" -v module="/data/adb/modules/WireGuard-KSU/wgksu" \
        -v module_bin="/data/adb/modules/WireGuard-KSU/system/bin/wgksu" -v staged="/data/adb/modules_update/WireGuard-KSU/wgksu" \
        -v staged_bin="/data/adb/modules_update/WireGuard-KSU/system/bin/wgksu" -v stage_bin="${MODPATH:-/data/adb/modules_update/WireGuard-KSU}/system/bin/wgksu" \
        -v subcmd="$uw_marker" '
        (previous == script || previous == data || previous == sys || previous == legacy ||
         previous == module || previous == module_bin || previous == staged || previous == staged_bin || previous == stage_bin) &&
         $0 == subcmd { found = 1 }
        { previous = $0 }
        END { exit found ? 0 : 1 }
      '
  }

  sown_proc_root=${WGKSU_PROC_ROOT:-/proc}
  sown_stopped=""
  for sown_pidfile in "$wg_data/notifwatch.pid" "$wg_data/autotunnel.pid"; do
    [ -f "$sown_pidfile" ] || continue
    sown_pid=$(cat "$sown_pidfile" 2>/dev/null)
    sown_marker=notif-watch
    case "$sown_pidfile" in *autotunnel.pid) sown_marker=auto-tunnel-watch ;; esac
    case "$sown_pid" in
      ''|*[!0-9]*)
        rm -f "$sown_pidfile"
        continue
        ;;
      *)
        if [ "$sown_pid" != "$$" ]; then
          sown_start=$(upgrade_proc_starttime "$sown_proc_root" "$sown_pid" 2>/dev/null || true)
          if [ -z "$sown_start" ] && kill -0 "$sown_pid" 2>/dev/null; then
            continue
          fi
          if upgrade_worker_matches "$sown_pid" "$sown_marker" "$sown_start" "$sown_proc_root"; then
            kill "$sown_pid" 2>/dev/null || true
            sown_stopped="$sown_stopped $sown_pid:$sown_start"
          fi
        fi
        ;;
    esac
    if [ "$(cat "$sown_pidfile" 2>/dev/null)" = "$sown_pid" ]; then
      sown_after_start=$(upgrade_proc_starttime "$sown_proc_root" "$sown_pid" 2>/dev/null || true)
      if ! kill -0 "$sown_pid" 2>/dev/null ||
          { [ -n "$sown_start" ] && [ "$sown_after_start" = "$sown_start" ]; }; then
        rm -f "$sown_pidfile"
      fi
    fi
  done
  for sown_entry in "$sown_proc_root"/[0-9]*; do
    [ -d "$sown_entry" ] || continue
    sown_pid=${sown_entry##*/}
    [ "$sown_pid" != "$$" ] || continue
    sown_start=$(upgrade_proc_starttime "$sown_proc_root" "$sown_pid" 2>/dev/null || true)
    upgrade_worker_matches "$sown_pid" notif-status-watch "$sown_start" "$sown_proc_root" || continue
    kill "$sown_pid" 2>/dev/null || true
    sown_stopped="$sown_stopped $sown_pid:$sown_start"
  done
  # Unit fixtures use a fake proc tree and mocked kill; only poll real PIDs
  # when operating against the kernel's process table.
  [ "$sown_proc_root" = /proc ] || return 0
  for sown_generation in $sown_stopped; do
    sown_pid=${sown_generation%%:*}
    sown_start=${sown_generation#*:}
    sown_wait=0
    while [ "$sown_wait" -lt 20 ] && kill -0 "$sown_pid" 2>/dev/null; do
      if ! upgrade_worker_matches "$sown_pid" notif-watch "$sown_start" "$sown_proc_root" &&
          ! upgrade_worker_matches "$sown_pid" auto-tunnel-watch "$sown_start" "$sown_proc_root" &&
          ! upgrade_worker_matches "$sown_pid" notif-status-watch "$sown_start" "$sown_proc_root"; then
        break
      fi
      sleep 0.1
      sown_wait=$((sown_wait + 1))
    done
    if kill -0 "$sown_pid" 2>/dev/null &&
        [ "$(upgrade_proc_starttime "$sown_proc_root" "$sown_pid" 2>/dev/null || true)" = "$sown_start" ] &&
        { upgrade_worker_matches "$sown_pid" notif-watch "$sown_start" "$sown_proc_root" ||
          upgrade_worker_matches "$sown_pid" auto-tunnel-watch "$sown_start" "$sown_proc_root" ||
          upgrade_worker_matches "$sown_pid" notif-status-watch "$sown_start" "$sown_proc_root"; }; then
      if kill -KILL "$sown_pid" 2>/dev/null; then
        sown_after_start=$(upgrade_proc_starttime "$sown_proc_root" "$sown_pid" 2>/dev/null || true)
        [ -z "$sown_after_start" ] || [ "$sown_after_start" = "$sown_start" ] || continue
      fi
    fi
  done
}

stop_old_notification_workers
# Keep a stable staged copy until the framework promotes its module directory.
# This prevents the new data-dir worker from selecting an old active-module APK
# during the short interval between customize.sh and module activation.
upgrade_workers_safe=1
if [ -f "$MODPATH/companion/wgksu-status.apk" ]; then
  if ! cp -f "$MODPATH/companion/wgksu-status.apk" "$wg_data/.companion_pending.apk.tmp.$$" ||
      ! mv -f "$wg_data/.companion_pending.apk.tmp.$$" "$wg_data/.companion_pending.apk"; then
    rm -f "$wg_data/.companion_pending.apk.tmp.$$"
    upgrade_workers_safe=0
  fi
fi
# An enabled notification setting must be reconciled during module upgrade,
# even if a previous broken upgrade already removed the legacy package and its
# migration markers. Use wgksu's installer/permission/broadcast path so the
# same validation and retry behavior applies as during normal operation.
if grep -q '^NOTIFICATION_ENABLED=1$' "$wg_data/notification" 2>/dev/null &&
    [ -f "$MODPATH/companion/wgksu-status.apk" ] && command -v pm >/dev/null 2>&1; then
  WGKSU_COMPANION_APK="$MODPATH/companion/wgksu-status.apk" WGKSU_NO_DAEMON=1 \
    sh "$wg_data/wgksu" notification sync >/dev/null 2>&1 || true
fi
# The staged script is removed below and an overlay may still expose an older
# path during installation. Use the freshly copied data-directory script to
# restore only workers that are currently needed by running tunnels,
# Auto-Tunnel, or enabled notifications.
if [ -x "$wg_data/wgksu" ] && [ "$upgrade_workers_safe" = 1 ]; then
  WGKSU_COMPANION_APK='' WGKSU_NO_DAEMON=0 \
    "$wg_data/wgksu" notif-ensure >/dev/null 2>&1 || true
fi
# The optional status companion is deliberately not installed with the module.
# Fresh installs remain opt-in; the bundled APK is installed on demand.
rm -f "$MODPATH/wg" "$MODPATH/wgksu" "$MODPATH/wgksu-ra" "$MODPATH/wgksu-policy" "$MODPATH/wg0.conf.example"

# permissions
ui_print "- $install_permissions_setting"
set_perm_recursive "$MODPATH" 0 0 0755 0644
for stage_script in "$MODPATH/service.sh" "$MODPATH/boot-completed.sh"; do
  [ ! -f "$stage_script" ] || set_perm "$stage_script" 0 0 0755
done
set_perm "$MODPATH/system/bin/wg" 0 0 0755
set_perm "$MODPATH/system/bin/wgksu" 0 0 0755

# Mountless by default; preserve only an explicitly saved enabled choice.
mount_enabled=0
if [ -f "$wg_data/mount_enabled" ]; then
  [ "$(cat "$wg_data/mount_enabled")" = 1 ] && mount_enabled=1
  ui_print "- $install_mount_choice_preserved"
else
  ui_print "- $install_mount_default_disabled"
  ui_print "- $install_mount_full_paths_hint"
fi
printf '%s\n' "$mount_enabled" > "$wg_data/mount_enabled" || abort "! $install_error_mount_save"
if [ "$mount_enabled" = 0 ]; then
  touch "$MODPATH/skip_mount" || abort "! $install_error_mount_disable"
  ui_print "- $install_mount_status: $install_disabled"
else
  ui_print "- $install_mount_status: $install_enabled"
fi
if [ "$(sh "$wg_data/wgksu" mount supported)" != 1 ]; then
  ui_print "- $install_mount_unavailable"
fi

ui_print "- $install_complete"
ui_print "- $install_config_dir /data/adb/wireguard/"
ui_print "- $install_manage /data/adb/wireguard/wgksu {start|stop|restart|status}"
ui_print "- $install_mount_webui_hint"

#!/usr/bin/env python3
"""Static coverage for upgrade recovery, watcher backoff, and channel migration."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
wgksu = (ROOT / "wgksu").read_text(encoding="utf-8")
customize = (ROOT / "customize.sh").read_text(encoding="utf-8")
notifier = (ROOT / "companion/src/io/github/pengdingkang/wireguardksu/status/StatusNotifier.java").read_text(encoding="utf-8")

# Existing supervisors publish a wake capability only after installing USR1;
# enable/start/boot ensure paths signal rather than accepting a stale 300s wait.
assert "trap 'supervisor_wake_signal' USR1" in wgksu
assert 'kill -USR1 "$old_pid"' in wgksu
assert 'sup_sleep_interval=$(supervisor_next_wait' in wgksu
assert 'wait "$sup_sleep_pid"' in wgksu and 'kill "$sup_sleep_pid"' in wgksu
assert 'previous == script || previous == data || previous == sys' in wgksu
boot = (ROOT / "boot-completed.sh").read_text(encoding="utf-8")
for source in (wgksu, boot, customize):
    assert "previous == staged_bin" in source and "$0 == subcmd { found = 1 }" in source
    for path in ("/data/adb/wireguard/wgksu", "/system/bin/wgksu",
                 "/data/adb/modules_update/WireGuard-KSU/wgksu",
                 "/data/adb/modules_update/WireGuard-KSU/system/bin/wgksu"):
        assert path in source
    module = "$wg_module" if source is wgksu else "/data/adb/modules/WireGuard-KSU"
    assert f'module="{module}/wgksu"' in source
    assert f'module_bin="{module}/system/bin/wgksu"' in source
assert '${pst_line##*) }' in wgksu
assert 'proc_starttime_from_stat "$pst_line"' in wgksu
supervisor_start = wgksu[wgksu.index("auto_tunnel_watch() {") : wgksu.index("\n}\n\n# --- Native Pixel", wgksu.index("auto_tunnel_watch() {"))]
assert supervisor_start.index("trap 'supervisor_wake_signal' USR1") < supervisor_start.index("supervisor_keep_wake_marker")
assert supervisor_start.index("while :; do") < supervisor_start.index("supervisor_keep_wake_marker")
assert 'daemon_stop_pidfile "$autotunnel_pid_file" auto-tunnel-watch' in wgksu
assert 'daemon_stop_pidfile "$notif_pid_file" notif-watch' in wgksu
assert 'sup_elapsed=$(supervisor_elapsed_seconds' in wgksu
assert 'dns_age=$((dns_age + sup_elapsed))' in wgksu

# Re-resolution is a deadline against a saved timestamp, not a modulo on
# varying 10/30-second steps.
assert ".reresolve_last.${iface}" in wgksu
assert 'rr_now - rr_last' in wgksu
assert "rr_clock % rr_interval" not in wgksu

# Installer cleanup must restore with the freshly copied data-dir script,
# after no-daemon notification reconciliation and before staged files vanish.
copy = customize.index('cp -f "$MODPATH/wgksu" "$wg_data/wgksu"')
stop = customize.index("stop_old_notification_workers\n", copy)
sync = customize.index('sh "$wg_data/wgksu" notification sync', stop)
restore = customize.index('"$wg_data/wgksu" notif-ensure', sync)
staged_remove = customize.index('rm -f "$MODPATH/wg"', restore)
assert copy < stop < sync < restore < staged_remove
restore_line = customize[restore - 100 : restore + 120]
assert "WGKSU_NO_DAEMON=0" in restore_line and "WGKSU_MODULE_UPGRADE" not in restore_line
assert customize.index('"$wg_data/.companion_pending.apk"') < sync
assert 'pending_apk="$wg_data/.companion_pending.apk"' in wgksu
assert 'daemon_claim_pidfile_mkdir_locked' in wgksu
assert 'supervisor_wake_min_wait' in wgksu
assert 'sup_gate_wait=$(supervisor_wake_min_wait' in wgksu
assert '[ "$dsp_wait" -lt 30 ]' in wgksu and 'kill -KILL "$dsp_pid"' in wgksu
assert 'daemon_process_identity_matches "$dsp_pid" "$dsp_marker" "$dsp_start"' in wgksu
assert 'dcm_lock" "$dcm_reap" 2>/dev/null' in wgksu
assert 'dcm_lock/owner.tmp.$$" "$dcm_lock/owner" 2>/dev/null' in wgksu
assert 'notification_wanted || return 0' in wgksu
assert 'supervisor_has_work || return 0' in wgksu

# Upgrade staging uses a data-dir pending APK, never an inherited upgrade
# switch. Workers select that payload until the activated module matches it;
# failed installs retain the APK and retry with a bounded one-minute backoff.
assert 'WGKSU_MODULE_UPGRADE' not in wgksu + customize
assert 'WGKSU_COMPANION_APK=' in customize
assert 'pending_apk="$wg_data/.companion_pending.apk"' in wgksu
assert 'pending_stamp=$(companion_apk_stamp "$pending_apk")' in wgksu
assert 'active_stamp=$(companion_apk_stamp "$active_apk")' in wgksu
assert 'now + 60' in wgksu
assert 'return 1' in wgksu[wgksu.index('ensure_companion_installed_locked() {') : wgksu.index('\n}', wgksu.index('ensure_companion_installed_locked() {'))]

# Retry backoff is reset on event delivery and after a sufficiently long
# successful listener lifetime.
watch = wgksu[wgksu.index("notif_watch() {") : wgksu.index('\n}\n\ncase "${1:-}" in', wgksu.index("notif_watch() {"))]
assert "notif_watch_retry_delay=1" in watch
retry_logic = wgksu[wgksu.index("notif_watch_retry_reset() {") : wgksu.index("notif_run_inotifyd() {")]
assert "-ge 30" in retry_logic

# Preserve an explicitly blocked legacy channel, while still promoting the
# old low-importance default. Keep user-adjustable presentation settings.
assert re.search(
    r"legacyChannel\.getImportance\(\)\s*==\s*NotificationManager\.IMPORTANCE_NONE\s*\?\s*NotificationManager\.IMPORTANCE_NONE\s*:\s*NotificationManager\.IMPORTANCE_DEFAULT",
    notifier,
)
for prop in ("getSound()", "getAudioAttributes()", "shouldVibrate()", "shouldShowLights()", "canShowBadge()", "getLockscreenVisibility()"):
    assert f"legacyChannel.{prop}" in notifier, f"legacy channel property is not migrated: {prop}"
assert notifier.index("setVibrationPattern(legacyChannel.getVibrationPattern())") < notifier.index(
    "enableVibration(legacyChannel.shouldVibrate())"
)
assert "setLightColor(legacyChannel.getLightColor())" in notifier
assert notifier.index("nm.createNotificationChannel(ch)") < notifier.index("nm.deleteNotificationChannel(legacy)")

print("reviewer source contracts passed")

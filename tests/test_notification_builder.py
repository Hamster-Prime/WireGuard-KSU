#!/usr/bin/env python3
"""Execute the real notifier with JVM Android doubles to inspect its published contract.

This validates body/action separation, not Android's UI launch or the manager WebUI itself.
"""
from pathlib import Path
import subprocess
import tempfile
import textwrap

ROOT = Path(__file__).resolve().parents[1]
SOURCES = {
    "android/content/Context.java": """
        package android.content;
        public class Context {
            public static final String NOTIFICATION_SERVICE = "notification";
            public static final int MODE_PRIVATE = 0;
            public final android.app.NotificationManager manager = new android.app.NotificationManager();
            public Object getSystemService(String name) { return manager; }
            public java.io.File getFilesDir() { return new java.io.File(System.getProperty("java.io.tmpdir")); }
            public int getColor(int id) { return id; }
            public SharedPreferences getSharedPreferences(String name, int mode) { return new SharedPreferences(); }
        }
    """,
    "android/content/Intent.java": """
        package android.content;
        public class Intent {
            public static final int FLAG_ACTIVITY_NEW_TASK = 0x10000000, FLAG_ACTIVITY_CLEAR_TOP = 0x04000000;
            public final Class<?> target; public String action; public int flags;
            public Intent(Context context, Class<?> cls) { target = cls; }
            public Intent setAction(String value) { action = value; return this; }
            public Intent addFlags(int value) { flags |= value; return this; }
        }
    """,
    "android/content/SharedPreferences.java": """
        package android.content;
        public class SharedPreferences {
            public String getString(String key, String fallback) { return fallback; }
            public Editor edit() { return new Editor(); }
            public static class Editor {
                public Editor putString(String key, String value) { return this; }
                public void apply() {}
            }
        }
    """,
    "android/app/PendingIntent.java": """
        package android.app;
        import android.content.*;
        public class PendingIntent {
            public static final int FLAG_UPDATE_CURRENT=0x08000000, FLAG_IMMUTABLE=0x04000000;
            public final boolean activity; public final Intent intent; public final int flags;
            private PendingIntent(boolean kind, Intent target, int value) { activity=kind; intent=target; flags=value; }
            public static PendingIntent getActivity(Context c,int request,Intent intent,int flags) { return new PendingIntent(true,intent,flags); }
            public static PendingIntent getBroadcast(Context c,int request,Intent intent,int flags) { return new PendingIntent(false,intent,flags); }
        }
    """,
    "android/app/Notification.java": """
        package android.app;
        import android.content.Context;
        public class Notification {
            public static final String CATEGORY_SERVICE="service";
            public static final int VISIBILITY_PUBLIC=1, FOREGROUND_SERVICE_IMMEDIATE=1;
            public PendingIntent contentIntent;
            public boolean ongoing;
            public final java.util.List<Action> actions = new java.util.ArrayList<>();
            public static class Action {
                public String title; public PendingIntent intent;
                public static class Builder {
                    final Action value = new Action();
                    public Builder(Object icon, String title, PendingIntent intent) { value.title=title; value.intent=intent; }
                    public Action build() { return value; }
                }
            }
            public static class BigTextStyle { public BigTextStyle bigText(String text) { return this; } }
            public static class Builder {
                final Notification value = new Notification();
                public Builder(Context c,String channel) {}
                public Builder setContentIntent(PendingIntent intent) { value.contentIntent=intent; return this; }
                public Builder addAction(Action action) { value.actions.add(action); return this; }
                public Builder setSmallIcon(int x) { return this; }
                public Builder setContentTitle(String x) { return this; }
                public Builder setContentText(String x) { return this; }
                public Builder setSubText(String x) { return this; }
                public Builder setOngoing(boolean x) { value.ongoing=x; return this; }
                public Builder setOnlyAlertOnce(boolean x) { return this; }
                public Builder setShowWhen(boolean x) { return this; }
                public Builder setLocalOnly(boolean x) { return this; }
                public Builder setCategory(String x) { return this; }
                public Builder setVisibility(int x) { return this; }
                public Builder setColor(int x) { return this; }
                public Builder setAllowSystemGeneratedContextualActions(boolean x) { return this; }
                public Builder setForegroundServiceBehavior(int x) { return this; }
                public Builder setProgress(int x,int y,boolean z) { return this; }
                public Builder setStyle(BigTextStyle style) { return this; }
                public Notification build() { return value; }
            }
        }
    """,
    "android/app/NotificationManager.java": """
        package android.app;
        public class NotificationManager {
            public static final int IMPORTANCE_DEFAULT=3, IMPORTANCE_LOW=2;
            public Notification last;
            public void createNotificationChannel(NotificationChannel channel) {}
            public void notify(int id,Notification notification) { last=notification; }
            public void cancel(int id) { last=null; }
        }
    """,
    "android/app/NotificationChannel.java": """
        package android.app;
        public class NotificationChannel {
            public NotificationChannel(String id,String name,int importance) {}
            public void setSound(Object value,Object attrs) {}
            public void enableVibration(boolean value) {}
            public void enableLights(boolean value) {}
            public void setShowBadge(boolean value) {}
            public void setLockscreenVisibility(int value) {}
        }
    """,
    "android/os/Build.java": "package android.os; public class Build { public static class VERSION { public static int SDK_INT=35; } }",
    "android/graphics/Color.java": "package android.graphics; public class Color { public static int parseColor(String value) { return 0; } }",
    "android/text/TextUtils.java": "package android.text; public class TextUtils { public static boolean isEmpty(String value) { return value==null || value.isEmpty(); } }",
    "android/R.java": "package android; public class R { public static class color { public static final int system_accent1_600=1,system_neutral2_500=2; } }",
    "io/github/pengdingkang/wireguardksu/status/R.java": "package io.github.pengdingkang.wireguardksu.status; public class R { public static class drawable { public static final int ic_stat_wg=1,ic_stat_wg_off=2; } }",
    "io/github/pengdingkang/wireguardksu/status/OpenPanelActivity.java": "package io.github.pengdingkang.wireguardksu.status; public class OpenPanelActivity {}",
    "io/github/pengdingkang/wireguardksu/status/ActionReceiver.java": "package io.github.pengdingkang.wireguardksu.status; public class ActionReceiver {}",
    "NotificationContract.java": """
        import android.app.*;
        import android.content.*;
        import io.github.pengdingkang.wireguardksu.status.*;
        import java.util.Locale;
        public class NotificationContract {
            public static void main(String[] args) {
                int cases=0;
                for (int sdk : new int[]{28,31,35}) for (String lang : new String[]{"zh","en","ru"})
                    for (String state : new String[]{"running","stopped","starting","stopping","paused"})
                        for (String blocked : new String[]{"","Blocked by rule"}) {
                            android.os.Build.VERSION.SDK_INT=sdk;
                            Locale.setDefault(new Locale(lang));
                            Context context=new Context();
                            StatusNotifier.post(context,state,"wg0","10.0.0.2","fd00::2","1420","10.0.0.1","",blocked);
                            Notification n=context.manager.last;
                            if(n==null || n.contentIntent!=null) throw new AssertionError("Status body must have no click operation: "+state);
                            boolean running="running".equals(state), busy="starting".equals(state)||"stopping".equals(state);
                            if(n.ongoing != (running || busy)) throw new AssertionError("Only active/transition notifications should be pinned: "+state);
                            int panels=0;
                            for (Notification.Action action : n.actions) {
                                PendingIntent pi=action.intent;
                                if(pi.activity) {
                                    panels++;
                                    if(pi.intent.target!=OpenPanelActivity.class) throw new AssertionError("Wrong panel launch target");
                                    if((pi.flags & PendingIntent.FLAG_IMMUTABLE)==0) throw new AssertionError("Mutable panel operation");
                                    String label="zh".equals(lang)?"控制面板":"ru".equals(lang)?"Панель":"Control Panel";
                                    if(!label.equals(action.title)) throw new AssertionError("Unlabelled panel operation");
                                } else if(pi.intent.target!=ActionReceiver.class) throw new AssertionError("Unexpected non-panel action");
                            }
                            if(panels!=1) throw new AssertionError("Exactly one panel action must remain: "+state);
                            if(n.actions.size()!=(busy?1:2)) throw new AssertionError("Toggle availability changed: "+state);
                            cases++;
                        }
                System.out.println("Notification body/action contract passed: "+cases+" cases");
            }
        }
    """,
}

with tempfile.TemporaryDirectory(prefix="wgksu-notification-contract-") as tmp:
    root = Path(tmp)
    java = []
    for name, source in SOURCES.items():
        file = root / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(textwrap.dedent(source), encoding="utf-8")
        java.append(str(file))
    java.append(str(ROOT / "companion/src/io/github/pengdingkang/wireguardksu/status/StatusNotifier.java"))
    subprocess.run(["javac", "-encoding", "UTF-8", "-d", str(root / "classes"), *java], check=True)
    subprocess.run(["java", "-cp", str(root / "classes"), "NotificationContract"], check=True)

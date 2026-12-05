package com.popka.display;

import android.app.Activity;
import android.app.admin.DevicePolicyManager;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.util.Log;

import java.io.File;

/**
 * Киоск дока (docs/TABLET.md, «Док»): приложение — владелец устройства (назначает пользователь: `adb shell dpm
 * set-device-owner com.popka.display/.AdminReceiver`). Тогда при каждом выходе на экран: закреплено (lock task) без
 * шторки, «домой», недавних и уведомлений — меню кнопки питания оставлено; оно же — домашний экран (после
 * перезагрузки планшет открывается в него); экрана блокировки нет — кнопка питания гасит экран, второе нажатие
 * включает сразу в приложение. Выключить — `tools/tablet kiosk off` (файл files/kiosk-off: владелец остаётся),
 * совсем — `tools/tablet kiosk remove` (перестать быть владельцем). Приказы — только от adb (право DUMP).
 */
final class Kiosk extends BroadcastReceiver {
    static final String ACTION = "com.popka.display.KIOSK";
    private final Activity a;
    private final DevicePolicyManager dpm;
    private final ComponentName admin;

    Kiosk(Activity a) {
        this.a = a;
        dpm = (DevicePolicyManager) a.getSystemService(Context.DEVICE_POLICY_SERVICE);
        admin = new ComponentName(a, AdminReceiver.class);
        IntentFilter filter = new IntentFilter(ACTION);
        // Android 13+ требует флаг для динамических receiver. Команды киоска приходят извне
        // только от adb/shell с android.permission.DUMP, поэтому receiver остаётся exported,
        // но защищён системным разрешением DUMP.
        if (android.os.Build.VERSION.SDK_INT >= 33)
            a.registerReceiver(this, filter, "android.permission.DUMP", null, Context.RECEIVER_EXPORTED);
        else
            a.registerReceiver(this, filter, "android.permission.DUMP", null);
    }

    boolean owner() { return dpm != null && dpm.isDeviceOwnerApp(a.getPackageName()); }
    private boolean off() { return new File(a.getFilesDir(), "kiosk-off").exists(); }

    /** При каждом выходе на экран (onResume). */
    void apply() {
        if (!owner()) return;
        try {
            if (off()) { release(); return; }
            dpm.setLockTaskPackages(admin, new String[]{a.getPackageName()});
            dpm.setLockTaskFeatures(admin, DevicePolicyManager.LOCK_TASK_FEATURE_GLOBAL_ACTIONS);   // меню кнопки питания
            dpm.setKeyguardDisabled(admin, true);
            dpm.setStatusBarDisabled(admin, true);
            IntentFilter home = new IntentFilter(Intent.ACTION_MAIN);
            home.addCategory(Intent.CATEGORY_HOME);
            home.addCategory(Intent.CATEGORY_DEFAULT);
            dpm.addPersistentPreferredActivity(admin, home, new ComponentName(a, MainActivity.class));
            // серийный номер для Mac (провод USB: переключать в аксессуар только этот планшет) — право выдаёт себе сам
            dpm.setPermissionGrantState(admin, a.getPackageName(), android.Manifest.permission.READ_PHONE_STATE,
                    DevicePolicyManager.PERMISSION_GRANT_STATE_GRANTED);
            a.startLockTask();
        } catch (Exception e) {
            Log.w(VideoDecoder.TAG, "киоск: " + e);
        }
    }

    /** Только открепить — на время системного окна (разрешение на провод USB); закрепит снова apply(). */
    void unpin() {
        if (owner()) try { a.stopLockTask(); } catch (Exception ignored) { }
    }

    private void release() {
        try { a.stopLockTask(); } catch (Exception ignored) { }
        dpm.setStatusBarDisabled(admin, false);
        dpm.setKeyguardDisabled(admin, false);
        dpm.clearPackagePersistentPreferredActivities(admin, a.getPackageName());
    }

    /** Погасить экран (без трансляции, «выключить») — может только владелец; иначе false. */
    boolean screenOff() {
        if (!owner()) return false;
        try { dpm.lockNow(); return true; } catch (Exception e) { return false; }
    }

    /** Приказ с Mac (adb): on, off, remove. */
    @Override public void onReceive(Context c, Intent i) {
        String what = i.getStringExtra("do");
        if (what == null || !owner()) return;
        File mark = new File(a.getFilesDir(), "kiosk-off");
        try {
            switch (what) {
                case "on": mark.delete(); apply(); break;
                case "off": mark.createNewFile(); release(); break;
                case "remove": release(); dpm.clearDeviceOwnerApp(a.getPackageName()); break;
                default: return;
            }
            Log.i(VideoDecoder.TAG, "киоск: " + what);
        } catch (Exception e) {
            Log.w(VideoDecoder.TAG, "киоск " + what + ": " + e);
        }
    }

    void unregister() { try { a.unregisterReceiver(this); } catch (Exception ignored) { } }
}

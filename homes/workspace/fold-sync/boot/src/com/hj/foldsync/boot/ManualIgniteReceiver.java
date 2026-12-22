package com.hj.foldsync.boot;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/**
 * Shell-only (DUMP permission) trigger used during setup/lock-5555/testing:
 *   adb shell am broadcast -a com.hj.foldsync.boot.IGNITE \
 *     -n com.hj.foldsync.boot/.ManualIgniteReceiver --ez force true [--ei delaySec 4]
 *
 * Exits via Runtime.exit(0) after completion so app memory drops to 0 KB WITHOUT setting
 * Android's FLAG_STOPPED (which am force-stop would set and block BOOT_COMPLETED).
 */
public class ManualIgniteReceiver extends BroadcastReceiver {
    private static final String TAG = "FoldSyncBoot";

    @Override
    public void onReceive(Context ctx, Intent intent) {
        final boolean force = intent != null && intent.getBooleanExtra("force", false);
        final int delaySec = intent != null ? intent.getIntExtra("delaySec", 0) : 0;
        final PendingResult pr = goAsync();
        new Thread(() -> {
            boolean ok = false;
            try {
                if (delaySec > 0 && delaySec <= 15) {
                    Thread.sleep(delaySec * 1000L);
                }
                ok = IgniteRunner.ignite(ctx.getApplicationContext(), force);
                Log.i(TAG, "MANUAL_IGNITE_RESULT=" + (ok ? "OK" : "FAIL"));
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
            } finally {
                pr.finish();
                try { Thread.sleep(300); } catch (InterruptedException ignored) {}
                Runtime.getRuntime().exit(0);
            }
        }, "fold-sync-manual").start();
    }
}

package com.hj.foldsync.boot;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/**
 * Shell-only (DUMP permission) trigger used during setup/lock-5555/testing.
 * When delaySec > 0, schedules a JobScheduler delayed job and returns immediately so
 * `adb shell am broadcast` completes BEFORE `adb usb` restarts adbd (M1).
 */
public class ManualIgniteReceiver extends BroadcastReceiver {
    private static final String TAG = "FoldSyncBoot";

    @Override
    public void onReceive(Context ctx, Intent intent) {
        final boolean force = intent != null && intent.getBooleanExtra("force", false);
        final int delaySec = intent != null ? intent.getIntExtra("delaySec", 0) : 0;
        final String mode = intent != null ? intent.getStringExtra("mode") : null;
        final Context appCtx = ctx.getApplicationContext();

        if (delaySec > 0 && delaySec <= 30) {
            BootReceiver.scheduleDelayedJob(appCtx, delaySec, force);
            BootReceiver.ensureWatchdogJobs(appCtx);
            Log.i(TAG, "MANUAL_IGNITE_DELAYED=" + delaySec + "s");
            return;
        }

        final PendingResult pr = goAsync();
        new Thread(() -> {
            try {
                if ("pause".equals(mode)) {
                    boolean ok = IgniteRunner.pauseAndDisableDebugging(appCtx);
                    Log.i(TAG, "MANUAL_PAUSE_RESULT=" + ok);
                } else if ("resume".equals(mode) || (force && IgniteRunner.isPaused(appCtx))) {
                    IgniteRunner.Result res = IgniteRunner.resumeAndIgnite(appCtx);
                    Log.i(TAG, "MANUAL_RESUME_RESULT=" + res.name());
                } else {
                    IgniteRunner.Result res = IgniteRunner.ignite(appCtx, force);
                    BootReceiver.ensureWatchdogJobs(appCtx);
                    IgniteRunner.requestTileRefresh(appCtx);
                    Log.i(TAG, "MANUAL_IGNITE_RESULT=" + res.name());
                }
            } finally {
                pr.finish();
            }
        }, "fold-sync-manual").start();
    }
}

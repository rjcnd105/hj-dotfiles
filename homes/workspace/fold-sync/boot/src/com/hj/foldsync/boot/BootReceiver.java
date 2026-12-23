package com.hj.foldsync.boot;

import android.app.job.JobInfo;
import android.app.job.JobScheduler;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.os.BatteryManager;
import android.os.PersistableBundle;
import android.util.Log;

/**
 * Schedules JobScheduler triggers for fold-watch liveness:
 *   1. Immediate unmetered-Wi-Fi job (boot / package upgrade).
 *   2. Periodic 15-min unmetered-Wi-Fi watchdog (0.2ms authenticated loopback probe).
 *   3. Charging-start job (recovers after Samsung USB sys.usb.config=none stops adbd).
 *   4. Optional delayed one-shot job (used by lock-5555 so am broadcast returns before adb usb).
 */
public class BootReceiver extends BroadcastReceiver {
    private static final String TAG = "FoldSyncBoot";
    static final int JOB_ID_IMMEDIATE = 49876;
    static final int JOB_ID_PERIODIC  = 49877;
    static final int JOB_ID_CHARGING  = 49878;
    static final int JOB_ID_DELAYED   = 49879;

    static void scheduleImmediateJob(Context ctx) {
        JobScheduler js = (JobScheduler) ctx.getSystemService(Context.JOB_SCHEDULER_SERVICE);
        if (js == null) return;
        JobInfo job = new JobInfo.Builder(JOB_ID_IMMEDIATE, new ComponentName(ctx, IgniteJobService.class))
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
                .setBackoffCriteria(30_000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
                .setPersisted(true)
                .build();
        int res = js.schedule(job);
        Log.i(TAG, "scheduled immediate ignite job (result=" + res + ")");
    }

    static void scheduleDelayedJob(Context ctx, int delaySec, boolean force) {
        JobScheduler js = (JobScheduler) ctx.getSystemService(Context.JOB_SCHEDULER_SERVICE);
        if (js == null) return;
        PersistableBundle extras = new PersistableBundle();
        extras.putBoolean("force", force);
        JobInfo job = new JobInfo.Builder(JOB_ID_DELAYED, new ComponentName(ctx, IgniteJobService.class))
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
                .setMinimumLatency(delaySec * 1000L)
                .setOverrideDeadline((delaySec + 15) * 1000L)
                .setExtras(extras)
                .build();
        int res = js.schedule(job);
        Log.i(TAG, "scheduled delayed ignite job (" + delaySec + "s, result=" + res + ")");
    }

    static void cancelAllJobs(Context ctx) {
        JobScheduler js = (JobScheduler) ctx.getSystemService(Context.JOB_SCHEDULER_SERVICE);
        if (js == null) return;
        js.cancel(JOB_ID_IMMEDIATE);
        js.cancel(JOB_ID_PERIODIC);
        js.cancel(JOB_ID_CHARGING);
        js.cancel(JOB_ID_DELAYED);
        Log.i(TAG, "cancelled all FoldSync watchdog jobs");
    }

    static void ensureWatchdogJobs(Context ctx) {
        if (IgniteRunner.isPaused(ctx)) {
            Log.i(TAG, "FoldSync paused by user; skipping ensureWatchdogJobs");
            return;
        }
        JobScheduler js = (JobScheduler) ctx.getSystemService(Context.JOB_SCHEDULER_SERVICE);
        if (js == null) return;

        if (js.getPendingJob(JOB_ID_PERIODIC) == null) {
            JobInfo periodic = new JobInfo.Builder(JOB_ID_PERIODIC, new ComponentName(ctx, IgniteJobService.class))
                    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
                    .setPeriodic(15L * 60L * 1000L, 5L * 60L * 1000L)
                    .setPersisted(true)
                    .build();
            int pr = js.schedule(periodic);
            Log.i(TAG, "scheduled 15m periodic watchdog job (result=" + pr + ")");
        }

        BatteryManager bm = (BatteryManager) ctx.getSystemService(Context.BATTERY_SERVICE);
        boolean charging = bm != null && bm.isCharging();
        if (!charging && js.getPendingJob(JOB_ID_CHARGING) == null) {
            JobInfo chargeJob = new JobInfo.Builder(JOB_ID_CHARGING, new ComponentName(ctx, IgniteJobService.class))
                    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
                    .setRequiresCharging(true)
                    .setMinimumLatency(4_000L)
                    .setPersisted(true)
                    .build();
            int cr = js.schedule(chargeJob);
            Log.i(TAG, "armed charger-plugin watchdog job (result=" + cr + ")");
        }
    }

    @Override
    public void onReceive(Context ctx, Intent intent) {
        String act = intent != null ? intent.getAction() : null;
        if (!Intent.ACTION_BOOT_COMPLETED.equals(act)
                && !Intent.ACTION_MY_PACKAGE_REPLACED.equals(act)) {
            return;
        }
        Log.i(TAG, "BootReceiver onReceive action=" + act);
        if (IgniteRunner.isPaused(ctx)) {
            Log.i(TAG, "FoldSync paused by user; keeping debugging off after " + act);
            IgniteRunner.requestTileRefresh(ctx);
            return;
        }
        scheduleImmediateJob(ctx);
        ensureWatchdogJobs(ctx);
    }
}

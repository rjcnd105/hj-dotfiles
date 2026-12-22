package com.hj.foldsync.boot;

import android.app.job.JobInfo;
import android.app.job.JobScheduler;
import android.content.BroadcastReceiver;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/**
 * Receives BOOT_COMPLETED / MY_PACKAGE_REPLACED and schedules a one-shot
 * unmetered-network (Wi-Fi) JobScheduler job so the app consumes 0 KB RAM
 * until trusted Wi-Fi is available, then ignites fold-watch and exits.
 */
public class BootReceiver extends BroadcastReceiver {
    private static final String TAG = "FoldSyncBoot";
    static final int JOB_ID = 49876;

    static void scheduleIgniteJob(Context ctx) {
        JobScheduler js = (JobScheduler) ctx.getSystemService(Context.JOB_SCHEDULER_SERVICE);
        if (js == null) return;
        JobInfo job = new JobInfo.Builder(JOB_ID, new ComponentName(ctx, IgniteJobService.class))
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
                .setBackoffCriteria(30_000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
                .setPersisted(true)
                .build();
        int res = js.schedule(job);
        Log.i(TAG, "scheduled IgniteJobService (result=" + res + ")");
    }

    @Override
    public void onReceive(Context ctx, Intent intent) {
        String act = intent != null ? intent.getAction() : "";
        Log.i(TAG, "BootReceiver onReceive action=" + act);
        scheduleIgniteJob(ctx);
    }
}

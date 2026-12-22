package com.hj.foldsync.boot;

import android.app.job.JobParameters;
import android.app.job.JobService;
import android.util.Log;

public class IgniteJobService extends JobService {
    private static final String TAG = "FoldSyncBoot";

    @Override
    public boolean onStartJob(JobParameters params) {
        new Thread(() -> {
            boolean ok = false;
            try {
                ok = IgniteRunner.ignite(getApplicationContext(), false);
            } catch (Throwable t) {
                Log.e(TAG, "IgniteJobService error", t);
            } finally {
                // If not on a trusted Wi-Fi yet, reschedule with backoff.
                jobFinished(params, !ok);
                if (ok) {
                    // Yield briefly so JobScheduler records completion, then release process memory.
                    try { Thread.sleep(300); } catch (InterruptedException ignored) {}
                    Runtime.getRuntime().exit(0);
                }
            }
        }, "fold-sync-ignite").start();
        return true;
    }

    @Override
    public boolean onStopJob(JobParameters params) {
        return true;
    }
}

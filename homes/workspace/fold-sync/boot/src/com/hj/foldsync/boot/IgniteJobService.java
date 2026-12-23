package com.hj.foldsync.boot;

import android.app.job.JobParameters;
import android.app.job.JobService;
import android.util.Log;

/**
 * Handles JobScheduler watchdog & boot triggers without calling Runtime.exit(0) (M2),
 * eliminating process-kill races with concurrent tile taps, receivers, or provisioning.
 */
public class IgniteJobService extends JobService {
    private static final String TAG = "FoldSyncBoot";

    @Override
    public boolean onStartJob(JobParameters params) {
        final int jobId = params.getJobId();
        final boolean force = params.getExtras().getBoolean("force", false);
        new Thread(() -> {
            IgniteRunner.Result res = IgniteRunner.Result.RETRY;
            try {
                if (IgniteRunner.isPaused(getApplicationContext())) {
                    BootReceiver.cancelAllJobs(getApplicationContext());
                    res = IgniteRunner.Result.PAUSED;
                    return;
                }
                if (jobId == BootReceiver.JOB_ID_CHARGING) {
                    Thread.sleep(3000L);
                    if (IgniteRunner.isPaused(getApplicationContext())) {
                        BootReceiver.cancelAllJobs(getApplicationContext());
                        res = IgniteRunner.Result.PAUSED;
                        return;
                    }
                }
                res = IgniteRunner.ignite(getApplicationContext(), force);
                BootReceiver.ensureWatchdogJobs(getApplicationContext());
                IgniteRunner.requestTileRefresh(getApplicationContext());
            } catch (Throwable t) {
                Log.e(TAG, "IgniteJobService error (job=" + jobId + ")", t);
            } finally {
                // H2: Do NOT reschedule on UNTRUSTED_WIFI or PAUSED.
                boolean reschedule = (jobId != BootReceiver.JOB_ID_PERIODIC)
                        && (res == IgniteRunner.Result.RETRY);
                jobFinished(params, reschedule);
            }
        }, "fold-sync-job-" + jobId).start();
        return true;
    }

    @Override
    public boolean onStopJob(JobParameters params) {
        return params.getJobId() != BootReceiver.JOB_ID_PERIODIC;
    }
}

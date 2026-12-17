package com.broka.app

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/**
 * The offline sync once a network is back, with BROKA behind the user or not
 * running (lib/services/background_sync.dart, lib/services/sync_coordinator.dart).
 *
 * A JobScheduler job with a network constraint - the platform's own, so no
 * library comes with it - scheduled by Dart when the network goes with the
 * app in the background, or the app goes to the background with no network.
 * Android runs it once a network is available, within Doze's maintenance
 * windows and the app's standby bucket; it is not persisted across a reboot
 * (the next start syncs), and a force-stopped app runs no job until opened.
 *
 * It starts a Flutter engine of its own on `backgroundSyncMain` (main.dart).
 * Dart hands the sync to the app's isolate when that is running, else syncs
 * with the saved session as it is, and answers "finished" with whether the
 * job should be tried again (with the exponential backoff set below).
 */
class BackgroundSyncJobService : JobService() {
    private val main = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private var running: JobParameters? = null

    override fun onStartJob(params: JobParameters): Boolean {
        running = params
        return try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(applicationContext)
            loader.ensureInitializationCompleteAsync(applicationContext, null, main) {
                startDart(loader.findAppBundlePath())
            }
            // A watchdog: Dart answers within its own budget. If it never
            // does (it crashed), the job ends here rather than holding its
            // wake time until the system stops it.
            main.postDelayed({ finish(false) }, TIMEOUT_MS)
            true
        } catch (e: Exception) {
            Log.w(TAG, "BACKGROUND_SYNC_NOT_STARTED error=${e.javaClass.simpleName}")
            running = null
            false
        }
    }

    private fun startDart(bundlePath: String) {
        if (running == null) return
        val flutter = try {
            FlutterEngine(applicationContext)
        } catch (e: Exception) {
            Log.w(TAG, "BACKGROUND_SYNC_ENGINE_FAILED error=${e.javaClass.simpleName}")
            finish(false)
            return
        }
        engine = flutter
        MethodChannel(flutter.dartExecutor.binaryMessenger, JOB_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "finished" -> {
                        result.success(null)
                        // After this reply: destroying the engine inside its
                        // own call would cut the answer off.
                        val retry = call.argument<Boolean>("retry") == true
                        main.post { finish(retry) }
                    }
                    else -> result.notImplemented()
                }
            }
        flutter.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(bundlePath, ENTRYPOINT)
        )
    }

    private fun finish(retry: Boolean) {
        val params = running ?: return
        running = null
        main.removeCallbacksAndMessages(null)
        engine?.destroy()
        engine = null
        jobFinished(params, retry)
    }

    override fun onStopJob(params: JobParameters): Boolean {
        // The system stopped it: the network went again, or its time ran
        // out. Tried again once the constraint holds.
        main.removeCallbacksAndMessages(null)
        running = null
        engine?.destroy()
        engine = null
        return true
    }

    companion object {
        private const val TAG = "BrokaSync"
        // Any id unique among this app's jobs; there is one.
        private const val JOB_ID = 0x5B0C
        private const val JOB_CHANNEL = "com.broka.app/background_sync_job"
        private const val ENTRYPOINT = "backgroundSyncMain"
        private const val TIMEOUT_MS = 180_000L
        // The first retry 30 s after a failed run, then doubling; Android
        // caps the backoff at five hours.
        private const val BACKOFF_MS = 30_000L

        /** One job, run once any network is available. Scheduling again
         * replaces it. */
        fun schedule(context: Context): Boolean {
            val scheduler = context.getSystemService(JobScheduler::class.java) ?: return false
            val job = JobInfo.Builder(JOB_ID, ComponentName(context, BackgroundSyncJobService::class.java))
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setBackoffCriteria(BACKOFF_MS, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
                .build()
            return try {
                scheduler.schedule(job) == JobScheduler.RESULT_SUCCESS
            } catch (e: Exception) {
                // Past the per-app limit of scheduled jobs, or the system
                // refusing: the next start or resume syncs instead.
                Log.w(TAG, "BACKGROUND_SYNC_NOT_SCHEDULED error=${e.javaClass.simpleName}")
                false
            }
        }

        fun cancel(context: Context) {
            context.getSystemService(JobScheduler::class.java)?.cancel(JOB_ID)
        }
    }
}

package de.tyverse.tuneberth.owner

import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.app.ApplicationExitInfo
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.util.AtomicFile
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.lang.ref.WeakReference
import java.util.IdentityHashMap
import java.util.UUID
import java.util.concurrent.Executors

internal object OwnerScheduleVisibility {
    var activity: WeakReference<Activity>? = null
    fun isVisible(): Boolean = activity?.get()?.let {
        !it.isFinishing && !it.isDestroyed && it.window?.decorView?.isShown == true && it.hasWindowFocus()
    } == true
}

/** A JobService owns execution time; it never opens tokens, HTTP or audio files. */
class OwnerDownloadJobService : JobService() {
    private val jobs = IdentityHashMap<JobParameters, OwnerScheduledHost>()

    override fun onStartJob(params: JobParameters): Boolean {
        if (params.jobId != OwnerDownloadSchedule.REPAIR_JOB_ID && params.jobId != OwnerDownloadSchedule.TRANSFER_JOB_ID) return false
        val mode = if (params.jobId == OwnerDownloadSchedule.REPAIR_JOB_ID) "repair"
            else if (Build.VERSION.SDK_INT >= 34 && params.isUserInitiatedJob) "uidt" else "network"
        val host = OwnerScheduledHost(UUID.randomUUID().toString(), mode) { retry ->
            if (jobs.remove(params) != null) {
                try { jobFinished(params, retry) } catch (_: RuntimeException) { /* Already withdrawn by the system. */ }
            }
        }
        jobs[params] = host
        try {
            if (mode == "uidt" && Build.VERSION.SDK_INT >= 34) {
                setNotification(params, OwnerDownloadSchedule.NOTIFICATION_ID, notification(), JOB_END_NOTIFICATION_POLICY_REMOVE)
            }
        } catch (_: RuntimeException) {
            jobs.remove(params)
            return false
        }
        OwnerDownloadSchedule.start(applicationContext, params, host)
        return true
    }

    override fun onDestroy() {
        jobs.values.toList().forEach { it.stopped = true; OfflineOwnerRegistry.stopSystemHost(it.id) }
        jobs.clear()
        super.onDestroy()
    }

    override fun onStopJob(params: JobParameters): Boolean {
        val host = jobs.remove(params)
        if (host != null) {
            host.stopped = true
            OfflineOwnerRegistry.stopSystemHost(host.id)
        }
        // Never block the main thread for Dart IO. Its reference remains held
        // until the runtime's real stop/checkpoint acknowledgement arrives.
        val userStopped = Build.VERSION.SDK_INT >= 31 && params.stopReason == JobParameters.STOP_REASON_USER
        if (userStopped) {
            OwnerDownloadSchedule.recordUserStop(applicationContext)
            OfflineOwnerRegistry.stopAllSystemHosts()
        }
        return !userStopped
    }

    private fun notification(): Notification {
        val channel = "tuneberth_offline_downloads"
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel(channel, "离线下载", NotificationManager.IMPORTANCE_LOW))
        val builder = Notification.Builder(this, channel)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("听泊 · 离线下载")
            .setContentText("正在安全保存音乐，打开应用可暂停或取消")
            .setOngoing(true)
        packageManager.getLaunchIntentForPackage(packageName)?.let {
            builder.setContentIntent(PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        }
        return builder.build()
    }
}

internal class OwnerScheduledHost(
    val id: String,
    val mode: String,
    val complete: (Boolean) -> Unit,
) {
    @Volatile var stopped = false
    var snapshot: String? = null
}

/** Serial disk + scheduler delivery. The private snapshot contains no URL or token. */
internal object OwnerDownloadSchedule {
    const val TRANSFER_JOB_ID = 0x544e420
    const val REPAIR_JOB_ID = 0x544e421
    const val NOTIFICATION_ID = 0x544e422
    private val io = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "TuneberthSchedule").apply { isDaemon = true }
    }
    private val main = Handler(Looper.getMainLooper())
    private val stopStates = java.util.concurrent.ConcurrentHashMap<String, OwnerUserStopState>()
    private val stopEvents = java.util.concurrent.ConcurrentHashMap<String, Long>()
    private val nextStopEvent = java.util.concurrent.atomic.AtomicLong()

    fun recordUserStop(context: Context) {
        val key = context.filesDir.absolutePath
        stopEvents[key] = nextStopEvent.incrementAndGet()
        io.execute {
            try {
                writeStopState(context, loadStopState(context).copy(blocked = true))
                scheduler(context).cancel(TRANSFER_JOB_ID)
            } catch (_: Exception) {
                // Keep the process-local fence even if the disk is unavailable.
                // No new transfer is granted under this observed user stop.
            }
        }
    }

    fun installRepair(context: Context, result: MethodChannel.Result) = operation(result) {
        loadStopState(context)
        val scheduler = scheduler(context)
        if (scheduler.getPendingJob(REPAIR_JOB_ID) == null) {
            check(scheduler.schedule(JobInfo.Builder(REPAIR_JOB_ID, component(context))
                .setPersisted(true)
                .setPeriodic(15L * 60 * 1000)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .build()) == JobScheduler.RESULT_SUCCESS)
        }
    }

    fun replace(context: Context, arguments: Any?, result: MethodChannel.Result) {
        val args = arguments as? Map<*, *> ?: return invalidRequest(result)
        if (args.keys != setOf("snapshot", "userInitiated") || args["snapshot"] !is String || args["userInitiated"] !is Boolean) {
            return invalidRequest(result)
        }
        val visible = args["userInitiated"] == true && OwnerScheduleVisibility.isVisible()
        val stopEvent = stopEvents[context.filesDir.absolutePath]
        operation(result) {
            val next = OwnerScheduleRecord.parse(args["snapshot"] as String)
            val previous = read(context)
            next.validateReplacement(previous)
            if (next != previous) write(context, next)
            if (visible && stopEvents[context.filesDir.absolutePath] == stopEvent) {
                writeStopState(context, loadStopState(context).clearForVisibleInteraction())
                if (stopEvent != null) stopEvents.remove(context.filesDir.absolutePath, stopEvent)
            }
            deliver(context, next, visible)
        }
    }

    fun rearm(context: Context, arguments: Any?, result: MethodChannel.Result) {
        val args = arguments as? Map<*, *> ?: return invalidRequest(result)
        if (args.keys != setOf("snapshot") || args["snapshot"] !is String) return invalidRequest(result)
        operation(result) {
            val next = OwnerScheduleRecord.parse(args["snapshot"] as String)
            val previous = read(context)
            next.validateReplacement(previous)
            if (next != previous) write(context, next)
            // A just-finished Job can still appear in getPendingJob with this
            // same revision. Explicitly replace it with ordinary scheduling.
            // Rearm never clears the user STOP fence or fabricates visibility.
            deliver(context, next, false, forceOrdinaryRearm = true)
        }
    }

    fun rearmLatest(context: Context, result: MethodChannel.Result) = operation(result) {
        // Opening the gate is a second delivery boundary: the OS may already
        // have consumed the registration made while the gate was still closed.
        // Read after preceding schedule IO, never reuse the acquire snapshot.
        val latest = read(context)
        if (latest != null) deliver(context, latest, false, forceOrdinaryRearm = true)
    }

    fun start(context: Context, params: JobParameters, host: OwnerScheduledHost) {
        io.execute {
            try {
                val record = read(context)
                if (host.mode == "repair") {
                    // Recover registration lost after AtomicFile commit. This
                    // is ordinary quota-bound work, never background UIDT.
                    if (record != null) deliver(context, record, false)
                } else if (record == null || record.targets.isEmpty() || blocked(context) ||
                    params.extras.getLong("revision", -1) != record.revision
                ) {
                    main.post { if (!host.stopped) host.complete(false) }
                    return@execute
                }
                host.snapshot = if (host.mode == "repair") null else record!!.canonical()
                main.post {
                    if (!host.stopped) {
                        if (host.mode != "repair" && stopEvents.containsKey(context.filesDir.absolutePath)) host.complete(false)
                        else OfflineOwnerRegistry.startSystemHost(context, host)
                    }
                }
            } catch (_: Exception) {
                main.post { if (!host.stopped) host.complete(true) }
            }
        }
    }

    private fun deliver(
        context: Context,
        record: OwnerScheduleRecord,
        visible: Boolean,
        forceOrdinaryRearm: Boolean = false,
    ) {
        val scheduler = scheduler(context)
        // Same-revision delivery is idempotent even when its ACK was lost. A
        // missing registration is reinstalled; an active one is not restarted,
        // unless maintenance explicitly requests an ordinary rearm.
        val hasTargets = record.targets.isNotEmpty()
        val userStopped = blocked(context)
        val decision = OwnerScheduleDelivery.decide(
            revision = record.revision,
            hasTargets = hasTargets,
            userStopped = userStopped,
            pendingRevision = if (forceOrdinaryRearm || !hasTargets || userStopped) null else
                scheduler.getPendingJob(TRANSFER_JOB_ID)?.extras?.getLong("revision", -1),
            visibleInteraction = visible,
            forceOrdinaryRearm = forceOrdinaryRearm,
        )
        if (decision.cancelTransfer) scheduler.cancel(TRANSFER_JOB_ID)
        if (!decision.scheduleTransfer) return
        val extras = PersistableBundle().apply { putLong("revision", record.revision) }
        fun build(userInitiated: Boolean): JobInfo {
            val builder = JobInfo.Builder(TRANSFER_JOB_ID, component(context))
                .setPersisted(true)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                .setExtras(extras)
                .setBackoffCriteria(30_000, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
            if (Build.VERSION.SDK_INT >= 34 && userInitiated) builder.setUserInitiated(true)
            return builder.build()
        }
        val uidt = Build.VERSION.SDK_INT >= 34 && decision.allowUserInitiated && scheduler.canRunUserInitiatedJobs()
        val outcome = try { scheduler.schedule(build(uidt)) } catch (failure: RuntimeException) {
            if (!uidt) throw failure
            JobScheduler.RESULT_FAILURE
        }
        // Visibility may have changed during IO. Keep the durable outbox and
        // use an ordinary interruptible job rather than fake a UIDT success.
        check(outcome == JobScheduler.RESULT_SUCCESS ||
            (uidt && scheduler.schedule(build(false)) == JobScheduler.RESULT_SUCCESS))
    }

    private fun scheduler(context: Context): JobScheduler {
        val scheduler = context.getSystemService(JobScheduler::class.java)
        return if (Build.VERSION.SDK_INT >= 34) scheduler.forNamespace("tuneberth.offline") else scheduler
    }
    private fun component(context: Context) = ComponentName(context, OwnerDownloadJobService::class.java)
    private fun file(context: Context) = AtomicFile(File(context.filesDir, "offline_system_schedule.json"))
    private fun stopFile(context: Context) = AtomicFile(File(context.filesDir, "offline_system_user_stop.txt"))
    private fun loadStopState(context: Context): OwnerUserStopState {
        val key = context.filesDir.absolutePath
        stopStates[key]?.let { return it }
        val atomic = stopFile(context)
        var state = if (!atomic.baseFile.exists() && !File(atomic.baseFile.path + ".bak").exists()) OwnerUserStopState()
            else atomic.openRead().use {
                require(it.channel.size() <= 64)
                OwnerUserStopState.parse(it.readBytes().toString(Charsets.US_ASCII))
            }
        if (Build.VERSION.SDK_INT >= 30) {
            val processName = Application.getProcessName()
            val exit = context.getSystemService(ActivityManager::class.java)
                .getHistoricalProcessExitReasons(context.packageName, 0, 10)
                .firstOrNull { it.processName == processName }
            if (exit != null) {
                state = state.observeExit(exit.timestamp, exit.reason == ApplicationExitInfo.REASON_USER_REQUESTED)
            }
        }
        writeStopState(context, state)
        return state
    }
    private fun writeStopState(context: Context, state: OwnerUserStopState) {
        val atomic = stopFile(context)
        val output = atomic.startWrite()
        try {
            output.write(state.encode().toByteArray(Charsets.US_ASCII))
            atomic.finishWrite(output)
            stopStates[context.filesDir.absolutePath] = state
        } catch (failure: Throwable) { atomic.failWrite(output); throw failure }
    }
    private fun blocked(context: Context): Boolean = loadStopState(context).blocked ||
        stopEvents.containsKey(context.filesDir.absolutePath)
    private fun read(context: Context): OwnerScheduleRecord? {
        val atomic = file(context)
        if (!atomic.baseFile.exists() && !File(atomic.baseFile.path + ".bak").exists()) return null
        val bytes = atomic.openRead().use { stream ->
            require(stream.channel.size() <= OwnerScheduleRecord.MAX_BYTES)
            stream.readBytes()
        }
        require(bytes.size <= OwnerScheduleRecord.MAX_BYTES)
        return OwnerScheduleRecord.parse(bytes.toString(Charsets.UTF_8))
    }
    private fun write(context: Context, record: OwnerScheduleRecord) {
        val atomic = file(context)
        val output = atomic.startWrite()
        try {
            output.write(record.canonical().toByteArray(Charsets.UTF_8))
            atomic.finishWrite(output)
        } catch (failure: Throwable) {
            atomic.failWrite(output)
            throw failure
        }
    }
    private fun operation(result: MethodChannel.Result, action: () -> Unit) {
        io.execute {
            try {
                action()
                main.post { result.success(null) }
            } catch (_: Exception) {
                main.post { result.error("schedule_unavailable", "Offline scheduling is unavailable.", null) }
            }
        }
    }
}

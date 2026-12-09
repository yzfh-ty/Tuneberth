package de.tyverse.tuneberth.owner

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin
import com.tekartik.sqflite.SqflitePlugin
import de.tyverse.tuneberth.auth.AndroidCredentialStorePlugin
import de.tyverse.tuneberth.saf.AndroidSafMediaStorePlugin
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.sharedpreferences.SharedPreferencesPlugin
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.CompletableFuture

internal enum class OwnerPhase { STARTING, READY, STOPPING, FAILED, CLOSED }

internal class OwnerHostState(val host: OwnerScheduledHost) {
    var started = false
    var stopping = false
}

internal class OwnerSession(val context: Context) {
    val bootId: String = UUID.randomUUID().toString()
    val ready = CompletableFuture<Unit>()
    val stopped = CompletableFuture<Unit>()
    val references = OwnerReferenceLedger()
    val clients = linkedMapOf<String, AndroidOwnerPlugin>()
    val systemHosts = linkedMapOf<String, OwnerHostState>()
    val systemReferences = OwnerSystemHostLedger()
    val maintenanceGate = OwnerMaintenanceGate()
    var maintenanceOpening: CompletableFuture<Unit>? = null
    var phase = OwnerPhase.STARTING
    var pendingAttaches = 0
    var pendingDetaches = 0
    var engine: FlutterEngine? = null
    var runtimeChannel: MethodChannel? = null
    var destroying = false

    private fun engineContext() = OwnerEngineContext(
        bootId = bootId,
        filesPath = context.filesDir.absolutePath,
        cachePath = context.cacheDir.absolutePath,
    )

    fun runtimeContextSnapshot(): Map<String, Any> = engineContext().runtimeSnapshot()

    fun uiHandshake(connectionId: String): Map<String, Any> =
        engineContext().uiHandshake(connectionId)
}

/**
 * Process-local single owner. All state transitions run on the Android main
 * thread. A failed startup/drain remains a retained FAILED session: uncertainty
 * never grants permission to start a second filesystem writer.
 */
internal object OfflineOwnerRegistry {
    private val main = Handler(Looper.getMainLooper())
    private var current: OwnerSession? = null
    private const val START_TIMEOUT_MS = 30_000L
    private const val DRAIN_TIMEOUT_MS = 60_000L

    private fun checkMain() = check(Looper.myLooper() == Looper.getMainLooper())

    fun startSystemHost(context: Context, host: OwnerScheduledHost) {
        checkMain()
        if (host.stopped) return
        var session = current
        if (session?.phase == OwnerPhase.STOPPING) {
            session.stopped.whenComplete { _, failure -> main.post {
                if (!host.stopped) {
                    if (failure == null) startSystemHost(context, host) else host.complete(true)
                }
            } }
            return
        }
        if (session?.phase == OwnerPhase.FAILED) {
            host.complete(true)
            return
        }
        val newSession = session == null || session.phase == OwnerPhase.CLOSED
        if (newSession) {
            session = OwnerSession(context.applicationContext)
            current = session
        }
        val owner = session!!
        if (owner.phase == OwnerPhase.READY && owner.maintenanceGate.blocked) {
            host.complete(false)
            return
        }
        owner.systemReferences.reserve(host.id)
        owner.systemHosts[host.id] = OwnerHostState(host)
        owner.ready.whenComplete { _, failure ->
            checkMain()
            if (failure != null) {
                if (!host.stopped) host.complete(true)
            } else pumpSystemHosts(owner)
        }
        if (newSession) start(owner)
    }

    fun stopSystemHost(hostId: String) {
        checkMain()
        val session = current ?: return
        val state = session.systemHosts[hostId] ?: return
        if (state.stopping) return
        state.stopping = true
        if (!state.started) {
            releaseSystemHost(session, state)
            return
        }
        main.postDelayed({
            if (session.systemHosts[hostId] === state && state.stopping) fail(session)
        }, DRAIN_TIMEOUT_MS)
        try {
            session.runtimeChannel?.invokeMethod("stopHost", hostId, object : MethodChannel.Result {
                override fun success(value: Any?) {
                    if (session.systemHosts[hostId] !== state) return
                    if (value != null) fail(session) else releaseSystemHost(session, state)
                }
                override fun error(code: String, message: String?, details: Any?) {
                    if (session.systemHosts[hostId] === state) fail(session)
                }
                override fun notImplemented() {
                    if (session.systemHosts[hostId] === state) fail(session)
                }
            }) ?: fail(session)
        } catch (_: Exception) { fail(session) }
    }

    fun stopAllSystemHosts() {
        checkMain()
        val session = current ?: return
        // Withdraw queued grants before stopping the active host. Its drain
        // must not pump another host in between the two operations.
        val pending = session.systemHosts.values.filter { !it.started }.toList()
        pending.forEach { it.stopping = true }
        pending.forEach { releaseSystemHost(session, it) }
        session.systemReferences.activeId?.let(::stopSystemHost)
    }

    private fun releaseSystemHost(session: OwnerSession, state: OwnerHostState) {
        if (session.systemHosts[state.host.id] !== state) return
        session.systemHosts.remove(state.host.id)
        session.systemReferences.release(state.host.id)
        if (!state.host.stopped) state.host.complete(false)
        pumpSystemHosts(session)
        maybeDrain(session)
    }

    private fun pumpSystemHosts(session: OwnerSession) {
        if (current !== session || session.phase != OwnerPhase.READY || session.maintenanceGate.blocked) return
        // An OS callback can arrive during the opening rearm IO. Keep it
        // queued until that transition's actual success ACK has been sent.
        if (session.maintenanceOpening?.let { !it.isDone || it.isCompletedExceptionally } == true) return
        val active = session.systemReferences.activeId?.let(session.systemHosts::get)
        val next = session.systemHosts.values.firstOrNull { !it.started && !it.stopping }
        if (active != null) {
            // Periodic repair must not interrupt a long user-initiated transfer.
            // A replacement transfer must wait for the preceding checkpoint.
            if (session.systemHosts.values.any { !it.started && !it.stopping && it.host.mode != "repair" }) {
                stopSystemHost(active.host.id)
            }
            return
        }
        if (next == null) return
        if (next.host.stopped) {
            releaseSystemHost(session, next)
            return
        }
        session.systemReferences.activate(next.host.id)
        next.started = true
        try {
            session.runtimeChannel?.invokeMethod("startHost", mapOf(
                "hostId" to next.host.id, "mode" to next.host.mode, "snapshot" to next.host.snapshot,
            ), object : MethodChannel.Result {
                override fun success(value: Any?) {
                    if (session.systemHosts[next.host.id] === next && value != null) fail(session)
                }
                override fun error(code: String, message: String?, details: Any?) {
                    if (session.systemHosts[next.host.id] === next) fail(session)
                }
                override fun notImplemented() {
                    if (session.systemHosts[next.host.id] === next) fail(session)
                }
            }) ?: fail(session)
        } catch (_: Exception) { fail(session) }
    }

    private fun releaseBlockedSystemHosts(session: OwnerSession) {
        if (!session.maintenanceGate.blocked) return
        // Never stop an active host here: Dart owns its real suspension/drain.
        // With the gate already closed, each release cannot pump its successor.
        session.systemHosts.values.filter { !it.started }.toList().forEach {
            it.stopping = true
            releaseSystemHost(session, it)
        }
    }

    private fun setMaintenanceGate(session: OwnerSession, arguments: Any?, result: MethodChannel.Result) {
        val needsRearm = session.maintenanceGate.update(arguments)
        if (session.maintenanceGate.blocked) {
            releaseBlockedSystemHosts(session)
            // Closing only fences main-thread admission. Dart still owns the
            // active host drain; do not await a stopHost callback or schedule IO.
            result.success(null)
            return
        }
        var opening = session.maintenanceOpening
        if (needsRearm) {
            val completion = CompletableFuture<Unit>()
            opening = completion
            session.maintenanceOpening = completion
            OwnerDownloadSchedule.rearmLatest(session.context, object : MethodChannel.Result {
                override fun success(value: Any?) {
                    if (value == null) completion.complete(Unit)
                    else completion.completeExceptionally(IllegalStateException("Schedule rearm unavailable"))
                }
                override fun error(code: String, message: String?, details: Any?) {
                    completion.completeExceptionally(IllegalStateException("Schedule rearm unavailable"))
                }
                override fun notImplemented() {
                    completion.completeExceptionally(IllegalStateException("Schedule rearm unavailable"))
                }
            })
        }
        // Retain this transition's completed success/failure too. A duplicate
        // open confirms the same result; it cannot hide failed schedule IO or
        // schedule a second replacement. A newer blocked->open replaces it.
        fun acknowledge(failure: Throwable?) {
            checkMain()
            if (failure != null) {
                // The gate is already open and delivery may have happened. The
                // caller must withdraw that uncertainty with a newer close.
                result.error("schedule_unavailable", "Offline scheduling is unavailable.", null)
            } else {
                result.success(null)
                // Deliver only after the actual rearm ACK. A duplicate open
                // shares an in-flight rearm but never restarts an active job.
                main.post { pumpSystemHosts(session) }
            }
        }
        if (opening == null) acknowledge(null)
        else opening.whenComplete { _, failure -> acknowledge(failure) }
    }

    fun attach(context: Context, client: AndroidOwnerPlugin, result: MethodChannel.Result) {
        checkMain()
        if (!client.attached) return
        val existing = current
        if (existing == null) {
            val session = OwnerSession(context.applicationContext)
            current = session
            awaitAttach(session, client, result)
            start(session)
            return
        }
        when (existing.phase) {
            OwnerPhase.STARTING, OwnerPhase.READY -> awaitAttach(existing, client, result)
            OwnerPhase.STOPPING -> {
                // Every new attach joins this exact stop, including its failure.
                // It cannot race another engine against an unconfirmed drain.
                existing.stopped.whenComplete { _, failure ->
                    main.post {
                        if (!client.attached) return@post
                        if (failure != null) ownerUnavailable(result)
                        else attach(context, client, result)
                    }
                }
            }
            OwnerPhase.FAILED -> ownerUnavailable(result)
            OwnerPhase.CLOSED -> {
                // CLOSED is normally removed before stopped is completed.
                if (current === existing) current = null
                attach(context, client, result)
            }
        }
    }

    private fun awaitAttach(
        session: OwnerSession,
        client: AndroidOwnerPlugin,
        result: MethodChannel.Result,
    ) {
        session.pendingAttaches++
        session.ready.whenComplete { _, failure ->
            checkMain()
            try {
                if (!client.attached) return@whenComplete
                if (failure != null || current !== session || session.phase != OwnerPhase.READY) {
                    ownerUnavailable(result)
                    return@whenComplete
                }
                val connectionId = UUID.randomUUID().toString()
                session.references.addConnection(connectionId, client.clientId)
                session.clients[client.clientId] = client
                result.success(
                    JSONObject(session.uiHandshake(connectionId)).toString(),
                )
            } catch (_: Exception) {
                fail(session)
                if (client.attached) ownerUnavailable(result)
            } finally {
                session.pendingAttaches--
                maybeDrain(session)
            }
        }
    }

    private fun start(session: OwnerSession) {
        main.postDelayed({
            if (session.phase == OwnerPhase.STARTING) fail(session)
        }, START_TIMEOUT_MS)
        try {
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(session.context)
            loader.ensureInitializationCompleteAsync(session.context, null, main) {
                if (current !== session || session.phase != OwnerPhase.STARTING) {
                    return@ensureInitializationCompleteAsync
                }
                try {
                    // Never run GeneratedPluginRegistrant here. In particular,
                    // audio_service attach can launch the full player's main.
                    val engine = FlutterEngine(session.context, null, false)
                    session.engine = engine
                    engine.addEngineLifecycleListener(object : FlutterEngine.EngineLifecycleListener {
                        override fun onPreEngineRestart() = fail(session)

                        override fun onEngineWillDestroy() {
                            if (!session.destroying) fail(session)
                        }
                    })
                    engine.plugins.add(AndroidCredentialStorePlugin())
                    engine.plugins.add(AndroidSafMediaStorePlugin())
                    engine.plugins.add(FlutterSecureStoragePlugin())
                    engine.plugins.add(SharedPreferencesPlugin())
                    engine.plugins.add(SqflitePlugin())
                    engine.plugins.add(OwnerRuntimeBridge(session))
                    engine.dartExecutor.executeDartEntrypoint(
                        DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "tuneberthOwnerMain"),
                    )
                } catch (_: Exception) {
                    // Retain even a partially attached engine. Its ownership is
                    // unconfirmed until a real drain can be proved.
                    fail(session)
                }
            }
        } catch (_: Exception) {
            fail(session)
        }
    }

    fun exchange(client: AndroidOwnerPlugin, frame: String, result: MethodChannel.Result) {
        checkMain()
        val session = current ?: return ownerUnavailable(result)
        val header = OwnerWireFrame.parse(frame)
        val connectionId = header.connectionId ?: throw InvalidOwnerFrame()
        if (header.bootId != session.bootId || !session.references.owns(connectionId, client.clientId)) {
            throw InvalidOwnerFrame()
        }
        if (session.phase != OwnerPhase.READY) return ownerUnavailable(result)
        val channel = session.runtimeChannel ?: return ownerUnavailable(result)
        val lease = try {
            session.references.beginExchange(connectionId, client.clientId)
        } catch (_: IllegalStateException) {
            result.error("owner_busy", "Too many owner requests are pending.", null)
            return
        }
        try {
            channel.invokeMethod(
                "exchange",
                mapOf("connectionId" to connectionId, "frame" to frame),
                object : MethodChannel.Result {
                    override fun success(value: Any?) {
                        lease.release()
                        try {
                            val reply = value as? String ?: throw InvalidOwnerFrame()
                            OwnerWireFrame.connection(reply, session.bootId, connectionId)
                            if (session.phase != OwnerPhase.READY ||
                                !session.references.owns(connectionId, client.clientId)
                            ) {
                                if (client.attached) ownerUnavailable(result)
                            } else if (client.attached) result.success(reply)
                        } catch (_: Exception) {
                            fail(session)
                            if (client.attached) ownerUnavailable(result)
                        } finally {
                            maybeDrain(session)
                        }
                    }

                    override fun error(code: String, message: String?, details: Any?) {
                        lease.release()
                        // Error details may contain credentials or private paths.
                        if (client.attached) ownerUnavailable(result)
                        maybeDrain(session)
                    }

                    override fun notImplemented() {
                        lease.release()
                        fail(session)
                        if (client.attached) ownerUnavailable(result)
                    }
                },
            )
        } catch (_: Exception) {
            // No reply proves whether dispatch occurred. Retain this reference
            // and failed owner rather than use a timeout as a second-writer lease.
            fail(session)
            if (client.attached) ownerUnavailable(result)
        }
    }

    fun detach(client: AndroidOwnerPlugin, connectionId: String, result: MethodChannel.Result) {
        checkMain()
        val session = current ?: throw InvalidOwnerFrame()
        if (!session.references.owns(connectionId, client.clientId)) throw InvalidOwnerFrame()
        session.pendingDetaches++
        session.references.removeConnection(connectionId, client.clientId)
        if (!session.references.hasClient(client.clientId)) session.clients.remove(client.clientId)
        forwardDetach(session, connectionId, result, client)
    }

    fun detachClient(client: AndroidOwnerPlugin) {
        checkMain()
        val session = current ?: return
        val connections = session.references.removeClient(client.clientId)
        session.clients.remove(client.clientId)
        // Reserve the entire batch before any result can trigger a drain.
        session.pendingDetaches += connections.size
        connections.forEach { forwardDetach(session, it, null, null) }
        maybeDrain(session)
    }

    private fun forwardDetach(
        session: OwnerSession,
        connectionId: String,
        result: MethodChannel.Result?,
        client: AndroidOwnerPlugin?,
    ) {
        val channel = session.runtimeChannel
        if (channel == null) {
            fail(session)
            if (result != null && client?.attached == true) ownerUnavailable(result)
            return
        }
        try {
            channel.invokeMethod("detach", connectionId, object : MethodChannel.Result {
                override fun success(value: Any?) {
                    session.pendingDetaches--
                    if (value != null) {
                        fail(session)
                        if (result != null && client?.attached == true) ownerUnavailable(result)
                    } else {
                        if (result != null && client?.attached == true) result.success(null)
                        maybeDrain(session)
                    }
                }

                override fun error(code: String, message: String?, details: Any?) {
                    session.pendingDetaches--
                    fail(session)
                    if (result != null && client?.attached == true) ownerUnavailable(result)
                }

                override fun notImplemented() {
                    session.pendingDetaches--
                    fail(session)
                    if (result != null && client?.attached == true) ownerUnavailable(result)
                }
            })
        } catch (_: Exception) {
            fail(session)
            if (result != null && client?.attached == true) ownerUnavailable(result)
        }
    }

    fun runtimeCall(session: OwnerSession, call: MethodCall, result: MethodChannel.Result) {
        checkMain()
        if (current !== session || session.phase == OwnerPhase.CLOSED) {
            ownerUnavailable(result)
            return
        }
        try {
            when (call.method) {
                "context" -> {
                    noArguments(call)
                    result.success(session.runtimeContextSnapshot())
                }
                "installScheduleRepair" -> {
                    noArguments(call)
                    OwnerDownloadSchedule.installRepair(session.context, result)
                }
                "replaceSchedule" -> OwnerDownloadSchedule.replace(session.context, call.arguments, result)
                "setMaintenanceGate" -> setMaintenanceGate(session, call.arguments, result)
                "rearmSchedule" -> {
                    if (!session.maintenanceGate.blocked) throw InvalidOwnerFrame()
                    OwnerDownloadSchedule.rearm(session.context, call.arguments, result)
                }
                "finishHost" -> {
                    val hostId = call.arguments as? String ?: throw InvalidOwnerFrame()
                    if (hostId.isEmpty() || hostId.length > 128) throw InvalidOwnerFrame()
                    session.systemHosts[hostId]?.let { releaseSystemHost(session, it) }
                    result.success(null)
                }
                "ready" -> {
                    noArguments(call)
                    if (session.phase != OwnerPhase.STARTING) {
                        ownerUnavailable(result)
                        return
                    }
                    session.phase = OwnerPhase.READY
                    result.success(null)
                    // Let Dart receive its startup ACK before the first exchange
                    // or the no-client drain is sent back into that isolate.
                    main.post {
                        if (session.phase == OwnerPhase.READY) {
                            releaseBlockedSystemHosts(session)
                            session.ready.complete(Unit)
                        }
                        maybeDrain(session)
                    }
                }
                "active" -> {
                    val active = call.arguments as? Boolean ?: throw InvalidOwnerFrame()
                    if (session.phase == OwnerPhase.FAILED ||
                        (active && session.phase == OwnerPhase.STOPPING)
                    ) {
                        if (active) fail(session)
                        ownerUnavailable(result)
                        return
                    }
                    session.references.setActiveDownloads(active)
                    result.success(null)
                    maybeDrain(session)
                }
                "failed" -> {
                    noArguments(call)
                    fail(session)
                    result.success(null)
                }
                "event" -> {
                    val arguments = call.arguments as? Map<*, *> ?: throw InvalidOwnerFrame()
                    if (arguments.keys != setOf("connectionId", "frame")) throw InvalidOwnerFrame()
                    val rawTarget = arguments["connectionId"]
                    val target = when (rawTarget) {
                        null -> null
                        is String -> rawTarget.also {
                            if (it.isEmpty() || it.length > 128) throw InvalidOwnerFrame()
                        }
                        else -> throw InvalidOwnerFrame()
                    }
                    val frame = arguments["frame"] as? String ?: throw InvalidOwnerFrame()
                    OwnerWireFrame.event(frame, session.bootId, target)
                    if (session.phase != OwnerPhase.READY && session.phase != OwnerPhase.STARTING) {
                        ownerUnavailable(result)
                        return
                    }
                    if (target == null) {
                        // One UI engine may own several logical connections.
                        // A broadcast frame has connectionId:null and is emitted
                        // once per engine, not once per connection.
                        session.clients.values.toList().forEach { it.event(frame) }
                    } else {
                        val owner = session.references.ownerOf(target)
                        if (owner != null) session.clients[owner]?.event(frame)
                        // A late event for a detached connection is harmless.
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (_: InvalidOwnerFrame) {
            invalidRequest(result)
        } catch (_: Exception) {
            fail(session)
            ownerUnavailable(result)
        }
    }

    fun runtimeDetached(session: OwnerSession) {
        checkMain()
        if (!session.destroying && session.phase != OwnerPhase.CLOSED) fail(session)
    }

    private fun noArguments(call: MethodCall) {
        if (call.arguments != null) throw InvalidOwnerFrame()
    }

    private fun maybeDrain(session: OwnerSession) {
        checkMain()
        if (current !== session || session.phase != OwnerPhase.READY ||
            session.references.referenceCount != 0 ||
            session.systemReferences.referenceCount != 0 ||
            session.pendingAttaches != 0 || session.pendingDetaches != 0
        ) return
        session.phase = OwnerPhase.STOPPING
        main.postDelayed({
            if (session.phase == OwnerPhase.STOPPING) fail(session)
        }, DRAIN_TIMEOUT_MS)
        val channel = session.runtimeChannel
        if (channel == null) {
            fail(session)
            return
        }
        try {
            channel.invokeMethod("drain", null, object : MethodChannel.Result {
                override fun success(value: Any?) {
                    if (session.phase != OwnerPhase.STOPPING) return
                    if (value != null || session.references.referenceCount != 0 ||
                        session.systemReferences.referenceCount != 0 ||
                        session.pendingAttaches != 0 || session.pendingDetaches != 0
                    ) {
                        fail(session)
                        return
                    }
                    try {
                        session.destroying = true
                        session.engine?.destroy()
                        session.engine = null
                        session.phase = OwnerPhase.CLOSED
                        if (current === session) current = null
                        session.stopped.complete(Unit)
                    } catch (_: Exception) {
                        session.destroying = false
                        fail(session)
                    }
                }

                override fun error(code: String, message: String?, details: Any?) = fail(session)
                override fun notImplemented() = fail(session)
            })
        } catch (_: Exception) {
            fail(session)
        }
    }

    private fun fail(session: OwnerSession) {
        checkMain()
        if (session.phase == OwnerPhase.CLOSED || session.phase == OwnerPhase.FAILED) return
        session.phase = OwnerPhase.FAILED
        session.ready.completeExceptionally(IllegalStateException("Owner unavailable"))
        session.stopped.completeExceptionally(IllegalStateException("Owner unavailable"))
        session.clients.values.toList().forEach { it.closed(session.bootId) }
        session.systemHosts.values.toList().forEach {
            // Finish the OS callback, while retaining every uncertain engine
            // and ledger reference. A retry cannot create a second writer.
            if (!it.host.stopped) it.host.complete(true)
        }
    }
}

/** Only this bridge, not AndroidOwnerPlugin, is registered on the owner engine. */
internal class OwnerRuntimeBridge(private val session: OwnerSession) :
    FlutterPlugin, MethodChannel.MethodCallHandler {
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        session.runtimeChannel = MethodChannel(binding.binaryMessenger, "tuneberth/owner_runtime").also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        session.runtimeChannel?.setMethodCallHandler(null)
        session.runtimeChannel = null
        OfflineOwnerRegistry.runtimeDetached(session)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        OfflineOwnerRegistry.runtimeCall(session, call, result)
    }
}

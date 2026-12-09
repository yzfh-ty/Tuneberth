package de.tyverse.tuneberth.saf

import java.io.Closeable

internal class SafStorageFailure(val code: String) : Exception(code)

/** Owns late opens and failed closes. Sending cancellation is never a drain
 * acknowledgement: the operation must also leave its resource scopes. */
internal class SafStorageResourceScope {
    private val monitor = Any()
    private val resources = mutableSetOf<Closeable>()
    private val permits = mutableSetOf<AutoCloseable>()
    private val cancellationSignals = mutableSetOf<Closeable>()
    private var workerFinished = false
    @Volatile private var cancelled = false

    fun check() {
        if (cancelled || Thread.currentThread().isInterrupted) {
            throw SafStorageFailure("STORE_CANCELLED")
        }
    }

    fun <T : Closeable> attach(resource: T): T {
        synchronized(monitor) {
            resources.add(resource)
            if (!cancelled) return resource
        }
        close(resource)
        throw SafStorageFailure("STORE_CANCELLED")
    }

    fun hold(permit: AutoCloseable) {
        synchronized(monitor) { permits.add(permit) }
        check()
    }

    fun registerCancellation(signal: Closeable) {
        synchronized(monitor) { cancellationSignals.add(signal) }
        check()
    }

    fun cancelSignals() {
        val signals = synchronized(monitor) { cancelled = true; cancellationSignals.toList() }
        signals.forEach { it.close() }
    }

    private fun releasePermitsWhenDrained() {
        synchronized(monitor) {
            if (!workerFinished || resources.isNotEmpty()) return
            cancellationSignals.clear()
            permits.toList().forEach { it.close(); permits.remove(it) }
        }
    }

    fun close(resource: Closeable) {
        try {
            synchronized(resource) {
                if (synchronized(monitor) { !resources.contains(resource) }) return
                resource.close()
                synchronized(monitor) { resources.remove(resource) }
            }
            releasePermitsWhenDrained()
        } catch (_: Exception) {
            throw SafStorageFailure("STORE_CLOSE_FAILED")
        }
    }

    fun cancel() {
        val closing = synchronized(monitor) {
            cancelled = true
            resources.toList()
        }
        var failed = false
        closing.forEach {
            try { close(it) }
            catch (_: Exception) { failed = true }
        }
        if (failed) throw SafStorageFailure("STORE_CLOSE_FAILED")
    }

    fun closeRemaining() {
        synchronized(monitor) { workerFinished = true }
        val closing = synchronized(monitor) { resources.toList() }
        var failed = false
        closing.forEach {
            try { close(it) }
            catch (_: Exception) { failed = true }
        }
        if (failed) throw SafStorageFailure("STORE_CLOSE_FAILED")
        releasePermitsWhenDrained()
    }

    val hasOpenResources: Boolean get() = synchronized(monitor) { resources.isNotEmpty() || permits.isNotEmpty() }
}

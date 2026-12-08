package de.tyverse.tuneberth.saf

import java.io.Closeable
import java.io.InputStream
import java.security.MessageDigest

/** A fresh, complete audio read. Its budget is the expected content plus one
 * sentinel byte, independent of the backup importer's archive-size ceiling. */
internal object FreshDocumentContentReader {
    const val MAX_EXACT_BYTES = 9_007_199_254_740_991L

    data class Fingerprint(val sha1: String, val byteSize: Long)

    class Failure(val code: String) : Exception(code)

    fun read(
        stream: InputStream,
        expectedSha1: String,
        expectedBytes: Long,
        check: () -> Unit,
    ): Fingerprint {
        if (expectedBytes !in 1..MAX_EXACT_BYTES ||
            !Regex("^[0-9a-fA-F]{40}$").matches(expectedSha1)) {
            throw Failure("INVALID_TARGET")
        }
        val digest = MessageDigest.getInstance("SHA-1")
        val buffer = ByteArray(64 * 1024)
        var total = 0L
        while (true) {
            check()
            val wanted = minOf(buffer.size.toLong(), expectedBytes - total + 1).toInt()
            val count = stream.read(buffer, 0, wanted)
            check()
            if (count < 0) break
            if (count == 0) {
                // A broken provider must not spin forever returning zero.
                val value = stream.read()
                check()
                if (value < 0) break
                total++
                if (total > expectedBytes) throw Failure("CONTENT_MISMATCH")
                digest.update(value.toByte())
            } else {
                total += count
                if (total > expectedBytes) throw Failure("CONTENT_MISMATCH")
                digest.update(buffer, 0, count)
            }
        }
        if (total != expectedBytes) throw Failure("CONTENT_MISMATCH")
        val actual = digest.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
        if (!actual.equals(expectedSha1, ignoreCase = true)) throw Failure("CONTENT_MISMATCH")
        check()
        return Fingerprint(actual, total)
    }
}

/** Cancellation owns the actual cursor and stream, including a race where a
 * provider returns a newly opened resource just after cancellation. */
internal class VerificationResourceScope {
    private val lock = Any()
    private val resources = mutableSetOf<Closeable>()
    @Volatile private var cancelled = false

    fun check() {
        if (cancelled || Thread.currentThread().isInterrupted) {
            throw FreshDocumentContentReader.Failure("VERIFY_CANCELLED")
        }
    }

    fun <T : Closeable> attach(resource: T): T {
        synchronized(lock) {
            resources.add(resource)
            if (!cancelled) {
                return resource
            }
        }
        try { resource.close(); detach(resource) }
        catch (_: Exception) { throw FreshDocumentContentReader.Failure("VERIFY_CLOSE_FAILED") }
        throw FreshDocumentContentReader.Failure("VERIFY_CANCELLED")
    }

    fun detach(resource: Closeable) { synchronized(lock) { resources.remove(resource) } }

    val hasOpenResources: Boolean get() = synchronized(lock) { resources.isNotEmpty() }

    fun cancel() {
        val closing = synchronized(lock) {
            cancelled = true
            resources.toList()
        }
        var failed = false
        closing.forEach {
            try { it.close(); detach(it) }
            catch (_: Exception) { failed = true }
        }
        if (failed) throw FreshDocumentContentReader.Failure("VERIFY_CLOSE_FAILED")
    }
}

/** Main-thread completion bookkeeping: neither a sent cancellation nor a
 * finished reader alone is proof that all cancellation-owned closes settled.
 * A permanently blocked provider may prevent closure indefinitely; this gate
 * deliberately has no timeout that could fabricate a successful drain. */
internal class VerificationCompletionGate {
    private var readerFinished = false
    private var cancellationTasks = 0

    fun requestCancellation(tasks: Int = 1): Boolean {
        require(tasks > 0)
        if (cancellationTasks > 0) return false
        cancellationTasks = tasks
        return true
    }

    fun readerFinished() { readerFinished = true }
    fun cancellationFinished() { check(cancellationTasks > 0); cancellationTasks-- }
    val cancellationPending: Boolean get() = cancellationTasks > 0
    val ready: Boolean get() = readerFinished && cancellationTasks == 0
}

/** Uses provider-returned parent/child identities, never URI text containment.
 * Works on API 24–28 without relying on the later isChildDocument API. */
internal object VerifiedDocumentAncestry {
    data class Child(val id: String, val directory: Boolean)

    fun proves(
        rootId: String,
        targetId: String,
        maxDocuments: Int,
        maxDepth: Int,
        check: () -> Unit,
        children: (String) -> List<Child>,
    ): Boolean {
        if (rootId.isBlank() || targetId.isBlank() || maxDocuments < 1 || maxDepth < 0) return false
        check()
        if (rootId == targetId) return true
        val pending = java.util.ArrayDeque<Pair<String, Int>>()
        val visited = mutableSetOf(rootId)
        pending.add(rootId to 0)
        var count = 0
        while (pending.isNotEmpty()) {
            check()
            val (parent, depth) = pending.removeFirst()
            if (depth >= maxDepth) throw FreshDocumentContentReader.Failure("ANCESTRY_UNPROVEN")
            for (child in children(parent)) {
                check()
                if (++count > maxDocuments || child.id.isBlank()) {
                    throw FreshDocumentContentReader.Failure("ANCESTRY_UNPROVEN")
                }
                if (child.id == targetId) return true
                if (child.directory && visited.add(child.id)) pending.add(child.id to depth + 1)
            }
        }
        return false
    }
}

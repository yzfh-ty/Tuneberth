package de.tyverse.tuneberth.saf

import java.util.concurrent.atomic.AtomicBoolean

/** Retried cancellation gets a new ACK, while the original Flutter Result is
 * terminal even when a provider close failed and the operation stayed owned. */
internal class SafStorageReplyGate {
    private val sent = AtomicBoolean(false)
    fun replyOnce(reply: () -> Unit) {
        if (sent.compareAndSet(false, true)) reply()
    }
}

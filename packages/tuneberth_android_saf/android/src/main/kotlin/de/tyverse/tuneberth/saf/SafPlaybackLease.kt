package de.tyverse.tuneberth.saf

import java.io.Closeable

/** A borrowed playback descriptor keeps its registry reader until close succeeds. */
internal class SafPlaybackLease<T : Closeable>(val descriptor: T, private val permit: AutoCloseable) : Closeable {
    private var closed = false
    @Synchronized override fun close() {
        if (closed) return
        descriptor.close()
        permit.close()
        closed = true
    }
}

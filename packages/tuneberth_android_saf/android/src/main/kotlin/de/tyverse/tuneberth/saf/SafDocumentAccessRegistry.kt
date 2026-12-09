package de.tyverse.tuneberth.saf

/** A process-wide document identity, independent from the tree URI spelling. */
internal data class SafDocumentKey(val authority: String, val documentId: String)

/** Readers never wait behind a deletion on the playback worker pool: waiting
 * there would prevent the release that the deletion itself is waiting for.
 * Exclusive storage workers install a barrier before waiting for readers. */
internal class SafDocumentAccessRegistry {
    companion object {
        val process = SafDocumentAccessRegistry()
    }

    private class State {
        var readers = 0
        var exclusive = false
        var exclusiveWaiters = 0
    }

    class Busy : Exception("DOCUMENT_BUSY")
    private val monitor = Object()
    private val states = mutableMapOf<SafDocumentKey, State>()

    inner class Permit internal constructor(
        private val key: SafDocumentKey,
        private val read: Boolean,
    ) : AutoCloseable {
        private var released = false
        override fun close() {
            synchronized(monitor) {
                if (released) return
                val state = states[key] ?: error("Document permit lost")
                if (read) {
                    check(state.readers > 0)
                    state.readers--
                } else {
                    check(state.exclusive)
                    state.exclusive = false
                }
                released = true
                clean(key, state)
                monitor.notifyAll()
            }
        }
    }

    fun acquireRead(key: SafDocumentKey): Permit = synchronized(monitor) {
        val state = states.getOrPut(key) { State() }
        if (state.exclusive || state.exclusiveWaiters > 0) throw Busy()
        state.readers++
        Permit(key, true)
    }

    fun acquireExclusive(key: SafDocumentKey, checkCancelled: () -> Unit): Permit {
        synchronized(monitor) {
            val state = states.getOrPut(key) { State() }
            state.exclusiveWaiters++
            try {
                while (state.exclusive || state.readers > 0) {
                    checkCancelled()
                    monitor.wait(25)
                }
                checkCancelled()
                state.exclusive = true
                return Permit(key, false)
            } finally {
                state.exclusiveWaiters--
                clean(key, state)
                monitor.notifyAll()
            }
        }
    }

    fun readerCount(key: SafDocumentKey): Int = synchronized(monitor) {
        states[key]?.readers ?: 0
    }

    private fun clean(key: SafDocumentKey, state: State) {
        if (state.readers == 0 && !state.exclusive && state.exclusiveWaiters == 0) {
            states.remove(key)
        }
    }
}

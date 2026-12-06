package de.tyverse.tuneberth.owner

/** Main-thread admission fence; it is not an execution or engine reference. */
internal class OwnerMaintenanceGate {
    var generation: Long = 0
        private set
    var blocked: Boolean = true
        private set

    /** Returns whether this transition must rearm ordinary delivery on open. */
    fun update(nextGeneration: Long, nextBlocked: Boolean): Boolean {
        require(nextGeneration in 0..MAX_GENERATION) { "Invalid maintenance generation" }
        require(nextGeneration >= generation) { "Stale maintenance generation" }
        if (nextGeneration == generation) {
            require(nextBlocked == blocked) { "Maintenance generation changed value" }
            return false
        }
        val opening = blocked && !nextBlocked
        generation = nextGeneration
        blocked = nextBlocked
        return opening
    }

    fun update(arguments: Any?): Boolean {
        val values = arguments as? Map<*, *> ?: throw InvalidOwnerFrame()
        if (values.keys != setOf("generation", "blocked")) throw InvalidOwnerFrame()
        val generation = when (val value = values["generation"]) {
            is Int -> value.toLong()
            is Long -> value
            else -> throw InvalidOwnerFrame()
        }
        val blocked = values["blocked"] as? Boolean ?: throw InvalidOwnerFrame()
        try {
            return update(generation, blocked)
        } catch (_: IllegalArgumentException) {
            throw InvalidOwnerFrame()
        }
    }

    companion object {
        const val MAX_GENERATION = (1L shl 53) - 1
    }
}

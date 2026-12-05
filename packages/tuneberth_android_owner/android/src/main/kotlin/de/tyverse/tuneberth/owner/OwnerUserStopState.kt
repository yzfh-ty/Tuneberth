package de.tyverse.tuneberth.owner

/** A user stop is cleared by an explicit visible command, never by revision growth. */
internal data class OwnerUserStopState(val blocked: Boolean = false, val observedExit: Long = 0) {
    fun observeExit(timestamp: Long, userRequested: Boolean): OwnerUserStopState {
        require(timestamp >= 0)
        if (timestamp <= observedExit) return this
        return OwnerUserStopState(blocked || userRequested, timestamp)
    }
    fun clearForVisibleInteraction() = copy(blocked = false)
    fun encode(): String = "1:$observedExit:${if (blocked) 1 else 0}"
    companion object {
        fun parse(value: String): OwnerUserStopState {
            require(value.length <= 64)
            val fields = value.split(':')
            require(fields.size == 3 && fields[0] == "1" && fields[2] in listOf("0", "1"))
            val timestamp = fields[1].toLongOrNull() ?: error("Invalid user stop timestamp")
            require(timestamp >= 0 && timestamp.toString() == fields[1])
            return OwnerUserStopState(fields[2] == "1", timestamp)
        }
    }
}

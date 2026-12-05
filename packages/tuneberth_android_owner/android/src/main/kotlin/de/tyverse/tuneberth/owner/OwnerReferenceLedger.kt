package de.tyverse.tuneberth.owner

/** Main-thread-only accounting, independent of engine and transport classes. */
internal class OwnerReferenceLedger {
    private val connections = linkedMapOf<String, String>()
    var pendingExchanges: Int = 0
        private set
    var activeDownloads: Boolean = false
        private set

    val connectionCount: Int get() = connections.size
    val referenceCount: Int
        get() = connectionCount + pendingExchanges + if (activeDownloads) 1 else 0

    fun addConnection(connectionId: String, clientId: String) {
        require(connectionId.isNotBlank() && clientId.isNotBlank())
        require(!connections.containsKey(connectionId))
        connections[connectionId] = clientId
    }

    fun owns(connectionId: String, clientId: String): Boolean =
        connections[connectionId] == clientId

    fun ownerOf(connectionId: String): String? = connections[connectionId]

    fun removeConnection(connectionId: String, clientId: String): Boolean {
        if (!owns(connectionId, clientId)) return false
        connections.remove(connectionId)
        return true
    }

    fun removeClient(clientId: String): List<String> {
        val removed = connections.filterValues { it == clientId }.keys.toList()
        removed.forEach(connections::remove)
        return removed
    }

    fun hasClient(clientId: String): Boolean = connections.containsValue(clientId)

    fun setActiveDownloads(value: Boolean) {
        activeDownloads = value
    }

    fun beginExchange(connectionId: String, clientId: String): Lease {
        require(owns(connectionId, clientId))
        check(pendingExchanges < 32)
        pendingExchanges++
        return Lease()
    }

    inner class Lease internal constructor() {
        private var released = false

        fun release() {
            if (released) return
            released = true
            check(pendingExchanges > 0)
            pendingExchanges--
        }
    }
}

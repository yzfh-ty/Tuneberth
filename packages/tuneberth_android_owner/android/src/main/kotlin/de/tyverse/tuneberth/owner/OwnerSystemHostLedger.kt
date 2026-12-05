package de.tyverse.tuneberth.owner

/** Independent identities fence late JobService callbacks from a newer host. */
internal class OwnerSystemHostLedger {
    private val hosts = linkedSetOf<String>()
    val referenceCount: Int get() = hosts.size
    var activeId: String? = null
        private set

    fun reserve(id: String) { require(id.isNotBlank() && hosts.add(id)) }
    fun contains(id: String): Boolean = id in hosts
    fun activate(id: String) {
        require(id in hosts)
        check(activeId == null)
        activeId = id
    }
    fun release(id: String): Boolean {
        if (!hosts.remove(id)) return false
        if (activeId == id) activeId = null
        return true
    }
}

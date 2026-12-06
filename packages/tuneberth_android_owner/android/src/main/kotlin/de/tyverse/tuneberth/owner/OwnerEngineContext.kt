package de.tyverse.tuneberth.owner

/** Engine-local paths shared through two deliberately distinct wire contracts. */
internal data class OwnerEngineContext(
    val bootId: String,
    val filesPath: String,
    val cachePath: String,
) {
    fun runtimeSnapshot(): Map<String, Any> = mapOf(
        "v" to 1,
        "bootId" to bootId,
        "filesPath" to filesPath,
        "cachePath" to cachePath,
        "systemScheduling" to true,
    )

    fun uiHandshake(connectionId: String): Map<String, Any> = mapOf(
        "v" to 1,
        "bootId" to bootId,
        "filesPath" to filesPath,
        "cachePath" to cachePath,
        "connectionId" to connectionId,
    )
}

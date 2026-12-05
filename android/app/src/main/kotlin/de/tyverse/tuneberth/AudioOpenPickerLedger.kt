package de.tyverse.tuneberth

/**
 * Reserves audio picker request codes until their Activity result is observed.
 * The plugin shares one instance across engines and restores a saved active
 * request into a new process before dispatching its Activity result.
 */
class AudioOpenPickerLedger {
    companion object {
        private const val FIRST_CODE = 0x7400
        private const val LAST_CODE = 0x7fff
        // Owned by the independently registered SAF tree picker.
        private const val TREE_PICKER_CODE = 0x7453
    }

    private val reserved = mutableSetOf<Int>()
    private var nextCode = FIRST_CODE

    @Synchronized
    fun allocate(): Int? {
        repeat(LAST_CODE - FIRST_CODE + 1) {
            val candidate = nextCode
            nextCode = if (candidate == LAST_CODE) FIRST_CODE else candidate + 1
            if (candidate != TREE_PICKER_CODE && reserved.add(candidate)) return candidate
        }
        return null
    }

    /** Repeated restoration of the same pending Activity remains idempotent. */
    @Synchronized
    fun restore(code: Int): Boolean {
        if (code !in FIRST_CODE..LAST_CODE || code == TREE_PICKER_CODE) return false
        reserved.add(code)
        return true
    }

    /** An abandoned Activity result is consumed once, without reusing it early. */
    @Synchronized
    fun consume(code: Int): Boolean = reserved.remove(code)
}

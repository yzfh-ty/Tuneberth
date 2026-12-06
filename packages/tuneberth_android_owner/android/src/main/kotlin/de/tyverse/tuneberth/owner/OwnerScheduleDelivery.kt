package de.tyverse.tuneberth.owner

/** Pure decision shared by ordinary delivery and explicit maintenance rearm. */
internal data class OwnerScheduleDelivery(
    val cancelTransfer: Boolean,
    val scheduleTransfer: Boolean,
    val allowUserInitiated: Boolean,
) {
    companion object {
        fun decide(
            revision: Long,
            hasTargets: Boolean,
            userStopped: Boolean,
            pendingRevision: Long?,
            visibleInteraction: Boolean,
            forceOrdinaryRearm: Boolean = false,
        ): OwnerScheduleDelivery {
            require(revision in 1..OwnerScheduleRecord.MAX_COUNTER)
            if (!hasTargets || userStopped) return OwnerScheduleDelivery(true, false, false)
            if (forceOrdinaryRearm) return OwnerScheduleDelivery(true, true, false)
            if (pendingRevision == revision) return OwnerScheduleDelivery(false, false, false)
            return OwnerScheduleDelivery(false, true, visibleInteraction)
        }
    }
}

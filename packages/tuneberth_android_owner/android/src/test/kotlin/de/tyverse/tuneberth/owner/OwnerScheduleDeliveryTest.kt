package de.tyverse.tuneberth.owner

import org.junit.Assert.*
import org.junit.Test

class OwnerScheduleDeliveryTest {
    private fun decision(
        pending: Long? = 7,
        targets: Boolean = true,
        stopped: Boolean = false,
        visible: Boolean = true,
        rearm: Boolean = false,
    ) = OwnerScheduleDelivery.decide(
        revision = 7,
        hasTargets = targets,
        userStopped = stopped,
        pendingRevision = pending,
        visibleInteraction = visible,
        forceOrdinaryRearm = rearm,
    )

    @Test fun ordinarySameRevisionKeepsExistingRegistration() {
        assertEquals(OwnerScheduleDelivery(false, false, false), decision())
    }

    @Test fun ordinaryMissingOrOldRegistrationPreservesVisibleUidtEligibility() {
        for (pending in listOf(null, 6L)) {
            assertEquals(OwnerScheduleDelivery(false, true, true), decision(pending = pending))
            assertEquals(OwnerScheduleDelivery(false, true, false), decision(pending = pending, visible = false))
        }
    }

    @Test fun explicitRearmCancelsSameRevisionThenSchedulesOrdinary() {
        for (pending in listOf(null, 6L, 7L)) {
            for (visible in listOf(false, true)) {
                assertEquals(
                    OwnerScheduleDelivery(true, true, false),
                    decision(pending = pending, visible = visible, rearm = true),
                )
            }
        }
    }

    @Test fun userStopNeverBecomesExecutionPermissionEvenForVisibleRearm() {
        for (rearm in listOf(false, true)) {
            assertEquals(OwnerScheduleDelivery(true, false, false), decision(stopped = true, rearm = rearm))
        }
    }

    @Test fun emptyScheduleAlwaysCancelsWithoutCreatingAJob() {
        for (rearm in listOf(false, true)) {
            for (stopped in listOf(false, true)) {
                assertEquals(
                    OwnerScheduleDelivery(true, false, false),
                    decision(targets = false, stopped = stopped, rearm = rearm),
                )
            }
        }
    }

    @Test fun invalidScheduleRevisionCannotReachDelivery() {
        for (revision in listOf(0L, -1L, OwnerScheduleRecord.MAX_COUNTER + 1)) {
            assertThrows(IllegalArgumentException::class.java) {
                OwnerScheduleDelivery.decide(revision, true, false, null, false, true)
            }
        }
    }

    @Test fun openingRearmsEvenWhenClosedGateConsumedTheEarlierSameRevisionJob() {
        val gate = OwnerMaintenanceGate()
        gate.update(1, false)
        gate.update(2, true)
        // The pre-open rearm schedules a job, but a READY blocked registry
        // finishes its immediate callback(false). The stale pending revision
        // can still be visible while that callback is being removed by the OS.
        assertEquals(OwnerScheduleDelivery(true, true, false), decision(rearm = true))
        val openingRearm = gate.update(3, false)
        assertTrue(openingRearm)
        assertEquals(OwnerScheduleDelivery(true, true, false), decision(rearm = openingRearm))
        // A duplicate ACK retry after the successful open leaves it alone.
        assertFalse(gate.update(3, false))
        assertEquals(OwnerScheduleDelivery(false, false, false), decision(rearm = false))
    }
}

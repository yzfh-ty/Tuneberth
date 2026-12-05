package de.tyverse.tuneberth.owner

import org.junit.Assert.*
import org.junit.Test

class OwnerUserStopStateTest {
    @Test fun ordinaryProcessDeathDoesNotCreateAUserStop() {
        assertFalse(OwnerUserStopState().observeExit(100, false).blocked)
    }
    @Test fun userRequestedExitSurvivesLaterOrdinaryExitAndCodecRoundTrip() {
        val state = OwnerUserStopState().observeExit(100, true).observeExit(200, false)
        assertTrue(state.blocked)
        assertEquals(state, OwnerUserStopState.parse(state.encode()))
    }
    @Test fun explicitInteractionAcknowledgesOldExitWithoutReblockingIt() {
        val state = OwnerUserStopState().observeExit(100, true).clearForVisibleInteraction()
        assertFalse(state.observeExit(100, true).blocked)
        assertFalse(state.observeExit(99, true).blocked)
        assertTrue(state.observeExit(101, true).blocked)
    }
    @Test fun corruptOrAmbiguousStopRecordsFailClosed() {
        listOf("", "1:0", "2:0:0", "1:-1:0", "1:01:0", "1:0:true", "1:0:0:0").forEach {
            assertThrows(RuntimeException::class.java) { OwnerUserStopState.parse(it) }
        }
    }
}

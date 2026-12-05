package de.tyverse.tuneberth.owner

import org.junit.Assert.*
import org.junit.Test

class OwnerSystemHostLedgerTest {
    @Test fun reservedHostPreventsAnEngineDrainBeforeStartup() {
        val ledger = OwnerSystemHostLedger()
        ledger.reserve("cold")
        assertEquals(1, ledger.referenceCount)
        assertNull(ledger.activeId)
        ledger.activate("cold")
        assertEquals("cold", ledger.activeId)
        assertTrue(ledger.release("cold"))
        assertEquals(0, ledger.referenceCount)
    }

    @Test fun replacementCannotActivateBeforePreviousHostDrains() {
        val ledger = OwnerSystemHostLedger()
        ledger.reserve("old"); ledger.activate("old"); ledger.reserve("new")
        assertThrows(IllegalStateException::class.java) { ledger.activate("new") }
        ledger.release("old"); ledger.activate("new")
        assertFalse(ledger.release("old"))
        assertEquals("new", ledger.activeId)
        assertEquals(1, ledger.referenceCount)
    }

    @Test fun lateOldCallbacksDoNotReleaseNewOrQueuedHosts() {
        val ledger = OwnerSystemHostLedger()
        ledger.reserve("old"); ledger.activate("old")
        ledger.reserve("new"); ledger.reserve("repair")
        ledger.release("old"); ledger.activate("new")
        ledger.release("old")
        assertTrue(ledger.contains("repair"))
        assertEquals(2, ledger.referenceCount)
        assertEquals("new", ledger.activeId)
        ledger.release("repair")
        assertEquals("new", ledger.activeId)
    }

    @Test fun duplicateOrUnreservedHostIdentitiesAreRejected() {
        val ledger = OwnerSystemHostLedger()
        assertThrows(IllegalArgumentException::class.java) { ledger.reserve("") }
        ledger.reserve("one")
        assertThrows(IllegalArgumentException::class.java) { ledger.reserve("one") }
        assertThrows(IllegalArgumentException::class.java) { ledger.activate("missing") }
    }
}

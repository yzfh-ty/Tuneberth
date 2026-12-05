package de.tyverse.tuneberth.owner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class OwnerReferenceLedgerTest {
    @Test
    fun connectionOwnershipIsScopedToItsUiEngine() {
        val ledger = OwnerReferenceLedger()
        ledger.addConnection("one", "ui-a")
        ledger.addConnection("two", "ui-b")
        assertTrue(ledger.owns("one", "ui-a"))
        assertFalse(ledger.owns("one", "ui-b"))
        assertFalse(ledger.removeConnection("one", "ui-b"))
        assertEquals("ui-a", ledger.ownerOf("one"))
        assertEquals(2, ledger.referenceCount)
        assertThrows(IllegalArgumentException::class.java) {
            ledger.beginExchange("one", "ui-b")
        }
        assertEquals(0, ledger.pendingExchanges)
    }

    @Test
    fun removingOneClientPreservesOtherClientsAndTheirConnections() {
        val ledger = OwnerReferenceLedger()
        ledger.addConnection("one", "ui-a")
        ledger.addConnection("two", "ui-a")
        ledger.addConnection("three", "ui-b")
        assertEquals(listOf("one", "two"), ledger.removeClient("ui-a"))
        assertEquals(1, ledger.connectionCount)
        assertFalse(ledger.hasClient("ui-a"))
        assertTrue(ledger.hasClient("ui-b"))
        assertNull(ledger.ownerOf("one"))
        assertEquals("ui-b", ledger.ownerOf("three"))
    }

    @Test
    fun detachedUiDoesNotWithdrawAnAlreadyAcceptedExchange() {
        val ledger = OwnerReferenceLedger()
        ledger.addConnection("one", "ui-a")
        val pending = ledger.beginExchange("one", "ui-a")
        assertTrue(ledger.removeConnection("one", "ui-a"))
        assertEquals(0, ledger.connectionCount)
        assertEquals(1, ledger.pendingExchanges)
        assertEquals(1, ledger.referenceCount)
        pending.release()
        assertEquals(0, ledger.referenceCount)
        pending.release()
        assertEquals(0, ledger.pendingExchanges)
    }

    @Test
    fun activeDownloadsRemainARealReferenceAfterAllUiAndRequestsFinish() {
        val ledger = OwnerReferenceLedger()
        ledger.addConnection("one", "ui-a")
        val pending = ledger.beginExchange("one", "ui-a")
        ledger.setActiveDownloads(true)
        ledger.setActiveDownloads(true)
        assertEquals(3, ledger.referenceCount)
        ledger.removeClient("ui-a")
        pending.release()
        assertEquals(1, ledger.referenceCount)
        ledger.setActiveDownloads(false)
        assertEquals(0, ledger.referenceCount)
    }

    @Test
    fun pendingExchangeBudgetCanBeReusedWithoutDroppingExistingLeases() {
        val ledger = OwnerReferenceLedger()
        ledger.addConnection("one", "ui-a")
        val leases = List(32) { ledger.beginExchange("one", "ui-a") }
        assertThrows(IllegalStateException::class.java) {
            ledger.beginExchange("one", "ui-a")
        }
        assertEquals(32, ledger.pendingExchanges)
        leases.first().release()
        val replacement = ledger.beginExchange("one", "ui-a")
        assertEquals(32, ledger.pendingExchanges)
        leases.forEach { it.release() }
        replacement.release()
        assertEquals(0, ledger.pendingExchanges)
    }

    @Test
    fun invalidOrDuplicateConnectionCannotReplaceItsOwner() {
        val ledger = OwnerReferenceLedger()
        assertThrows(IllegalArgumentException::class.java) { ledger.addConnection("", "ui-a") }
        assertThrows(IllegalArgumentException::class.java) { ledger.addConnection("one", " ") }
        ledger.addConnection("one", "ui-a")
        assertThrows(IllegalArgumentException::class.java) { ledger.addConnection("one", "ui-b") }
        assertEquals("ui-a", ledger.ownerOf("one"))
        assertFalse(ledger.removeConnection("absent", "ui-a"))
    }
}

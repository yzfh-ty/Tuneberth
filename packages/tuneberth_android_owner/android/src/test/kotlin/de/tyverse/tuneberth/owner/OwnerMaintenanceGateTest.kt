package de.tyverse.tuneberth.owner

import org.junit.Assert.*
import org.junit.Test

class OwnerMaintenanceGateTest {
    @Test fun startsClosedWithoutConsumingAReferenceOrGeneration() {
        val gate = OwnerMaintenanceGate()
        assertEquals(0L, gate.generation)
        assertTrue(gate.blocked)
        gate.update(0, true)
        assertEquals(0L, gate.generation)
        assertTrue(gate.blocked)
    }

    @Test fun openingAndClosingNeedNewGenerations() {
        val gate = OwnerMaintenanceGate()
        gate.update(1, false)
        assertEquals(1L, gate.generation)
        assertFalse(gate.blocked)
        gate.update(2, true)
        assertEquals(2L, gate.generation)
        assertTrue(gate.blocked)
        gate.update(3, false)
        assertFalse(gate.blocked)
    }

    @Test fun identicalGenerationAndValueAreIdempotentAfterLostAck() {
        val gate = OwnerMaintenanceGate()
        gate.update(1, false)
        repeat(3) { gate.update(1, false) }
        assertFalse(gate.blocked)
        gate.update(2, true)
        repeat(3) { gate.update(2, true) }
        assertEquals(2L, gate.generation)
        assertTrue(gate.blocked)
    }

    @Test fun staleOrChangedSameGenerationNeverReopensTheGate() {
        val gate = OwnerMaintenanceGate()
        gate.update(1, false)
        gate.update(2, true)
        listOf(0L to true, 1L to false, 1L to true, 2L to false).forEach { (generation, blocked) ->
            assertThrows(IllegalArgumentException::class.java) { gate.update(generation, blocked) }
            assertEquals(2L, gate.generation)
            assertTrue(gate.blocked)
        }
    }

    @Test fun initialGenerationCannotBeUsedToOpen() {
        val gate = OwnerMaintenanceGate()
        assertThrows(IllegalArgumentException::class.java) { gate.update(0, false) }
        assertTrue(gate.blocked)
        assertEquals(0L, gate.generation)
    }

    @Test fun generationsAreBoundedExactSafeIntegers() {
        val gate = OwnerMaintenanceGate()
        assertThrows(IllegalArgumentException::class.java) { gate.update(-1, false) }
        assertThrows(IllegalArgumentException::class.java) {
            gate.update(OwnerMaintenanceGate.MAX_GENERATION + 1, false)
        }
        gate.update(OwnerMaintenanceGate.MAX_GENERATION, false)
        gate.update(OwnerMaintenanceGate.MAX_GENERATION, false)
        assertEquals(OwnerMaintenanceGate.MAX_GENERATION, gate.generation)
        assertFalse(gate.blocked)
    }

    @Test fun channelArgumentsRequireExactKeysBooleanAndIntOrLong() {
        val gate = OwnerMaintenanceGate()
        gate.update(mapOf("generation" to 1, "blocked" to false))
        gate.update(mapOf("generation" to 2L, "blocked" to true))
        assertTrue(gate.blocked)
        val invalid = listOf(
            null, false, "gate", emptyMap<String, Any>(),
            mapOf("generation" to 3L), mapOf("blocked" to false),
            mapOf("generation" to 3L, "blocked" to false, "extra" to 0),
            mapOf("generation" to 3.0, "blocked" to false),
            mapOf("generation" to "3", "blocked" to false),
            mapOf("generation" to true, "blocked" to false),
            mapOf("generation" to 3L, "blocked" to 0),
            mapOf("generation" to 3L, "blocked" to null),
            mapOf("generation" to null, "blocked" to false),
            mapOf("generation" to -1L, "blocked" to false),
            mapOf("generation" to 1L, "blocked" to false),
            mapOf("generation" to 2L, "blocked" to false),
        )
        invalid.forEach { arguments ->
            assertThrows(InvalidOwnerFrame::class.java) { gate.update(arguments) }
            assertEquals(2L, gate.generation)
            assertTrue(gate.blocked)
        }
    }

    @Test fun onlyBlockedToOpenRequestsAForcedOrdinaryRearm() {
        val gate = OwnerMaintenanceGate()
        assertTrue(gate.update(1, false))
        assertFalse(gate.update(1, false))
        assertFalse(gate.update(2, false))
        assertFalse(gate.update(3, true))
        assertFalse(gate.update(4, true))
        assertTrue(gate.update(5, false))
        assertFalse(gate.update(5, false))
    }

    @Test fun failedOpenCanBeExplicitlyClosedAndReopenedWithANewDelivery() {
        val gate = OwnerMaintenanceGate()
        assertTrue(gate.update(1, false))
        // Delivery failure does not roll admission back: its ACK is uncertain.
        assertFalse(gate.blocked)
        assertFalse(gate.update(1, false))
        assertFalse(gate.update(2, true))
        assertTrue(gate.update(3, false))
    }
}

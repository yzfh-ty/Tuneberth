package de.tyverse.tuneberth

import org.junit.Assert.*
import org.junit.Test

class AudioOpenPickerLedgerTest {
    @Test fun aRestoredPickerResultIsRecognizedByANewLedger() {
        val beforeRestart = AudioOpenPickerLedger()
        val requestCode = beforeRestart.allocate()!!
        val afterRestart = AudioOpenPickerLedger()
        assertTrue(afterRestart.restore(requestCode))
        assertTrue(afterRestart.consume(requestCode))
        assertFalse(afterRestart.consume(requestCode))
    }

    @Test fun restorationRejectsOutOfRangeAndReservedSafCodes() {
        val ledger = AudioOpenPickerLedger()
        listOf(Int.MIN_VALUE, -1, 0, 0x73ff, 0x7453, 0x8000, Int.MAX_VALUE).forEach { code ->
            assertFalse(ledger.restore(code))
            assertFalse(ledger.consume(code))
        }
        assertTrue(ledger.restore(0x7400))
        assertTrue(ledger.restore(0x7fff))
        assertTrue(ledger.consume(0x7400))
        assertTrue(ledger.consume(0x7fff))
    }

    @Test fun restoreIsIdempotentAndPreservesAnUnobservedRequestCode() {
        val ledger = AudioOpenPickerLedger()
        assertTrue(ledger.restore(0x7400))
        assertTrue(ledger.restore(0x7400))
        assertEquals(0x7401, ledger.allocate())
        assertTrue(ledger.consume(0x7400))
        assertFalse(ledger.consume(0x7400))
    }

    @Test fun unobservedResultsNeverReuseCodesEvenWhenTheRangeWraps() {
        val ledger = AudioOpenPickerLedger()
        val codes = mutableSetOf<Int>()
        repeat(3071) {
            val code = ledger.allocate()
            assertNotNull(code)
            assertTrue(code!! in 0x7400..0x7fff)
            assertNotEquals(0x7453, code)
            assertTrue(codes.add(code))
        }
        assertEquals(3071, codes.size)
        assertTrue(codes.contains(0x7400))
        assertTrue(codes.contains(0x7fff))
        repeat(3) { assertNull(ledger.allocate()) }
        assertFalse(ledger.consume(0x7453))
        assertTrue(ledger.consume(0x7400))
        assertEquals(0x7400, ledger.allocate())
        assertNull(ledger.allocate())
    }

    @Test fun consumeOnlyAcceptsAnAllocatedOrRestoredCodeOnce() {
        val ledger = AudioOpenPickerLedger()
        assertFalse(ledger.consume(0x7400))
        val code = ledger.allocate()!!
        assertTrue(ledger.consume(code))
        assertFalse(ledger.consume(code))
        assertTrue(ledger.restore(code))
        assertTrue(ledger.consume(code))
        assertFalse(ledger.consume(code))
    }

    @Test fun restoredCodesCountTowardCapacityWithoutBeingReallocated() {
        val ledger = AudioOpenPickerLedger()
        for (code in 0x7400..0x7fff) {
            if (code == 0x7453) continue
            assertTrue(ledger.restore(code))
        }
        assertNull(ledger.allocate())
        assertTrue(ledger.consume(0x7fff))
        assertEquals(0x7fff, ledger.allocate())
        assertNull(ledger.allocate())
    }
}

package de.tyverse.tuneberth.owner

import org.junit.Assert.*
import org.junit.Test

class OwnerScheduleRecordTest {
    private fun target(id: String = "entry", ordinal: Long = 1) =
        """{"entryId":"$id","intentRevision":2,"queueOrdinal":$ordinal,"accountId":"account","authorizationGeneration":3}"""
    private fun record(revision: Long = 4, targets: String = target()) =
        """{"revision":$revision,"targets":[$targets]}"""
    private fun reject(value: String) {
        assertThrows(RuntimeException::class.java) { OwnerScheduleRecord.parse(value) }
    }

    @Test fun canonicalRoundTripPreservesUnicodeAndNullableGeneration() {
        val raw = record(targets = target("音乐😀")).replace("\"authorizationGeneration\":3", "\"authorizationGeneration\":null")
        val parsed = OwnerScheduleRecord.parse(raw)
        assertEquals("音乐😀", parsed.targets.single().entryId)
        assertNull(parsed.targets.single().authorizationGeneration)
        assertEquals(parsed, OwnerScheduleRecord.parse(parsed.canonical()))
        assertTrue(OwnerScheduleRecord.parse(record(targets = "")).targets.isEmpty())
    }

    @Test fun fifoOrderIsCanonicalAcrossPayloadFormattingAndFieldOrder() {
        val parsed = OwnerScheduleRecord.parse(record(targets = target("second", 2) + "," + target("first", 1)))
        assertEquals(listOf("first", "second"), parsed.targets.map { it.entryId })
        parsed.validateReplacement(OwnerScheduleRecord.parse(parsed.canonical()))
    }

    @Test fun staleRevisionAndSameRevisionChangedPayloadAreRejected() {
        val previous = OwnerScheduleRecord.parse(record())
        assertThrows(IllegalArgumentException::class.java) { OwnerScheduleRecord.parse(record(3)).validateReplacement(previous) }
        assertThrows(IllegalArgumentException::class.java) {
            OwnerScheduleRecord.parse(record(targets = target("changed"))).validateReplacement(previous)
        }
        OwnerScheduleRecord.parse(record(5, "")).validateReplacement(previous)
    }

    @Test fun duplicateKeysAndIdentitiesCannotBeAmbiguous() {
        reject(record().replace("\"revision\":4", "\"revision\":4,\"revision\":4"))
        reject(record().replace("\"entryId\":\"entry\"", "\"entryId\":\"entry\",\"entryId\":\"entry\""))
        reject(record(targets = target() + "," + target()))
        reject(record(targets = target("one") + "," + target("two")))
        reject(record().replace("\"targets\":", "\"unknown\":0,\"targets\":"))
    }

    @Test fun counterRepresentationsAreExactPositiveSafeIntegers() {
        listOf("0", "-1", "1.0", "1e0", "true", "null", "\"1\"", "01", "9223372036854775808").forEach {
            reject(record().replace("\"revision\":4", "\"revision\":$it"))
            reject(record().replace("\"intentRevision\":2", "\"intentRevision\":$it"))
        }
        val maximum = OwnerScheduleRecord.MAX_COUNTER
        assertEquals(maximum, OwnerScheduleRecord.parse(record(maximum)).revision)
        reject(record(maximum + 1))
    }

    @Test fun malformedJsonEscapesTrailingDataAndControlsAreRejected() {
        listOf(record() + " trailing", record().dropLast(1), record().replace("\"entry\"", "\"\\ud800\""),
            record().replace("\"entry\"", "\"\\udc00\""), record().replace("\"entry\"", "\"\\u0000\""),
            record().replace("\"entry\"", "\"\\x61\""), record().replace("\"entry\"", "\"\""),
            record().replace("\"entry\"", "\"" + "a".repeat(1025) + "\""),
            record().replace("\"accountId\":\"account\"", "\"accountId\":null"),
            record().replace("\"authorizationGeneration\":3", "\"authorizationGeneration\":0")).forEach(::reject)
    }

    @Test fun targetCountAndMessageBytesAreBounded() {
        val targets = (1..OwnerScheduleRecord.MAX_TARGETS).joinToString(",") { target("entry$it", it.toLong()) }
        assertEquals(OwnerScheduleRecord.MAX_TARGETS, OwnerScheduleRecord.parse(record(targets = targets)).targets.size)
        reject(record(targets = targets + "," + target("overflow", 20001)))
        reject(" ".repeat(OwnerScheduleRecord.MAX_BYTES + 1))
    }
}

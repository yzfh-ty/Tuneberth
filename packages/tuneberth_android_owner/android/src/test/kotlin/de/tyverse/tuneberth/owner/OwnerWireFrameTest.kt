package de.tyverse.tuneberth.owner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class OwnerWireFrameTest {
    private fun frame(extra: String = ""): String =
        """{"v":1,"bootId":"boot","connectionId":"connection"$extra}"""

    private fun invalid(value: String) {
        assertThrows(InvalidOwnerFrame::class.java) { OwnerWireFrame.parse(value) }
    }

    @Test
    fun validDomainPayloadRemainsOpaqueAndSupportsChunkedRequestIds() {
        val header = OwnerWireFrame.connection(
            frame(""","requestId":"same","kind":"request","index":1,"count":2,"data":"e30=""""),
            "boot",
            "connection",
        )
        assertEquals("boot", header.bootId)
        assertEquals("connection", header.connectionId)
        // Native routing must not deduplicate read/release/cancel or chunk
        // frames sharing a request ID. Domain assembly is owned by Dart.
        OwnerWireFrame.connection(
            frame(""","requestId":"same","kind":"read","index":0,"count":2,"data":"""""),
            "boot",
            "connection",
        )
    }

    @Test
    fun versionMustBeAnExactJsonInteger() {
        listOf("true", "\"1\"", "1.0", "1e0", "0", "2", "null").forEach {
            invalid(frame().replace("\"v\":1", "\"v\":$it"))
        }
    }

    @Test
    fun allNativeRoutingFieldsAreMandatoryAndStrictlyTyped() {
        invalid("""{"bootId":"boot","connectionId":"connection"}""")
        invalid("""{"v":1,"connectionId":"connection"}""")
        invalid("""{"v":1,"bootId":"boot"}""")
        invalid("""{"v":1,"bootId":12,"connectionId":"connection"}""")
        invalid("""{"v":1,"bootId":"boot","connectionId":true}""")
        invalid("""{"v":1,"bootId":"","connectionId":"connection"}""")
        invalid(frame().replace("connection", "c".repeat(129)))
    }

    @Test
    fun aDifferentBootOrConnectionCannotBeForwarded() {
        assertThrows(InvalidOwnerFrame::class.java) {
            OwnerWireFrame.connection(frame(), "old-boot", "connection")
        }
        assertThrows(InvalidOwnerFrame::class.java) {
            OwnerWireFrame.connection(frame(), "boot", "other-connection")
        }
    }

    @Test
    fun broadcastAndTargetedEventsMustAgreeWithTheirNativeWrapper() {
        val broadcast = """{"v":1,"bootId":"boot","connectionId":null,"event":"changed"}"""
        assertNull(OwnerWireFrame.event(broadcast, "boot", null).connectionId)
        OwnerWireFrame.event(frame(), "boot", "connection")
        assertThrows(InvalidOwnerFrame::class.java) {
            OwnerWireFrame.event(frame(), "boot", null)
        }
        assertThrows(InvalidOwnerFrame::class.java) {
            OwnerWireFrame.connection(broadcast, "boot", "connection")
        }
    }

    @Test
    fun duplicateKeysCannotChangeTheValidatedRoutingInterpretation() {
        invalid(frame(""","bootId":"other""""))
        invalid(frame(""","payload":{"same":1,"same":2}"""))
        invalid("""{"v":1,"bootId":"boot","connectionId":"connection","\u0076":1}""")
    }

    @Test
    fun androidJsonTokenerExtensionsAndTrailingDataAreRejected() {
        listOf(
            "{v:1,bootId:'boot',connectionId:'connection'}",
            "/*comment*/${frame()}",
            frame() + " false",
            frame(""","payload":NaN"""),
            frame(""","payload":Infinity"""),
            frame(""","payload":01"""),
            frame(""","payload":1."""),
            frame(""","payload":1e"""),
            frame(""","payload":[1,]}"""),
            frame(""","payload":{"key":true,}"""),
        ).forEach(::invalid)
    }

    @Test
    fun utf8BudgetIsCheckedInBytesAndAllowsTheExactBoundary() {
        val empty = frame(""","payload":""""")
        val exact = frame(
            ",\"payload\":\"" + "a".repeat(OwnerWireFrame.MAX_BYTES - empty.length) + "\"",
        )
        assertEquals(OwnerWireFrame.MAX_BYTES, exact.toByteArray(Charsets.UTF_8).size)
        OwnerWireFrame.parse(exact)
        invalid(exact + " ")
        invalid(frame(",\"payload\":\"" + "音".repeat(OwnerWireFrame.MAX_BYTES / 3) + "\""))
    }

    @Test
    fun boundedNestingAcceptsOrdinaryPayloadsAndRejectsStackExhaustionInputs() {
        OwnerWireFrame.parse(frame(""","payload":[{"nested":[true,false,null,-12.5e+3]}]"""))
        invalid(frame(",\"payload\":" + "[".repeat(65) + "0" + "]".repeat(65)))
    }

    @Test
    fun escapedIdentifiersAreDecodedBeforeComparingTheRoute() {
        val escaped = """{"v":1,"bootId":"b\u006fot","connectionId":"connec\u0074ion"}"""
        OwnerWireFrame.connection(escaped, "boot", "connection")
        OwnerWireFrame.parse(frame(""","payload":"\uD83C\uDFB5""""))
    }

    @Test
    fun invalidEscapesSurrogatesAndUnescapedControlCharactersAreRejected() {
        invalid(frame(""","payload":"\uD800""""))
        invalid(frame(""","payload":"\uDC00""""))
        invalid(frame(""","payload":"\q""""))
        invalid(frame(""","payload":"\u٠٠٦١""""))
        invalid(frame(",\"payload\":\"line\nbreak\""))
        invalid(frame(",\"payload\":\"" + '\uD800' + "\""))
    }
}

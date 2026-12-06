package de.tyverse.tuneberth.owner

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Test

class OwnerEngineContextTest {
    private val context = OwnerEngineContext(
        bootId = "owner-boot",
        filesPath = "/data/user/0/de.tyverse.tuneberth/files",
        cachePath = "/data/user/0/de.tyverse.tuneberth/cache",
    )

    @Test
    fun runtimeSnapshotHasExactlyTheRuntimeContract() {
        val snapshot = context.runtimeSnapshot()
        assertEquals(
            setOf("v", "bootId", "filesPath", "cachePath", "systemScheduling"),
            snapshot.keys,
        )
        assertEquals(1, snapshot["v"])
        assertEquals(context.bootId, snapshot["bootId"])
        assertEquals(context.filesPath, snapshot["filesPath"])
        assertEquals(context.cachePath, snapshot["cachePath"])
        assertEquals(true, snapshot["systemScheduling"])
        assertFalse(snapshot.containsKey("connectionId"))
    }

    @Test
    fun uiHandshakeHasExactlyTheUiContractWithoutRuntimeCapability() {
        val handshake = context.uiHandshake("ui-one")
        assertEquals(
            setOf("v", "bootId", "filesPath", "cachePath", "connectionId"),
            handshake.keys,
        )
        assertEquals(1, handshake["v"])
        assertEquals(context.bootId, handshake["bootId"])
        assertEquals(context.filesPath, handshake["filesPath"])
        assertEquals(context.cachePath, handshake["cachePath"])
        assertEquals("ui-one", handshake["connectionId"])
        assertFalse(handshake.containsKey("systemScheduling"))
    }

    @Test
    fun distinctUiConnectionsKeepStableBootAndPathsWithoutSharingMaps() {
        val first = context.uiHandshake("ui-one")
        val second = context.uiHandshake("ui-two")
        val runtime = context.runtimeSnapshot()
        assertNotSame(first, second)
        assertNotSame(first, runtime)
        assertEquals("ui-one", first["connectionId"])
        assertEquals("ui-two", second["connectionId"])
        for (key in setOf("v", "bootId", "filesPath", "cachePath")) {
            assertEquals(first[key], second[key])
            assertEquals(first[key], runtime[key])
        }
        assertFalse(first.containsKey("systemScheduling"))
        assertFalse(second.containsKey("systemScheduling"))
        assertFalse(runtime.containsKey("connectionId"))
    }

    @Test
    fun successiveSnapshotsDoNotRetainConnectionData() {
        val before = context.runtimeSnapshot()
        context.uiHandshake("private-connection")
        val after = context.runtimeSnapshot()
        assertEquals(before, after)
        assertNotSame(before, after)
        assertFalse(after.values.contains("private-connection"))
        assertEquals(context.uiHandshake("ui-repeat"), context.uiHandshake("ui-repeat"))
    }
}

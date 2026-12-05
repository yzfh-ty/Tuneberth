package de.tyverse.tuneberth

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class AudioOpenInboxStoreTest {
    private class Disk {
        var bytes: ByteArray? = null
        var failRead = false
        var failWrite = false
        var writes = 0
        fun store() = AudioOpenInboxStore(
            readBytes = {
                if (failRead) throw IllegalStateException("private provider path")
                bytes?.clone()
            },
            writeBytes = {
                writes++
                if (failWrite) throw IllegalStateException("private provider path")
                bytes = it.clone()
            },
        )
    }

    private fun request(id: String, count: Int = 1): Map<String, Any> = mapOf(
        "id" to id,
        "action" to "android.intent.action.VIEW",
        "uris" to (0 until count).map { "content://provider/audio/$it" },
        "persistedUris" to listOf("content://provider/audio/0"),
    )

    private fun expectFailure(code: String, operation: () -> Unit) {
        try {
            operation()
            fail("Expected $code")
        } catch (error: AudioOpenInboxStoreException) {
            assertEquals(code, error.code)
            assertFalse(error.message!!.contains("private"))
        }
    }

    @Test fun durableRequestsRecoverWithStableIdentityAndRuntimeMarker() {
        val disk = Disk()
        val first = disk.store()
        assertTrue(first.enqueue(request("first")))
        assertEquals(false, first.pending().single()["recovered"])
        val second = disk.store()
        assertEquals("first", second.pending().single()["id"])
        assertEquals(true, second.pending().single()["recovered"])
        assertEquals(listOf("content://provider/audio/0"), second.pending().single()["persistedUris"])
        assertFalse(String(disk.bytes!!).contains("recovered"))
        assertTrue(second.enqueue(request("second")))
        assertEquals(listOf(true, false), second.pending().map { it["recovered"] })
    }

    @Test fun restoredPickerResultIsRecoveredWithoutPersistingRuntimeFlag() {
        val disk = Disk()
        val store = disk.store()
        assertTrue(store.enqueue(request("restored-picker"), recovered = true))
        assertEquals(true, store.pending().single()["recovered"])
        assertFalse(String(disk.bytes!!).contains("recovered"))
        store.acknowledge("restored-picker")
        assertTrue(disk.store().pending().isEmpty())
    }

    @Test fun failedEnqueuePreservesMemoryAndDurableSnapshot() {
        val disk = Disk()
        val store = disk.store()
        store.enqueue(request("kept"))
        val before = disk.bytes!!.clone()
        disk.failWrite = true
        expectFailure("INBOX_WRITE_FAILED") { store.enqueue(request("failed")) }
        assertArrayEquals(before, disk.bytes)
        assertEquals(listOf("kept"), store.pending().map { it["id"] })
        assertFalse(store.containsDelivery("failed"))
        assertEquals(listOf("kept"), disk.store().pending().map { it["id"] })
        disk.failWrite = false
        assertTrue(store.enqueue(request("failed")))
    }

    @Test fun failedAcknowledgementRetainsRequestUntilDurableRetry() {
        val disk = Disk()
        val store = disk.store()
        store.enqueue(request("pending"))
        disk.failWrite = true
        expectFailure("INBOX_WRITE_FAILED") { store.acknowledge("pending") }
        assertEquals(1, store.pending().size)
        assertEquals(1, disk.store().pending().size)
        disk.failWrite = false
        store.acknowledge("pending")
        val recovered = disk.store()
        assertTrue(recovered.pending().isEmpty())
        assertTrue(recovered.containsDelivery("pending"))
        assertTrue(recovered.enqueue(request("pending")))
        assertTrue(recovered.pending().isEmpty())
    }

    @Test fun duplicatePendingIsIdempotentAndCannotReplacePayload() {
        val disk = Disk()
        val store = disk.store()
        store.enqueue(request("same"))
        assertTrue(store.enqueue(request("same")))
        assertEquals(1, disk.writes)
        expectFailure("INVALID_REQUEST") { store.enqueue(request("same", 2)) }
        assertEquals(1, store.pending().size)
    }

    @Test fun fullInboxRefusesWorkWithoutEvictingAcceptedRequests() {
        val disk = Disk()
        val store = disk.store()
        repeat(64) { store.enqueue(request("request-$it")) }
        val before = disk.bytes!!.clone()
        assertFalse(store.enqueue(request("overflow")))
        assertArrayEquals(before, disk.bytes)
        assertEquals(64, disk.store().pending().size)
        assertTrue(store.containsDelivery("request-0"))
    }

    @Test fun totalUriCapacityIsCheckedAcrossAllRequests() {
        val disk = Disk()
        val store = disk.store()
        assertTrue(store.enqueue(request("all", 256)))
        assertFalse(store.enqueue(request("overflow")))
        assertEquals(256, (store.pending().single()["uris"] as List<*>).size)
    }

    @Test fun receiptsAreBoundedAndUnknownAcknowledgementsDoNotEvictThem() {
        val disk = Disk()
        val store = disk.store()
        repeat(513) {
            store.enqueue(request("receipt-$it"))
            store.acknowledge("receipt-$it")
        }
        assertFalse(store.containsDelivery("receipt-0"))
        assertTrue(store.containsDelivery("receipt-1"))
        val writes = disk.writes
        repeat(600) { store.acknowledge("unknown-$it") }
        store.acknowledge("receipt-1")
        assertEquals(writes, disk.writes)
        val recovered = disk.store()
        assertTrue(recovered.containsDelivery("receipt-1"))
        assertTrue(recovered.containsDelivery("receipt-512"))
    }

    @Test fun returnedAndAcceptedCollectionsCannotMutateStoredState() {
        val disk = Disk()
        val store = disk.store()
        val uris = mutableListOf("file:///storage/music.wav")
        store.enqueue(request("immutable") + mapOf("uris" to uris, "persistedUris" to emptyList<String>()))
        uris.clear()
        val snapshot = store.pending()
        try { (snapshot as MutableList).clear(); fail() } catch (_: UnsupportedOperationException) {}
        try { (snapshot.single() as MutableMap).clear(); fail() } catch (_: UnsupportedOperationException) {}
        try { (snapshot.single()["uris"] as MutableList<*>).clear(); fail() } catch (_: UnsupportedOperationException) {}
        assertEquals(listOf("file:///storage/music.wav"), store.pending().single()["uris"])
    }

    @Test fun readFailureAndCorruptionNeverWriteAnEmptyInbox() {
        val disk = Disk()
        disk.failRead = true
        expectFailure("INBOX_READ_FAILED") { disk.store() }
        disk.failRead = false
        listOf("", "{broken", "{}", "[]", "null", "{\"version\":1,\"pending\":[],\"acknowledged\":[]}garbage").forEach { content ->
            disk.bytes = content.toByteArray()
            expectFailure("INBOX_CORRUPT") { disk.store() }
            assertEquals(content, String(disk.bytes!!))
        }
        assertEquals(0, disk.writes)
    }

    @Test fun malformedUtf8AndOversizedFilesFailClosed() {
        val disk = Disk()
        disk.bytes = byteArrayOf(0xc3.toByte(), 0x28)
        expectFailure("INBOX_CORRUPT") { disk.store() }
        disk.bytes = ByteArray(AudioOpenInboxStore.MAX_FILE_BYTES + 1)
        expectFailure("INBOX_CORRUPT") { disk.store() }
        assertEquals(0, disk.writes)
    }

    @Test fun malformedPersistedSnapshotsFailAsAWhole() {
        val disk = Disk()
        val store = disk.store()
        store.enqueue(request("valid"))
        val original = String(disk.bytes!!)
        val variants = listOf<(JSONObject) -> Unit>(
            { it.put("version", 2) },
            { it.put("version", "1") },
            { it.put("acknowledged", JSONArray(listOf("valid"))) },
            { it.put("acknowledged", JSONArray(listOf("same", "same"))) },
            { it.getJSONArray("pending").put(it.getJSONArray("pending").getJSONObject(0)) },
            { it.getJSONArray("pending").getJSONObject(0).put("persistedUris", JSONArray(listOf("content://provider/else"))) },
            { it.put("pending", JSONArray((0..64).map { index -> JSONObject(request("request-$index")) })) },
            { it.put("acknowledged", JSONArray((0..512).map { index -> "receipt-$index" })) },
        )
        variants.forEach { mutate ->
            val root = JSONObject(original)
            mutate(root)
            disk.bytes = root.toString().toByteArray()
            expectFailure("INBOX_CORRUPT") { disk.store() }
        }
        assertEquals(1, disk.writes)
    }

    @Test fun invalidRequestsNeverChangeTheInbox() {
        val disk = Disk()
        val store = disk.store()
        listOf(
            request(""), request("x".repeat(129)), request("bad\n"),
            request("bad") + mapOf("action" to "android.intent.action.MAIN"),
            request("bad") + mapOf("uris" to emptyList<String>()),
            request("bad", 257),
            request("bad") + mapOf("persistedUris" to listOf("file:///music.wav")),
        ).forEach { invalid -> expectFailure("INVALID_REQUEST") { store.enqueue(invalid) } }
        assertTrue(store.pending().isEmpty())
        assertEquals(0, disk.writes)
    }

    @Test fun nonlocalAndAmbiguousUrisAreRejected() {
        val disk = Disk()
        val store = disk.store()
        listOf(
            "https://example.com/music.wav", "fd://42", "content:///audio/1",
            "content://user@provider/audio/1", "content://provider/audio/1#fragment",
            "file://server/music.wav", "file:///music.wav?query=1", "file:relative.wav",
            "content://provider/${"x".repeat(16384)}", "content://provider/audio\n/1",
        ).forEach { uri ->
            expectFailure("INVALID_REQUEST") {
                store.enqueue(request("invalid") + mapOf("uris" to listOf(uri), "persistedUris" to emptyList<String>()))
            }
        }
        assertEquals(0, disk.writes)
    }

    @Test fun temporaryUriIsPreservedAsAnUnconfirmedRecoveredInput() {
        val disk = Disk()
        val store = disk.store()
        val uri = "content://provider/share/once?opaque=identifier"
        store.enqueue(request("temporary") + mapOf("uris" to listOf(uri), "persistedUris" to emptyList<String>()))
        val recovered = disk.store().pending().single()
        assertEquals(true, recovered["recovered"])
        assertEquals(listOf(uri), recovered["uris"])
        assertEquals(emptyList<String>(), recovered["persistedUris"])
    }

    @Test fun encodedByteLimitIsCheckedBeforePublishingOrWriting() {
        val disk = Disk()
        val store = disk.store()
        val uris = (0 until 256).map { "content://provider/${"曲".repeat(16000)}/$it" }
        expectFailure("INBOX_WRITE_FAILED") {
            store.enqueue(request("too-large") + mapOf("uris" to uris, "persistedUris" to emptyList<String>()))
        }
        assertTrue(store.pending().isEmpty())
        assertEquals(0, disk.writes)
        assertNull(disk.bytes)
    }
}

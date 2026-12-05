package de.tyverse.tuneberth

import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener
import java.net.URI
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.util.Collections

/** Safe failure codes; storage errors never expose provider URIs or paths. */
class AudioOpenInboxStoreException(val code: String) : Exception(when (code) {
    "INBOX_READ_FAILED" -> "Cannot read the audio inbox."
    "INBOX_WRITE_FAILED" -> "Cannot save the audio inbox."
    "INBOX_CORRUPT" -> "The saved audio inbox is invalid."
    else -> "The audio request is invalid."
})

/**
 * Versioned inbox state. The owner supplies an atomic, app-private file adapter.
 * A write must finish durably before this store publishes a changed snapshot.
 * Recovered is runtime information, never a promise of renewed URI permission.
 */
class AudioOpenInboxStore(
    private val readBytes: () -> ByteArray?,
    private val writeBytes: (ByteArray) -> Unit,
) {
    companion object {
        const val MAX_FILE_BYTES = 8 * 1024 * 1024
        const val MAX_REQUESTS = 64
        const val MAX_URIS = 256
        const val MAX_URI_LENGTH = 16 * 1024
        const val MAX_ACKNOWLEDGED = 512
        private val actions = setOf(
            "android.intent.action.VIEW",
            "android.intent.action.SEND",
            "android.intent.action.SEND_MULTIPLE",
            "OPEN_DOCUMENT",
        )
    }

    private data class Record(
        val id: String,
        val action: String,
        val uris: List<String>,
        val persistedUris: List<String>,
    )

    private data class State(
        val pending: List<Record>,
        val acknowledged: Set<String>,
    )

    private var state: State = load()
    private val recoveredIds = state.pending.mapTo(mutableSetOf()) { it.id }

    @Synchronized
    fun pending(): List<Map<String, Any>> = Collections.unmodifiableList(
        state.pending.map { record ->
            Collections.unmodifiableMap(linkedMapOf<String, Any>(
                "id" to record.id,
                "action" to record.action,
                "uris" to Collections.unmodifiableList(record.uris.toList()),
                "persistedUris" to Collections.unmodifiableList(record.persistedUris.toList()),
                "recovered" to recoveredIds.contains(record.id),
            ))
        },
    )

    @Synchronized
    fun containsDelivery(id: String): Boolean =
        state.pending.any { it.id == id } || state.acknowledged.contains(id)

    /** A full inbox refuses new work; accepted, unacknowledged work is retained. */
    @Synchronized
    fun enqueue(record: Map<String, Any>, recovered: Boolean = false): Boolean {
        val next = decodeRecord(record, "INVALID_REQUEST")
        val existing = state.pending.find { it.id == next.id }
        if (existing != null) {
            if (existing != next) fail("INVALID_REQUEST")
            return true
        }
        if (state.acknowledged.contains(next.id)) return true
        if (state.pending.size >= MAX_REQUESTS ||
            state.pending.sumOf { it.uris.size } + next.uris.size > MAX_URIS) {
            return false
        }
        commit(State(state.pending + next, state.acknowledged))
        if (recovered) recoveredIds.add(next.id)
        return true
    }

    /** Unknown ACKs do not consume the bounded set of actual delivery receipts. */
    @Synchronized
    fun acknowledge(id: String) {
        validateId(id, "INVALID_REQUEST")
        if (state.pending.none { it.id == id }) return
        val acknowledged = LinkedHashSet(state.acknowledged)
        acknowledged.remove(id)
        acknowledged.add(id)
        while (acknowledged.size > MAX_ACKNOWLEDGED) {
            acknowledged.remove(acknowledged.first())
        }
        commit(State(state.pending.filterNot { it.id == id }, acknowledged))
        recoveredIds.remove(id)
    }

    private fun commit(next: State) {
        val bytes = encode(next)
        if (bytes.size > MAX_FILE_BYTES) fail("INBOX_WRITE_FAILED")
        try {
            writeBytes(bytes)
        } catch (_: Exception) {
            fail("INBOX_WRITE_FAILED")
        }
        state = next
    }

    private fun load(): State {
        val bytes = try {
            readBytes()
        } catch (_: Exception) {
            fail("INBOX_READ_FAILED")
        } ?: return State(emptyList(), emptySet())
        if (bytes.isEmpty() || bytes.size > MAX_FILE_BYTES) fail("INBOX_CORRUPT")
        try {
            val text = Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes)).toString()
            val tokener = JSONTokener(text)
            val root = tokener.nextValue() as? JSONObject ?: fail("INBOX_CORRUPT")
            if (tokener.nextClean() != '\u0000') fail("INBOX_CORRUPT")
            val version = root.opt("version")
            if (version !is Int || version != 1 ||
                root.keys().asSequence().toSet() != setOf("version", "pending", "acknowledged")) {
                fail("INBOX_CORRUPT")
            }
            val pending = root.getJSONArray("pending")
            val acknowledged = root.getJSONArray("acknowledged")
            if (pending.length() > MAX_REQUESTS || acknowledged.length() > MAX_ACKNOWLEDGED) {
                fail("INBOX_CORRUPT")
            }
            val records = (0 until pending.length()).map { index ->
                val raw = pending.getJSONObject(index)
                if (raw.keys().asSequence().toSet() != setOf("id", "action", "uris", "persistedUris")) {
                    fail("INBOX_CORRUPT")
                }
                decodeRecord(mapOf(
                    "id" to raw.get("id"),
                    "action" to raw.get("action"),
                    "uris" to jsonValues(raw.getJSONArray("uris")),
                    "persistedUris" to jsonValues(raw.getJSONArray("persistedUris")),
                ), "INBOX_CORRUPT")
            }
            val receipts = jsonValues(acknowledged).map {
                (it as? String ?: fail("INBOX_CORRUPT")).also { id -> validateId(id, "INBOX_CORRUPT") }
            }
            if (records.sumOf { it.uris.size } > MAX_URIS ||
                records.map { it.id }.toSet().size != records.size ||
                receipts.toSet().size != receipts.size ||
                records.any { receipts.contains(it.id) }) {
                fail("INBOX_CORRUPT")
            }
            return State(records, LinkedHashSet(receipts))
        } catch (_: Exception) {
            fail("INBOX_CORRUPT")
        }
    }

    private fun decodeRecord(raw: Map<String, Any>, error: String): Record {
        val id = raw["id"] as? String ?: fail(error)
        val action = raw["action"] as? String ?: fail(error)
        validateId(id, error)
        if (!actions.contains(action)) fail(error)
        val uris = stringList(raw["uris"], error)
        val persisted = stringList(raw["persistedUris"], error)
        if (uris.isEmpty() || uris.size > MAX_URIS || persisted.size > MAX_URIS ||
            uris.toSet().size != uris.size || persisted.toSet().size != persisted.size ||
            persisted.any { !it.startsWith("content:") || !uris.contains(it) }) {
            fail(error)
        }
        uris.forEach { validateUri(it, error) }
        return Record(id, action, uris.toList(), persisted.toList())
    }

    private fun stringList(value: Any?, error: String): List<String> =
        (value as? List<*> ?: fail(error)).map { it as? String ?: fail(error) }

    private fun validateId(id: String, error: String) {
        if (id.isBlank() || id.length > 128 || id.any { it.code < 32 || it.code == 127 }) fail(error)
    }

    private fun validateUri(value: String, error: String) {
        if (value.isEmpty() || value.length > MAX_URI_LENGTH ||
            value.any { it.code < 32 || it.code == 127 }) fail(error)
        val uri = try { URI(value) } catch (_: Exception) { fail(error) }
        if (uri.isOpaque || uri.rawFragment != null || uri.rawUserInfo != null ||
            uri.rawAuthority?.contains('@') == true || uri.rawPath.isNullOrEmpty()) fail(error)
        when (uri.scheme) {
            "content" -> if (uri.rawAuthority.isNullOrBlank()) fail(error)
            "file" -> if (!uri.rawPath.startsWith('/') || uri.rawQuery != null ||
                (!uri.rawAuthority.isNullOrEmpty() && uri.rawAuthority != "localhost")) fail(error)
            else -> fail(error)
        }
    }

    private fun encode(value: State): ByteArray = JSONObject().apply {
        put("version", 1)
        put("pending", JSONArray().apply {
            value.pending.forEach { record ->
                put(JSONObject().apply {
                    put("id", record.id)
                    put("action", record.action)
                    put("uris", JSONArray(record.uris))
                    put("persistedUris", JSONArray(record.persistedUris))
                })
            }
        })
        put("acknowledged", JSONArray(value.acknowledged.toList()))
    }.toString().toByteArray(Charsets.UTF_8)

    private fun jsonValues(array: JSONArray): List<Any> =
        (0 until array.length()).map { array.get(it) }

    private fun fail(code: String): Nothing = throw AudioOpenInboxStoreException(code)
}

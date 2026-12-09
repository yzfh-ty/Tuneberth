package de.tyverse.tuneberth.saf

import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Properties
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

internal data class SafNativeStore(
    val treeUri: String,
    val rootUri: String,
    val markerUri: String,
    val storeId: String,
    val grantPersistedAtMillis: Long,
) {
    fun wire(): Map<String, Any> = mapOf(
        "version" to 1, "treeUri" to treeUri, "rootUri" to rootUri,
        "markerUri" to markerUri, "storeId" to storeId,
        "grantPersistedAtMillis" to grantPersistedAtMillis,
    )
}

internal data class SafNativeDocument(
    val documentUri: String,
    val documentId: String,
    val creationId: String,
    val storeId: String,
    val ownershipProof: String,
) {
    fun wire(): Map<String, Any> = mapOf(
        "version" to 1, "documentUri" to documentUri, "documentId" to documentId,
        "creationId" to creationId, "storeId" to storeId,
        "ownershipProof" to ownershipProof,
    )
}

/** Local ownership proofs do not grant network/account authority. The private
 * key and active claims survive engine restart, and never leave app storage. */
internal class SafMediaStoreAuthority(private val directory: File) {
    companion object { private val lock = Any() }
    private val keyFile get() = File(directory, "ownership.key")
    private val claimsFile get() = File(directory, "claims.properties")

    private fun atomicWrite(target: File, bytes: ByteArray) {
        if (!directory.isDirectory && !directory.mkdirs()) throw SafStorageFailure("STORE_UNAVAILABLE")
        val temporary = File(directory, target.name + ".tmp")
        FileOutputStream(temporary).use { stream -> stream.write(bytes); stream.fd.sync() }
        if (!temporary.renameTo(target)) throw SafStorageFailure("STORE_UNAVAILABLE")
    }

    private fun key(): ByteArray = synchronized(lock) {
        if (!keyFile.exists()) {
            val value = ByteArray(32).also { SecureRandom().nextBytes(it) }
            atomicWrite(keyFile, value)
        }
        if (!keyFile.isFile || keyFile.length() != 32L) throw SafStorageFailure("STORE_UNAVAILABLE")
        keyFile.readBytes()
    }

    private fun proof(value: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key(), "HmacSHA256"))
        return mac.doFinal(value.toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }

    private fun quote(value: String): String = buildString {
        append('"')
        value.forEach { character ->
            when (character) {
                '\\' -> append("\\\\")
                '"' -> append("\\\"")
                else -> if (character.code < 0x20) append("\\u%04x".format(character.code)) else append(character)
            }
        }
        append('"')
    }

    fun marker(storeId: String, treeUri: String, rootUri: String): ByteArray {
        val body = "store\n$storeId\n$treeUri\n$rootUri"
        return ("{\"format\":\"tuneberth.offline.saf\",\"version\":1," +
            "\"storeId\":${quote(storeId)},\"treeUri\":${quote(treeUri)}," +
            "\"rootUri\":${quote(rootUri)},\"proof\":${quote(proof(body))}}\n").toByteArray(Charsets.UTF_8)
    }

    fun ownsMarker(bytes: ByteArray, storeId: String, treeUri: String, rootUri: String): Boolean =
        MessageDigest.isEqual(bytes, marker(storeId, treeUri, rootUri))

    fun document(store: SafNativeStore, uri: String, documentId: String, creationId: String): SafNativeDocument =
        SafNativeDocument(uri, documentId, creationId, store.storeId,
            proof("document\n${store.storeId}\n${store.rootUri}\n$creationId\n$uri\n$documentId"))

    fun ownsDocument(store: SafNativeStore, document: SafNativeDocument): Boolean {
        if (document.storeId != store.storeId ||
            !Regex("^[a-f0-9]{32}$").matches(document.creationId) ||
            !Regex("^[a-f0-9]{64}$").matches(document.ownershipProof)) return false
        val expected = this.document(store, document.documentUri, document.documentId, document.creationId)
        return MessageDigest.isEqual(expected.ownershipProof.toByteArray(), document.ownershipProof.toByteArray())
    }

    private fun claims(): Properties {
        if (!claimsFile.exists()) return Properties()
        if (!claimsFile.isFile || claimsFile.length() > 256 * 1024) throw SafStorageFailure("STORE_UNAVAILABLE")
        return Properties().also { properties ->
            claimsFile.inputStream().use(properties::load)
            val stores = properties.keys.map { it.toString().substringBefore('.') }.toSet()
            if (stores.any { !Regex("^[a-f0-9]{32}$").matches(it) } ||
                properties.keys.any { it.toString().substringAfter('.') !in setOf("tree", "root", "marker", "grant") }) {
                throw SafStorageFailure("STORE_UNAVAILABLE")
            }
            stores.forEach { id ->
                if (listOf("tree", "root", "marker").any { properties.getProperty("$id.$it").isNullOrEmpty() } ||
                    properties.getProperty("$id.grant")?.toLongOrNull()?.let { it !in 0..SafMediaStoreCore.MAX_BYTES } != false) {
                    throw SafStorageFailure("STORE_UNAVAILABLE")
                }
            }
        }
    }

    private fun save(properties: Properties) {
        val output = java.io.ByteArrayOutputStream()
        properties.store(output, "Tuneberth active SAF media store claims")
        atomicWrite(claimsFile, output.toByteArray())
    }

    fun claim(store: SafNativeStore) = synchronized(lock) {
        val properties = claims()
        val prefix = store.storeId + "."
        properties.setProperty(prefix + "tree", store.treeUri)
        properties.setProperty(prefix + "root", store.rootUri)
        properties.setProperty(prefix + "marker", store.markerUri)
        properties.setProperty(prefix + "grant", store.grantPersistedAtMillis.toString())
        save(properties)
    }

    fun claimed(storeId: String): SafNativeStore? = synchronized(lock) {
        val properties = claims()
        val prefix = storeId + "."
        val tree = properties.getProperty(prefix + "tree") ?: return null
        val root = properties.getProperty(prefix + "root") ?: throw SafStorageFailure("STORE_UNAVAILABLE")
        val marker = properties.getProperty(prefix + "marker") ?: throw SafStorageFailure("STORE_UNAVAILABLE")
        val time = properties.getProperty(prefix + "grant")?.toLongOrNull()
            ?: throw SafStorageFailure("STORE_UNAVAILABLE")
        SafNativeStore(tree, root, marker, storeId, time)
    }

    fun release(store: SafNativeStore) = synchronized(lock) {
        val current = claimed(store.storeId) ?: return
        if (current.treeUri != store.treeUri || current.rootUri != store.rootUri ||
            current.markerUri != store.markerUri) throw SafStorageFailure("STORE_CONFLICT")
        val properties = claims()
        properties.keys.filter { it.toString().startsWith(store.storeId + ".") }.toList().forEach(properties::remove)
        save(properties)
    }

    fun retainsGrant(treeUri: String): Boolean = synchronized(lock) {
        claims().entries.any { it.key.toString().endsWith(".tree") && it.value == treeUri }
    }

    fun managedRootKeys(keyOf: (String) -> SafDocumentKey): Set<SafDocumentKey> = synchronized(lock) {
        claims().entries.filter { it.key.toString().endsWith(".root") }
            .map { keyOf(it.value.toString()) }.toSet()
    }
}

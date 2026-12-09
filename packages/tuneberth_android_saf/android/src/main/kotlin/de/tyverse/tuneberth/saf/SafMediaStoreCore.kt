package de.tyverse.tuneberth.saf

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest

internal data class SafStoreGrant(val persistedAtMillis: Long, val readable: Boolean, val writable: Boolean)
internal data class SafStoreDocument(val uri: String, val id: String, val name: String, val directory: Boolean, val size: Long)

/** Provider identities and resource ownership are exercised by the same core on
 * Android and in JVM tests. Neither a name nor a URI prefix proves ownership. */
internal interface SafMediaStoreProvider {
    fun grant(treeUri: String): SafStoreGrant
    fun treeRoot(treeUri: String, scope: SafStorageResourceScope): SafStoreDocument
    fun document(uri: String, scope: SafStorageResourceScope): SafStoreDocument
    fun children(parentUri: String, scope: SafStorageResourceScope): List<SafStoreDocument>
    fun create(parentUri: String, mimeType: String, name: String, scope: SafStorageResourceScope): SafStoreDocument
    fun read(uri: String, scope: SafStorageResourceScope): InputStream
    fun write(uri: String, scope: SafStorageResourceScope): OutputStream
    fun delete(uri: String, scope: SafStorageResourceScope): Boolean
    fun key(uri: String): SafDocumentKey
}

internal class SafMediaStoreCore(
    private val provider: SafMediaStoreProvider,
    private val authority: SafMediaStoreAuthority,
    private val stagingRoot: File,
    private val registry: SafDocumentAccessRegistry = SafDocumentAccessRegistry.process,
) {
    companion object {
        const val MARKER = ".tuneberth-offline-store"
        const val MAX_CHILDREN = 100_000
        const val MAX_BYTES = 9_007_199_254_740_991L
        private val TOKEN = Regex("^[a-f0-9]{32}$")
        private val DIGEST = Regex("^[a-f0-9A-F]{40}$")
        private val BODY = Regex("^[a-f0-9]{64}(?:\\.[a-z0-9]{1,8}(?:\\.part)?|\\.migration-[a-f0-9]{32}\\.part)$")
        private val MIGRATION = Regex("^[a-f0-9]{64}\\.migration-[a-f0-9]{32}\\.part$")
    }

    private fun checkGrant(treeUri: String, expected: Long, scope: SafStorageResourceScope) {
        scope.check()
        val grant = provider.grant(treeUri)
        if (!grant.readable || !grant.writable || grant.persistedAtMillis != expected) throw SafStorageFailure("GRANT_CHANGED")
        scope.check()
    }

    private fun boundedChildren(uri: String, scope: SafStorageResourceScope): List<SafStoreDocument> {
        val rows = provider.children(uri, scope)
        if (rows.size > MAX_CHILDREN || rows.map { it.id }.toSet().size != rows.size) throw SafStorageFailure("STORE_CONTENT_INVALID")
        return rows
    }

    private fun markerBytes(uri: String, scope: SafStorageResourceScope): ByteArray {
        val stream = scope.attach(provider.read(uri, scope))
        try {
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(4096)
            while (true) {
                scope.check()
                val count = stream.read(buffer, 0, minOf(buffer.size, 16 * 1024 + 1 - output.size()))
                scope.check()
                if (count < 0) break
                if (count == 0) {
                    val value = stream.read()
                    scope.check()
                    if (value < 0) break
                    output.write(value)
                } else output.write(buffer, 0, count)
                if (output.size() > 16 * 1024) throw SafStorageFailure("STORE_CONTENT_INVALID")
            }
            return output.toByteArray()
        } finally { scope.close(stream) }
    }

    fun validateStore(store: SafNativeStore, scope: SafStorageResourceScope) {
        if (!TOKEN.matches(store.storeId) || store.grantPersistedAtMillis !in 0..MAX_BYTES) throw SafStorageFailure("INVALID_STORE")
        checkGrant(store.treeUri, store.grantPersistedAtMillis, scope)
        val tree = provider.treeRoot(store.treeUri, scope)
        val root = provider.document(store.rootUri, scope)
        if (!root.directory || boundedChildren(tree.uri, scope).none { it.id == root.id && it.uri == root.uri }) throw SafStorageFailure("STORE_CONTENT_INVALID")
        val marker = provider.document(store.markerUri, scope)
        if (marker.directory || marker.name != MARKER ||
            boundedChildren(root.uri, scope).none { it.id == marker.id && it.uri == marker.uri } ||
            !authority.ownsMarker(markerBytes(marker.uri, scope), store.storeId, store.treeUri, store.rootUri)) throw SafStorageFailure("STORE_CONTENT_INVALID")
        checkGrant(store.treeUri, store.grantPersistedAtMillis, scope)
    }

    fun prepare(treeUri: String, storeId: String, grantTime: Long, scope: SafStorageResourceScope): SafNativeStore {
        if (!TOKEN.matches(storeId) || grantTime !in 0..MAX_BYTES) throw SafStorageFailure("INVALID_STORE")
        checkGrant(treeUri, grantTime, scope)
        val existing = authority.claimed(storeId)
        if (existing != null) {
            if (existing.treeUri != treeUri) throw SafStorageFailure("STORE_CONFLICT")
            val current = existing.copy(grantPersistedAtMillis = grantTime)
            validateStore(current, scope)
            authority.claim(current)
            return current
        }
        val tree = provider.treeRoot(treeUri, scope)
        scope.hold(registry.acquireExclusive(provider.key(tree.uri), scope::check))
        val owned = mutableListOf<SafNativeStore>()
        for (candidate in boundedChildren(tree.uri, scope)) {
            if (!candidate.directory || candidate.name != "Tuneberth离线音频-$storeId") continue
            for (marker in boundedChildren(candidate.uri, scope).filter { it.name == MARKER && !it.directory }) {
                if (authority.ownsMarker(markerBytes(marker.uri, scope), storeId, treeUri, candidate.uri)) owned.add(SafNativeStore(treeUri, candidate.uri, marker.uri, storeId, grantTime))
            }
        }
        if (owned.size > 1) throw SafStorageFailure("STORE_CONFLICT")
        if (owned.size == 1) {
            validateStore(owned.single(), scope)
            authority.claim(owned.single())
            return owned.single()
        }
        val before = boundedChildren(tree.uri, scope).map { it.id }.toSet()
        val root = provider.create(tree.uri, "vnd.android.document/directory", "Tuneberth离线音频-$storeId", scope)
        if (!root.directory || root.id in before) throw SafStorageFailure("CREATION_NOT_NEW")
        val marker = provider.create(root.uri, "application/octet-stream", MARKER, scope)
        val output = scope.attach(provider.write(marker.uri, scope))
        try { output.write(authority.marker(storeId, treeUri, root.uri)); output.flush(); scope.check() }
        finally { scope.close(output) }
        val store = SafNativeStore(treeUri, root.uri, marker.uri, storeId, grantTime)
        validateStore(store, scope)
        authority.claim(store)
        return store
    }

    fun recover(store: SafNativeStore, scope: SafStorageResourceScope): SafNativeStore {
        validateStore(store, scope)
        val old = authority.claimed(store.storeId)
        if (old != null && (old.rootUri != store.rootUri || old.treeUri != store.treeUri || old.markerUri != store.markerUri)) throw SafStorageFailure("STORE_CONFLICT")
        authority.claim(store)
        return store
    }

    fun create(store: SafNativeStore, creationId: String, displayName: String, mime: String, scope: SafStorageResourceScope): SafNativeDocument {
        if (!TOKEN.matches(creationId) || displayName.isBlank() || displayName.length > 255 ||
            displayName.any { it == '/' || it == '\\' || it.code < 0x20 } || mime.length > 128 ||
            !Regex("^[a-zA-Z0-9!#$&^_.+-]+/[a-zA-Z0-9!#$&^_.+-]+$").matches(mime)) throw SafStorageFailure("INVALID_ARGUMENT")
        validateStore(store, scope)
        scope.hold(registry.acquireExclusive(provider.key(store.rootUri), scope::check))
        val before = boundedChildren(store.rootUri, scope).map { it.id }.toSet()
        val result = provider.create(store.rootUri, mime, "$creationId-$displayName", scope)
        if (result.directory || result.id in before) throw SafStorageFailure("CREATION_NOT_NEW")
        val stream = scope.attach(provider.read(result.uri, scope))
        try { scope.check(); if (stream.read() != -1) throw SafStorageFailure("CREATION_NOT_NEW"); scope.check() }
        finally { scope.close(stream) }
        val reference = authority.document(store, result.uri, result.id, creationId)
        validateDocument(store, reference, scope)
        return reference
    }

    private fun validateDocument(store: SafNativeStore, reference: SafNativeDocument, scope: SafStorageResourceScope) {
        validateStore(store, scope)
        if (!authority.ownsDocument(store, reference)) throw SafStorageFailure("DOCUMENT_NOT_OWNED")
        if (boundedChildren(store.rootUri, scope).none { it.id == reference.documentId || it.uri == reference.documentUri }) throw SafStorageFailure("DOCUMENT_MISSING")
        val document = provider.document(reference.documentUri, scope)
        if (document.directory || document.id != reference.documentId ||
            boundedChildren(store.rootUri, scope).none { it.id == document.id && it.uri == document.uri }) throw SafStorageFailure("DOCUMENT_NOT_OWNED")
    }

    private fun checkFingerprint(sha1: String, bytes: Long) {
        if (!DIGEST.matches(sha1) || bytes !in 1..MAX_BYTES) throw SafStorageFailure("INVALID_ARGUMENT")
    }

    private fun verifyBody(store: SafNativeStore, document: SafNativeDocument, sha1: String, bytes: Long, scope: SafStorageResourceScope): Map<String, Any> {
        checkFingerprint(sha1, bytes)
        validateDocument(store, document, scope)
        val stream = scope.attach(provider.read(document.documentUri, scope))
        val result = try { FreshDocumentContentReader.read(stream, sha1, bytes) { checkGrant(store.treeUri, store.grantPersistedAtMillis, scope) } }
        catch (failure: FreshDocumentContentReader.Failure) { throw SafStorageFailure(failure.code) }
        finally { scope.close(stream) }
        validateDocument(store, document, scope)
        return mapOf("sha1" to result.sha1, "byteSize" to result.byteSize)
    }

    fun verify(store: SafNativeStore, document: SafNativeDocument, sha1: String, bytes: Long, scope: SafStorageResourceScope): Map<String, Any> {
        scope.hold(registry.acquireRead(provider.key(document.documentUri)))
        return verifyBody(store, document, sha1, bytes, scope)
    }

    private fun transfer(input: InputStream, output: OutputStream, store: SafNativeStore, sha1: String, bytes: Long, scope: SafStorageResourceScope) {
        val digest = MessageDigest.getInstance("SHA-1")
        var total = 0L
        val buffer = ByteArray(64 * 1024)
        while (true) {
            checkGrant(store.treeUri, store.grantPersistedAtMillis, scope)
            var count = input.read(buffer, 0, minOf(buffer.size.toLong(), bytes - total + 1).toInt())
            scope.check()
            if (count < 0) break
            if (count == 0) {
                val value = input.read()
                scope.check()
                if (value < 0) break
                buffer[0] = value.toByte()
                count = 1
            }
            total += count
            if (total > bytes) throw SafStorageFailure("CONTENT_MISMATCH")
            digest.update(buffer, 0, count)
            output.write(buffer, 0, count)
            scope.check()
        }
        val actual = digest.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
        if (total != bytes || !actual.equals(sha1, true)) throw SafStorageFailure("CONTENT_MISMATCH")
        output.flush()
        scope.check()
    }

    fun copy(store: SafNativeStore, document: SafNativeDocument, source: File, sha1: String, bytes: Long, scope: SafStorageResourceScope): Map<String, Any> {
        checkFingerprint(sha1, bytes)
        val file = source.canonicalFile
        if (source.absoluteFile != file || !file.isFile || file.parentFile != stagingRoot.canonicalFile || !BODY.matches(file.name)) throw SafStorageFailure("INVALID_PRIVATE_SOURCE")
        scope.hold(registry.acquireExclusive(provider.key(document.documentUri), scope::check))
        validateDocument(store, document, scope)
        val input = scope.attach(FileInputStream(file))
        val output = scope.attach(provider.write(document.documentUri, scope))
        try { transfer(input, output, store, sha1, bytes, scope) }
        finally { try { scope.close(output) } finally { scope.close(input) } }
        return verifyBody(store, document, sha1, bytes, scope)
    }

    fun delete(store: SafNativeStore, document: SafNativeDocument, scope: SafStorageResourceScope) {
        scope.hold(registry.acquireExclusive(provider.key(document.documentUri), scope::check))
        validateStore(store, scope)
        if (!authority.ownsDocument(store, document)) throw SafStorageFailure("DOCUMENT_NOT_OWNED")
        if (boundedChildren(store.rootUri, scope).none { it.id == document.documentId || it.uri == document.documentUri }) {
            // Actual provider listing plus a signed reference makes lost-reply retries safe.
            checkGrant(store.treeUri, store.grantPersistedAtMillis, scope)
            return
        }
        validateDocument(store, document, scope)
        if (!provider.delete(document.documentUri, scope)) throw SafStorageFailure("DELETE_FAILED")
        if (boundedChildren(store.rootUri, scope).any { it.id == document.documentId }) throw SafStorageFailure("DELETE_FAILED")
        checkGrant(store.treeUri, store.grantPersistedAtMillis, scope)
    }

    fun exportPrivate(store: SafNativeStore, document: SafNativeDocument, target: File, sha1: String, bytes: Long, scope: SafStorageResourceScope): Map<String, Any> {
        checkFingerprint(sha1, bytes)
        val file = target.canonicalFile
        if (target.absoluteFile != file || file.parentFile != stagingRoot.canonicalFile || !MIGRATION.matches(file.name) || !file.createNewFile()) throw SafStorageFailure("INVALID_PRIVATE_TARGET")
        scope.hold(registry.acquireRead(provider.key(document.documentUri)))
        validateDocument(store, document, scope)
        val input = scope.attach(provider.read(document.documentUri, scope))
        val output = scope.attach(FileOutputStream(file))
        try { transfer(input, output, store, sha1, bytes, scope); output.fd.sync() }
        finally { try { scope.close(output) } finally { scope.close(input) } }
        val reopened = scope.attach(FileInputStream(file))
        val result = try { FreshDocumentContentReader.read(reopened, sha1, bytes, scope::check) }
        catch (failure: FreshDocumentContentReader.Failure) { throw SafStorageFailure(failure.code) }
        finally { scope.close(reopened) }
        validateDocument(store, document, scope)
        return mapOf("sha1" to result.sha1, "byteSize" to result.byteSize)
    }

    fun release(store: SafNativeStore, scope: SafStorageResourceScope) {
        validateStore(store, scope)
        authority.release(store)
    }
}

package de.tyverse.tuneberth.saf

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest

class SafMediaStoreCoreTest {
    @get:Rule val temporary = TemporaryFolder()
    private val storeId = "a".repeat(32)
    private val creationId = "b".repeat(32)
    private val tree = "content://provider/tree/main"

    private class Provider : SafMediaStoreProvider {
        val nodes = linkedMapOf<String, SafStoreDocument>()
        val parents = mutableMapOf<String, String>()
        val bodies = mutableMapOf<String, ByteArray>()
        var time = 0L
        var writable = true
        var deletes = 0
        var reads = 0L
        var failAudioClose = false
        private var next = 0
        val root = SafStoreDocument("content://provider/tree/main/document/root", "root", "Music", true, 0)
        init { nodes[root.uri] = root }
        override fun grant(treeUri: String) = SafStoreGrant(time, true, writable)
        override fun treeRoot(treeUri: String, scope: SafStorageResourceScope) = root
        override fun document(uri: String, scope: SafStorageResourceScope) = nodes[uri] ?: throw SafStorageFailure("DOCUMENT_MISSING")
        override fun children(parentUri: String, scope: SafStorageResourceScope) = nodes.values.filter { parents[it.uri] == parentUri }
        override fun create(parentUri: String, mimeType: String, name: String, scope: SafStorageResourceScope): SafStoreDocument {
            val id = "document${++next}"
            val result = SafStoreDocument("content://provider/tree/main/document/$id", id, name, mimeType == "vnd.android.document/directory", 0)
            nodes[result.uri] = result
            parents[result.uri] = parentUri
            bodies[result.uri] = byteArrayOf()
            return result
        }
        override fun read(uri: String, scope: SafStorageResourceScope): InputStream {
            val bytes = bodies[uri] ?: throw SafStorageFailure("DOCUMENT_MISSING")
            return object : ByteArrayInputStream(bytes) {
                override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                    val count = super.read(buffer, offset, length)
                    if (nodes[uri]?.name?.endsWith("song.mp3") == true && count > 0) reads += count
                    return count
                }
            }
        }
        override fun write(uri: String, scope: SafStorageResourceScope): OutputStream = object : ByteArrayOutputStream() {
            override fun close() {
                if (failAudioClose && nodes[uri]?.name?.endsWith("song.mp3") == true) throw java.io.IOException("provider close failed")
                bodies[uri] = toByteArray()
                super.close()
            }
        }
        override fun delete(uri: String, scope: SafStorageResourceScope): Boolean {
            deletes++
            parents.remove(uri)
            bodies.remove(uri)
            return nodes.remove(uri) != null
        }
        override fun key(uri: String) = SafDocumentKey("provider", uri.substringAfterLast('/'))
    }

    private data class Fixture(val provider: Provider, val authority: SafMediaStoreAuthority, val core: SafMediaStoreCore, val staging: File)
    private fun fixture(): Fixture {
        val provider = Provider()
        val authority = SafMediaStoreAuthority(temporary.newFolder())
        val staging = temporary.newFolder("offline_audio")
        return Fixture(provider, authority, SafMediaStoreCore(provider, authority, staging, SafDocumentAccessRegistry()), staging)
    }
    private fun <T> scoped(action: (SafStorageResourceScope) -> T): T {
        val scope = SafStorageResourceScope()
        try { return action(scope) } finally { scope.closeRemaining() }
    }
    private fun store(f: Fixture) = scoped { f.core.prepare(tree, storeId, f.provider.time, it) }
    private fun document(f: Fixture, store: SafNativeStore, creation: String = creationId) = scoped { f.core.create(store, creation, "song.mp3", "audio/mpeg", it) }
    private fun digest(bytes: ByteArray) = MessageDigest.getInstance("SHA-1").digest(bytes).joinToString("") { "%02x".format(it.toInt() and 0xff) }
    private fun failure(code: String, action: () -> Unit) {
        try { action(); fail("Expected $code") } catch (error: SafStorageFailure) { assertEquals(code, error.code) }
    }
    private fun source(f: Fixture, bytes: ByteArray) = File(f.staging, "c".repeat(64) + ".mp3.part").also { it.writeBytes(bytes) }

    @Test fun prepareRequiresSignedMarkerAndNeverAdoptsDirectoryByName() {
        val f = fixture()
        val unrelated = f.provider.create(f.provider.root.uri, "vnd.android.document/directory", "Tuneberth离线音频-$storeId", SafStorageResourceScope())
        f.provider.create(unrelated.uri, "application/octet-stream", SafMediaStoreCore.MARKER, SafStorageResourceScope())
        val owned = store(f)
        assertNotEquals(unrelated.uri, owned.rootUri)
        assertTrue(f.provider.nodes.containsKey(unrelated.uri))
        assertTrue(f.authority.retainsGrant(tree))
    }

    @Test fun durableStoreRecoversAcrossAuthorityInstancesAndAcceptsGrantTimeZero() {
        val f = fixture()
        val owned = store(f)
        assertEquals(0L, owned.grantPersistedAtMillis)
        assertEquals(owned, scoped { f.core.recover(owned, it) })
        assertEquals(owned, f.authority.claimed(storeId))
    }

    @Test fun tamperedMarkerRejectsRecoveryAndDeletion() {
        val f = fixture(); val owned = store(f); val doc = document(f, owned)
        f.provider.bodies[owned.markerUri] = "forged".toByteArray()
        failure("STORE_CONTENT_INVALID") { scoped { f.core.delete(owned, doc, it) } }
        assertEquals(0, f.provider.deletes)
        assertTrue(f.provider.nodes.containsKey(doc.documentUri))
    }

    @Test fun ownershipProofBindsActualProviderIdentity() {
        val f = fixture(); val owned = store(f); val doc = document(f, owned)
        failure("DOCUMENT_NOT_OWNED") { scoped { f.core.delete(owned, doc.copy(documentId = "forged"), it) } }
        failure("DOCUMENT_NOT_OWNED") { scoped { f.core.delete(owned, doc.copy(creationId = "e".repeat(32)), it) } }
        assertEquals(0, f.provider.deletes)
    }

    @Test fun deletionLostReplyIsIdempotentButForgedAbsentReferenceFails() {
        val f = fixture(); val owned = store(f); val doc = document(f, owned)
        scoped { f.core.delete(owned, doc, it) }
        scoped { f.core.delete(owned, doc, it) }
        assertEquals(1, f.provider.deletes)
        failure("DOCUMENT_NOT_OWNED") { scoped { f.core.delete(owned, doc.copy(documentUri = doc.documentUri + "other"), it) } }
        failure("DOCUMENT_MISSING") { scoped { f.core.verify(owned, doc, "0".repeat(40), 1, it) } }
    }

    @Test fun copyReadsEntireBodyAndReopensProviderForVerification() {
        val f = fixture(); val owned = store(f); val doc = document(f, owned)
        val bytes = ByteArray(160_000) { (it % 251).toByte() }
        val result = scoped { f.core.copy(owned, doc, source(f, bytes), digest(bytes), bytes.size.toLong(), it) }
        assertEquals(digest(bytes), result["sha1"])
        assertArrayEquals(bytes, f.provider.bodies[doc.documentUri])
        assertEquals(bytes.size.toLong(), f.provider.reads)
        f.provider.bodies[doc.documentUri] = bytes.copyOf().also { it[it.lastIndex] = 99 }
        failure("CONTENT_MISMATCH") { scoped { f.core.verify(owned, doc, digest(bytes), bytes.size.toLong(), it) } }
        f.provider.bodies[doc.documentUri] = bytes + byteArrayOf(1)
        failure("CONTENT_MISMATCH") { scoped { f.core.verify(owned, doc, digest(bytes), bytes.size.toLong(), it) } }
    }

    @Test fun exportThenCopyAcceptsOnlyExactMigrationStagingName() {
        val f = fixture(); val owned = store(f); val first = document(f, owned)
        val bytes = ByteArray(140_000) { (it % 251).toByte() }
        scoped { f.core.copy(owned, first, source(f, bytes), digest(bytes), bytes.size.toLong(), it) }
        val target = File(f.staging, "c".repeat(64) + ".migration-" + "d".repeat(32) + ".part")
        scoped { f.core.exportPrivate(owned, first, target, digest(bytes), bytes.size.toLong(), it) }
        assertArrayEquals(bytes, target.readBytes())
        val second = document(f, owned, "e".repeat(32))
        scoped { f.core.copy(owned, second, target, digest(bytes), bytes.size.toLong(), it) }
        assertArrayEquals(bytes, f.provider.bodies[second.documentUri])
        val malformed = File(f.staging, "c".repeat(64) + ".migration-short.part").also { it.writeBytes(bytes) }
        failure("INVALID_PRIVATE_SOURCE") { scoped { f.core.copy(owned, second, malformed, digest(bytes), bytes.size.toLong(), it) } }
    }

    @Test fun exportNeverOverwritesExistingPrivateBody() {
        val f = fixture(); val owned = store(f); val doc = document(f, owned)
        val target = File(f.staging, "c".repeat(64) + ".migration-" + "d".repeat(32) + ".part").also { it.writeText("retained") }
        failure("INVALID_PRIVATE_TARGET") { scoped { f.core.exportPrivate(owned, doc, target, "0".repeat(40), 1, it) } }
        assertEquals("retained", target.readText())
    }

    @Test fun copyRejectsFilesOutsideStagingAndSymlinks() {
        val f = fixture(); val owned = store(f); val doc = document(f, owned)
        val outside = temporary.newFile().also { it.writeText("audio") }
        failure("INVALID_PRIVATE_SOURCE") { scoped { f.core.copy(owned, doc, outside, digest(outside.readBytes()), 5, it) } }
        val link = File(f.staging, "c".repeat(64) + ".mp3")
        java.nio.file.Files.createSymbolicLink(link.toPath(), outside.toPath())
        failure("INVALID_PRIVATE_SOURCE") { scoped { f.core.copy(owned, doc, link, digest(outside.readBytes()), 5, it) } }
    }

    @Test fun changedGrantRequiresExplicitRecoveryAndProofSurvivesReauthorization() {
        val f = fixture(); val owned = store(f); val doc = document(f, owned)
        f.provider.time = 1234
        failure("GRANT_CHANGED") { scoped { f.core.recover(owned, it) } }
        val renewed = scoped { f.core.prepare(tree, storeId, f.provider.time, it) }
        assertEquals(owned.rootUri, renewed.rootUri)
        assertEquals(owned.markerUri, renewed.markerUri)
        assertTrue(f.authority.ownsDocument(renewed, doc))
        assertEquals(1234L, f.authority.claimed(storeId)!!.grantPersistedAtMillis)
        f.provider.writable = false
        failure("GRANT_CHANGED") { scoped { f.core.delete(renewed, doc, it) } }
    }

    @Test fun malformedPrivateClaimsNeverPermitGrantRelease() {
        val directory = temporary.newFolder()
        val authority = SafMediaStoreAuthority(directory)
        File(directory, "claims.properties").writeText("$storeId.root=missing-tree\n")
        failure("STORE_UNAVAILABLE") { authority.retainsGrant(tree) }
    }

    @Test fun scanExclusionUsesClaimedProviderIdentityAcrossTreeUriAliases() {
        val f = fixture(); val owned = store(f)
        val roots = f.authority.managedRootKeys(f.provider::key)
        val sameDocumentUnderAnotherTree = owned.rootUri.replace("/tree/main/", "/tree/alias/")
        assertTrue(roots.contains(f.provider.key(sameDocumentUnderAnotherTree)))
        assertFalse(roots.contains(SafDocumentKey("other-provider", f.provider.key(owned.rootUri).documentId)))
        assertFalse(roots.contains(f.provider.key(f.provider.root.uri)))
        scoped { f.core.release(owned, it) }
        assertTrue(f.authority.managedRootKeys(f.provider::key).isEmpty())
    }
}

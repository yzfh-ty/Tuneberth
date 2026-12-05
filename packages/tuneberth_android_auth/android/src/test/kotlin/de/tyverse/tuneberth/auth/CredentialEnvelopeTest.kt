package de.tyverse.tuneberth.auth

import java.sql.Connection
import java.sql.DriverManager
import java.sql.SQLException
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import org.junit.Assert.*
import org.junit.Test

class CredentialEnvelopeTest {
    private val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    private val codec = CredentialEnvelopeCodec { key }

    @Test fun freshSchemaIsVirginWithoutKeystoreAccess() = database { db ->
        val noKey = CredentialEnvelopeCodec { error("A virgin store must not open a key") }
        db.transaction { CredentialSchema.upgrade(db, noKey) }
        val row = db.read(2)
        assertEquals(2, db.version)
        assertFalse(row.initialized)
        assertEquals(0L, row.revision)
        assertEquals(0L, row.authorizationGeneration)
        assertNull(noKey.decrypt(row))
    }

    @Test fun legacyLoginIsReencryptedWithItsOriginalRevisionAndNewGeneration() = database { db ->
        val payload = "{\"accessToken\":\"fixture-听泊\",\"refreshToken\":\"fixture\"}"
        val original = legacy(41, payload)
        db.legacy(original)
        db.transaction { CredentialSchema.upgrade(db, codec) }
        val migrated = db.read(2)
        assertEquals(2, db.version)
        assertTrue(migrated.initialized)
        assertEquals(41L, migrated.revision)
        assertEquals(1L, migrated.authorizationGeneration)
        assertEquals(payload, codec.decrypt(migrated))
        assertFalse(original.iv!!.contentEquals(migrated.iv!!))
        assertFalse(original.ciphertext!!.contentEquals(migrated.ciphertext!!))
        assertThrows(AEADBadTagException::class.java) {
            codec.decrypt(migrated.copy(version = 1, authorizationGeneration = 0))
        }
    }

    @Test fun legacyLogoutRemainsAnInitializedTombstoneWithoutAKey() = database { db ->
        val original = legacy(19, null)
        db.legacy(original)
        val noKey = CredentialEnvelopeCodec { error("A tombstone must not open a key") }
        db.transaction { CredentialSchema.upgrade(db, noKey) }
        val migrated = db.read(2)
        assertTrue(migrated.initialized)
        assertEquals(19L, migrated.revision)
        assertEquals(1L, migrated.authorizationGeneration)
        assertNull(noKey.decrypt(migrated))
        assertNull(migrated.iv)
        assertNull(migrated.ciphertext)
    }

    @Test fun legacyVirginRemainsEligibleForExactlyItsInitialMigration() = database { db ->
        db.legacy(CredentialEnvelope(1, false, 0, 0, null, null))
        db.transaction { CredentialSchema.upgrade(db, codec) }
        val virgin = db.read(2)
        assertFalse(virgin.initialized)
        assertEquals(0L, virgin.authorizationGeneration)
        val initialized = codec.next(virgin, "fixture", revokeAuthorization = true)
        assertEquals(1L, initialized.revision)
        assertEquals(1L, initialized.authorizationGeneration)
        assertEquals("fixture", codec.decrypt(initialized))
    }

    @Test fun migrationEncryptionFailureRollsBackLegacyRowAndVersion() = database { db ->
        val original = legacy(7, "fixture")
        db.legacy(original)
        val failEncryption = CredentialEnvelopeCodec { create ->
            if (create) error("fixture key unavailable") else key
        }
        assertThrows(IllegalStateException::class.java) {
            db.transaction { CredentialSchema.upgrade(db, failEncryption) }
        }
        assertLegacyUnchanged(db, original)
        db.transaction { CredentialSchema.upgrade(db, codec) }
        assertEquals("fixture", codec.decrypt(db.read(2)))
    }

    @Test fun failureAfterDroppingLegacyTableStillRollsBackSchemaAndCiphertext() = database { db ->
        val original = legacy(17, "fixture")
        db.legacy(original)
        db.rejectSql = "ALTER TABLE auth_state_v2 RENAME TO auth_state"
        assertThrows(SQLException::class.java) {
            db.transaction { CredentialSchema.upgrade(db, codec) }
        }
        assertLegacyUnchanged(db, original)
        db.rejectSql = null
        db.transaction { CredentialSchema.upgrade(db, codec) }
        assertEquals("fixture", codec.decrypt(db.read(2)))
    }

    @Test fun invalidLegacyAuthenticationTagNeverBecomesARevokedOrVirginRow() = database { db ->
        val original = legacy(5, "fixture").let { row ->
            row.copy(ciphertext = row.ciphertext!!.clone().apply { this[0] = (this[0].toInt() xor 1).toByte() })
        }
        db.legacy(original)
        assertThrows(AEADBadTagException::class.java) {
            db.transaction { CredentialSchema.upgrade(db, codec) }
        }
        assertLegacyUnchanged(db, original)
    }

    @Test fun missingLegacyDecryptionKeyDoesNotInitializeAnEmptyReplacement() = database { db ->
        val original = legacy(3, "fixture")
        db.legacy(original)
        val noKey = CredentialEnvelopeCodec { error("fixture missing key") }
        assertThrows(IllegalStateException::class.java) {
            db.transaction { CredentialSchema.upgrade(db, noKey) }
        }
        assertLegacyUnchanged(db, original)
    }

    @Test fun explicitObservationAndRevocationCanRecoverAMissingLegacyKey() = database { db ->
        val original = legacy(23, "unreadable-fixture")
        db.legacy(original)
        val noKey = CredentialEnvelopeCodec { error("fixture missing key") }
        assertThrows(IllegalStateException::class.java) {
            db.transaction { CredentialSchema.upgrade(db, noKey) }
        }
        val observation = CredentialSchema.replacementObservation(db, noKey)
        assertEquals(2, observation.version)
        assertEquals(23L, observation.revision)
        assertEquals(1L, observation.authorizationGeneration)
        assertNull(observation.ciphertext)
        assertLegacyUnchanged(db, original)
        db.transaction {
            val revoked = CredentialSchema.revokeLegacy(db, noKey, observation.revision)
            assertEquals(24L, revoked.revision)
            assertEquals(2L, revoked.authorizationGeneration)
            assertNull(noKey.decrypt(revoked))
        }
        assertEquals(2, db.version)
        assertTrue(db.read(2).initialized)
        assertNull(db.read(2).ciphertext)
    }

    @Test fun explicitRevocationCanRecoverACorruptLegacyAuthenticationTag() = database { db ->
        val original = legacy(9, "fixture").let { row ->
            row.copy(ciphertext = row.ciphertext!!.clone().apply { this[lastIndex] = (this[lastIndex].toInt() xor 1).toByte() })
        }
        db.legacy(original)
        assertThrows(AEADBadTagException::class.java) {
            db.transaction { CredentialSchema.upgrade(db, codec) }
        }
        val observation = CredentialSchema.replacementObservation(db, codec)
        assertLegacyUnchanged(db, original)
        db.transaction { CredentialSchema.revokeLegacy(db, codec, observation.revision) }
        val revoked = db.read(2)
        assertEquals(10L, revoked.revision)
        assertEquals(2L, revoked.authorizationGeneration)
        assertNull(codec.decrypt(revoked))
        val signedIn = codec.next(revoked, "replacement-fixture", revokeAuthorization = false)
        assertEquals(2L, signedIn.authorizationGeneration)
        assertEquals("replacement-fixture", codec.decrypt(signedIn))
    }

    @Test fun staleExplicitLegacyRevocationRollsBackWithoutErasingANewerOwner() = database { db ->
        db.legacy(legacy(8, "old-fixture"))
        val observation = CredentialSchema.replacementObservation(db, codec)
        val newer = legacy(9, "new-owner-fixture")
        db.transaction {
            db.execute("DELETE FROM auth_state")
            db.insert("auth_state", newer)
        }
        assertThrows(RevisionConflict::class.java) {
            db.transaction { CredentialSchema.revokeLegacy(db, codec, observation.revision) }
        }
        assertLegacyUnchanged(db, newer)
        assertEquals("new-owner-fixture", codec.decrypt(db.read(1)))
    }

    @Test fun explicitLegacyRevocationCrashAfterDropRestoresTheExactOldCiphertext() = database { db ->
        val original = legacy(14, "fixture")
        db.legacy(original)
        db.rejectSql = "ALTER TABLE auth_state_v2 RENAME TO auth_state"
        assertThrows(SQLException::class.java) {
            db.transaction { CredentialSchema.revokeLegacy(db, codec, original.revision) }
        }
        assertLegacyUnchanged(db, original)
        db.rejectSql = null
        db.transaction { CredentialSchema.revokeLegacy(db, codec, original.revision) }
        assertEquals(15L, db.read(2).revision)
        assertEquals(2L, db.read(2).authorizationGeneration)
        assertNull(codec.decrypt(db.read(2)))
    }

    @Test fun explicitRevocationOfLegacyVirginAndTombstoneUsesTheirMappedGeneration() {
        for (original in listOf(
            CredentialEnvelope(1, false, 0, 0, null, null),
            CredentialEnvelope(1, true, 4, 0, null, null),
        )) {
            database { db ->
                db.legacy(original)
                val noKey = CredentialEnvelopeCodec { error("Tombstones do not need keys") }
                db.transaction { CredentialSchema.revokeLegacy(db, noKey, original.revision) }
                val revoked = db.read(2)
                assertEquals(original.revision + 1, revoked.revision)
                assertEquals(if (original.initialized) 2L else 1L, revoked.authorizationGeneration)
                assertTrue(revoked.initialized)
                assertNull(noKey.decrypt(revoked))
            }
        }
    }

    @Test fun explicitObservationDoesNotRepairInvalidLegacyMetadata() = database { db ->
        db.execute("CREATE TABLE auth_state (singleton INTEGER, version INTEGER, initialized INTEGER, revision INTEGER, iv BLOB, ciphertext BLOB)")
        db.execute("INSERT INTO auth_state VALUES (1, 1, 1, 0, NULL, NULL)")
        db.version = 1
        assertThrows(IllegalStateException::class.java) { CredentialSchema.replacementObservation(db, codec) }
        assertThrows(IllegalStateException::class.java) {
            db.transaction { CredentialSchema.revokeLegacy(db, codec, 0) }
        }
        assertEquals(1, db.version)
        assertEquals(0L, db.read(1).revision)
    }

    @Test fun explicitLegacyRevocationCannotWrapAnExhaustedRevision() = database { db ->
        val original = legacy(MAX_CREDENTIAL_REVISION, null)
        db.legacy(original)
        assertThrows(IllegalStateException::class.java) {
            db.transaction { CredentialSchema.revokeLegacy(db, codec, original.revision) }
        }
        assertLegacyUnchanged(db, original)
    }

    @Test fun versionZeroWithExistingSchemaIsPreservedAsAnError() = database { db ->
        db.execute("CREATE TABLE existing_data (value TEXT)")
        assertThrows(IllegalStateException::class.java) {
            db.transaction { CredentialSchema.upgrade(db, codec) }
        }
        assertEquals(0, db.version)
        assertEquals(listOf("existing_data"), db.tableNames())
    }

    @Test fun unsupportedVersionIsNeverRecreatedOrDowngraded() = database { db ->
        db.version = 7
        assertThrows(IllegalStateException::class.java) {
            db.transaction { CredentialSchema.upgrade(db, codec) }
        }
        assertEquals(7, db.version)
        assertEquals(emptyList<String>(), db.tableNames())
    }

    @Test fun corruptLegacyMetadataAbortsBeforeReplacingItsTable() = database { db ->
        db.execute("CREATE TABLE auth_state (singleton INTEGER, version INTEGER, initialized INTEGER, revision INTEGER, iv BLOB, ciphertext BLOB)")
        db.execute("INSERT INTO auth_state VALUES (1, 1, 1, 0, NULL, NULL)")
        db.version = 1
        assertThrows(IllegalStateException::class.java) {
            db.transaction { CredentialSchema.upgrade(db, codec) }
        }
        assertEquals(1, db.version)
        assertEquals(listOf("auth_state"), db.tableNames())
        assertEquals(0L, db.read(1).revision)
    }

    @Test fun refreshAdvancesRevisionWithoutChangingAuthorizationGeneration() {
        val initial = codec.envelope(true, 8, 3, "old-fixture")
        val refreshed = codec.next(initial, "new-fixture", revokeAuthorization = false)
        assertEquals(9L, refreshed.revision)
        assertEquals(3L, refreshed.authorizationGeneration)
        assertEquals("new-fixture", codec.decrypt(refreshed))
        assertFalse(initial.ciphertext!!.contentEquals(refreshed.ciphertext!!))
    }

    @Test fun replacementAndClearAdvanceBothCountersAndRevokeBeforeLogin() {
        val initial = codec.envelope(true, 8, 3, "old-fixture")
        val replacing = codec.next(initial, null, revokeAuthorization = true)
        assertEquals(9L, replacing.revision)
        assertEquals(4L, replacing.authorizationGeneration)
        assertTrue(replacing.initialized)
        assertNull(codec.decrypt(replacing))
        val signedIn = codec.next(replacing, "new-fixture", revokeAuthorization = false)
        assertEquals(10L, signedIn.revision)
        assertEquals(4L, signedIn.authorizationGeneration)
        val cleared = codec.next(signedIn, null, revokeAuthorization = true)
        assertEquals(11L, cleared.revision)
        assertEquals(5L, cleared.authorizationGeneration)
        assertNull(codec.decrypt(cleared))
    }

    @Test fun refreshCannotAuthorizeAVirginStore() {
        val virgin = codec.envelope(false, 0, 0, null)
        assertThrows(IllegalStateException::class.java) {
            codec.next(virgin, "fixture", revokeAuthorization = false)
        }
        val revoked = codec.next(virgin, null, revokeAuthorization = true)
        assertEquals(1L, revoked.revision)
        assertEquals(1L, revoked.authorizationGeneration)
        assertNull(codec.decrypt(revoked))
    }

    @Test fun revisionAndGenerationBoundsNeverWrapOrProduceZeroAuthorization() {
        val exhausted = codec.envelope(true, MAX_CREDENTIAL_REVISION, 1, null)
        for (revoke in listOf(false, true)) {
            assertThrows(IllegalStateException::class.java) { codec.next(exhausted, "fixture", revoke) }
        }
        for ((revision, generation) in listOf(0L to 0L, 1L to 0L, 1L to 2L, -1L to 1L)) {
            assertThrows(IllegalStateException::class.java) {
                codec.envelope(true, revision, generation, null)
            }
        }
        val last = codec.envelope(true, MAX_CREDENTIAL_REVISION - 1, MAX_CREDENTIAL_REVISION - 1, null)
        val final = codec.next(last, null, revokeAuthorization = true)
        assertEquals(MAX_CREDENTIAL_REVISION, final.revision)
        assertEquals(MAX_CREDENTIAL_REVISION, final.authorizationGeneration)
    }

    @Test fun aadAuthenticatesVersionRevisionAndAuthorizationGeneration() {
        val row = codec.envelope(true, 12, 5, "fixture")
        for (tampered in listOf(
            row.copy(revision = 13),
            row.copy(authorizationGeneration = 6),
            row.copy(version = 1, authorizationGeneration = 0),
        )) {
            assertThrows(AEADBadTagException::class.java) { codec.decrypt(tampered) }
        }
    }

    @Test fun currentSchemaEnforcesTheCounterAndTombstoneInvariants() = database { db ->
        db.transaction { CredentialSchema.upgrade(db, codec) }
        for (assignment in listOf(
            "authorization_generation = 1",
            "initialized = 1",
            "revision = 1",
            "iv = X'00'",
            "version = 1",
        )) {
            assertThrows(SQLException::class.java) {
                db.execute("UPDATE auth_state SET $assignment WHERE singleton = 1")
            }
        }
        db.execute("UPDATE auth_state SET initialized = 1, revision = 3, authorization_generation = 2")
        assertThrows(SQLException::class.java) {
            db.execute("UPDATE auth_state SET authorization_generation = 4")
        }
    }

    @Test fun wireRequestsRejectCoercionsExtraKeysAndOversizedUtf8() {
        CredentialWireArguments.requireNoArguments(null)
        assertThrows(InvalidArguments::class.java) { CredentialWireArguments.requireNoArguments(emptyMap<String, Any?>()) }
        assertThrows(InvalidArguments::class.java) { CredentialWireArguments.arguments(null) }
        for (value in listOf(1.0, "1", true, -1L, MAX_CREDENTIAL_REVISION + 1)) {
            assertThrows(InvalidArguments::class.java) {
                CredentialWireArguments.revision(mapOf("expectedRevision" to value))
            }
        }
        assertEquals(0L, CredentialWireArguments.revision(mapOf("expectedRevision" to 0)))
        assertEquals(MAX_CREDENTIAL_REVISION, CredentialWireArguments.revision(mapOf("expectedRevision" to MAX_CREDENTIAL_REVISION)))
        assertThrows(InvalidArguments::class.java) {
            CredentialWireArguments.requireKeys(mapOf("expectedRevision" to 1, "payload" to "fixture"), setOf("expectedRevision"))
        }
        assertThrows(InvalidArguments::class.java) {
            CredentialWireArguments.requireKeys(emptyMap<String, Any?>(), setOf("payload"))
        }
        assertNull(CredentialWireArguments.payload(mapOf("payload" to null), nullable = true))
        for (value in listOf(null, "", 1, "听".repeat(MAX_CREDENTIAL_PAYLOAD_BYTES / 3 + 1))) {
            assertThrows(InvalidArguments::class.java) {
                CredentialWireArguments.payload(mapOf("payload" to value), nullable = false)
            }
        }
        assertEquals("x".repeat(MAX_CREDENTIAL_PAYLOAD_BYTES), CredentialWireArguments.payload(mapOf("payload" to "x".repeat(MAX_CREDENTIAL_PAYLOAD_BYTES)), nullable = false))
    }

    private fun legacy(revision: Long, payload: String?): CredentialEnvelope {
        if (payload == null) return CredentialEnvelope(1, true, revision, 0, null, null)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        cipher.updateAAD("tuneberth.auth.v1:$revision".toByteArray(Charsets.UTF_8))
        return CredentialEnvelope(1, true, revision, 0, cipher.iv, cipher.doFinal(payload.toByteArray(Charsets.UTF_8)))
    }

    private fun assertLegacyUnchanged(db: TestDatabase, original: CredentialEnvelope) {
        assertEquals(1, db.version)
        assertEquals(listOf("auth_state"), db.tableNames())
        val actual = db.read(1)
        assertEquals(original.revision, actual.revision)
        assertEquals(original.initialized, actual.initialized)
        assertArrayEquals(original.iv, actual.iv)
        assertArrayEquals(original.ciphertext, actual.ciphertext)
    }

    private fun database(action: (TestDatabase) -> Unit) {
        DriverManager.getConnection("jdbc:sqlite::memory:").use { action(TestDatabase(it)) }
    }
}

/** Executes production migration SQL and its transaction on a real SQLite DB. */
private class TestDatabase(private val connection: Connection) : CredentialSchemaDatabase {
    var rejectSql: String? = null
    override var version: Int
        get() = connection.createStatement().use { statement ->
            statement.executeQuery("PRAGMA user_version").use { row -> check(row.next()); row.getInt(1) }
        }
        set(value) { execute("PRAGMA user_version = $value") }

    fun transaction(action: () -> Unit) {
        connection.autoCommit = false
        try {
            action()
            connection.commit()
        } catch (error: Throwable) {
            connection.rollback()
            throw error
        } finally {
            connection.autoCommit = true
        }
    }

    override fun hasUserSchema(): Boolean = tableNames().isNotEmpty()

    fun tableNames(): List<String> = connection.createStatement().use { statement ->
        statement.executeQuery("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name").use { rows ->
            buildList { while (rows.next()) add(rows.getString(1)) }
        }
    }

    override fun execute(sql: String) {
        if (sql == rejectSql) throw SQLException("fixture migration interruption")
        connection.createStatement().use { it.execute(sql) }
    }

    override fun read(version: Int): CredentialEnvelope {
        val generationColumn = if (version == 2) "authorization_generation, " else ""
        val ivIndex = if (version == 2) 6 else 5
        return connection.createStatement().use { statement ->
            statement.executeQuery("SELECT singleton, version, initialized, revision, ${generationColumn}iv, ciphertext FROM auth_state").use { row ->
                check(row.next() && row.getInt(1) == 1 && row.getInt(2) == version)
                val envelope = CredentialEnvelope(version, row.getInt(3) == 1, row.getLong(4), if (version == 2) row.getLong(5) else 0, row.getBytes(ivIndex), row.getBytes(ivIndex + 1))
                check(!row.next())
                envelope
            }
        }
    }

    override fun insert(table: String, row: CredentialEnvelope) {
        val generationColumn = if (row.version == 2) "authorization_generation, " else ""
        val generationValue = if (row.version == 2) "?, " else ""
        connection.prepareStatement("INSERT INTO $table (singleton, version, initialized, revision, ${generationColumn}iv, ciphertext) VALUES (1, ?, ?, ?, ${generationValue}?, ?)").use { statement ->
            statement.setInt(1, row.version)
            statement.setInt(2, if (row.initialized) 1 else 0)
            statement.setLong(3, row.revision)
            val ivIndex = if (row.version == 2) 5 else 4
            if (row.version == 2) statement.setLong(4, row.authorizationGeneration)
            statement.setBytes(ivIndex, row.iv)
            statement.setBytes(ivIndex + 1, row.ciphertext)
            check(statement.executeUpdate() == 1)
        }
    }

    fun legacy(row: CredentialEnvelope) {
        execute("""
            CREATE TABLE auth_state (
                singleton INTEGER NOT NULL PRIMARY KEY CHECK (singleton = 1),
                version INTEGER NOT NULL CHECK (version = 1),
                initialized INTEGER NOT NULL CHECK (initialized IN (0, 1)),
                revision INTEGER NOT NULL CHECK (revision >= 0 AND revision <= 9007199254740991),
                iv BLOB,
                ciphertext BLOB,
                CHECK ((iv IS NULL) = (ciphertext IS NULL)),
                CHECK (initialized = 1 OR (revision = 0 AND iv IS NULL)),
                CHECK (initialized = 0 OR revision > 0)
            )
        """.trimIndent())
        insert("auth_state", row)
        version = 1
    }
}

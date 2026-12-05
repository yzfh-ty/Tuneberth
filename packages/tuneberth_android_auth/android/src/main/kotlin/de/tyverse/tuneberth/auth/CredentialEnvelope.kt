package de.tyverse.tuneberth.auth

import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal const val CREDENTIAL_VERSION = 2
internal const val MAX_CREDENTIAL_REVISION = (1L shl 53) - 1
internal const val MAX_CREDENTIAL_PAYLOAD_BYTES = 64 * 1024

internal class InvalidArguments : Exception()
internal class RevisionConflict : Exception()

internal object CredentialWireArguments {
    fun requireNoArguments(raw: Any?) {
        if (raw != null) throw InvalidArguments()
    }

    fun arguments(raw: Any?): Map<*, *> = raw as? Map<*, *> ?: throw InvalidArguments()

    fun requireKeys(arguments: Map<*, *>, expected: Set<String>) {
        if (arguments.keys != expected) throw InvalidArguments()
    }

    fun payload(arguments: Map<*, *>, nullable: Boolean): String? {
        val raw = arguments["payload"]
        if (raw == null && nullable) return null
        val value = raw as? String ?: throw InvalidArguments()
        if (value.length > MAX_CREDENTIAL_PAYLOAD_BYTES) throw InvalidArguments()
        val size = value.toByteArray(Charsets.UTF_8).size
        if (size == 0 || size > MAX_CREDENTIAL_PAYLOAD_BYTES) throw InvalidArguments()
        return value
    }

    fun revision(arguments: Map<*, *>): Long {
        val value = when (val raw = arguments["expectedRevision"]) {
            is Int -> raw.toLong()
            is Long -> raw
            else -> throw InvalidArguments()
        }
        if (value !in 0..MAX_CREDENTIAL_REVISION) throw InvalidArguments()
        return value
    }
}

internal data class CredentialEnvelope(
    val version: Int,
    val initialized: Boolean,
    val revision: Long,
    val authorizationGeneration: Long,
    val iv: ByteArray?,
    val ciphertext: ByteArray?,
)

/** Crypto and version validation shared by the Android adapter and JVM tests. */
internal class CredentialEnvelopeCodec(private val key: (Boolean) -> SecretKey) {
    fun validate(row: CredentialEnvelope) {
        check(row.version == 1 || row.version == CREDENTIAL_VERSION)
        check(row.revision in 0..MAX_CREDENTIAL_REVISION)
        check((row.iv == null) == (row.ciphertext == null))
        if (row.initialized) {
            check(row.revision > 0)
        } else {
            check(row.revision == 0L && row.iv == null)
        }
        if (row.version == 1) {
            check(row.authorizationGeneration == 0L)
        } else {
            check(row.authorizationGeneration in 0..row.revision)
            check(if (row.initialized) row.authorizationGeneration > 0 else row.authorizationGeneration == 0L)
        }
        if (row.iv != null) {
            check(row.iv.size == 12)
            check(row.ciphertext!!.size in 16..(MAX_CREDENTIAL_PAYLOAD_BYTES + 16))
        }
    }

    fun decrypt(row: CredentialEnvelope): String? {
        validate(row)
        val ciphertext = row.ciphertext ?: return null
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(false), GCMParameterSpec(128, row.iv!!))
        cipher.updateAAD(aad(row.version, row.revision, row.authorizationGeneration))
        val plaintext = cipher.doFinal(ciphertext)
        check(plaintext.isNotEmpty() && plaintext.size <= MAX_CREDENTIAL_PAYLOAD_BYTES)
        return Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(plaintext))
            .toString()
    }

    fun envelope(
        initialized: Boolean,
        revision: Long,
        authorizationGeneration: Long,
        payload: String?,
    ): CredentialEnvelope {
        val empty = CredentialEnvelope(
            CREDENTIAL_VERSION,
            initialized,
            revision,
            authorizationGeneration,
            null,
            null,
        )
        validate(empty)
        if (payload == null) return empty
        check(initialized)
        val plaintext = payload.toByteArray(Charsets.UTF_8)
        check(plaintext.isNotEmpty() && plaintext.size <= MAX_CREDENTIAL_PAYLOAD_BYTES)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key(true))
        cipher.updateAAD(aad(CREDENTIAL_VERSION, revision, authorizationGeneration))
        val encrypted = empty.copy(iv = cipher.iv, ciphertext = cipher.doFinal(plaintext))
        validate(encrypted)
        return encrypted
    }

    fun next(
        current: CredentialEnvelope,
        payload: String?,
        revokeAuthorization: Boolean,
    ): CredentialEnvelope {
        validate(current)
        check(current.version == CREDENTIAL_VERSION)
        check(current.revision < MAX_CREDENTIAL_REVISION)
        if (!revokeAuthorization) check(current.initialized)
        val generation = if (revokeAuthorization) {
            check(current.authorizationGeneration < MAX_CREDENTIAL_REVISION)
            current.authorizationGeneration + 1
        } else {
            current.authorizationGeneration
        }
        return envelope(true, current.revision + 1, generation, payload)
    }

    private fun aad(version: Int, revision: Long, generation: Long): ByteArray =
        (if (version == 1) "tuneberth.auth.v1:$revision" else "tuneberth.auth.v2:$revision:$generation")
            .toByteArray(Charsets.UTF_8)
}

/** Implementations execute [CredentialSchema.upgrade] under one write transaction. */
internal interface CredentialSchemaDatabase {
    var version: Int
    fun hasUserSchema(): Boolean
    fun execute(sql: String)
    fun read(version: Int): CredentialEnvelope
    fun insert(table: String, row: CredentialEnvelope)
}

/** No partial schema/crypto migration may become visible before its commit. */
internal object CredentialSchema {
    fun upgrade(database: CredentialSchemaDatabase, codec: CredentialEnvelopeCodec) {
        when (database.version) {
            0 -> {
                check(!database.hasUserSchema())
                database.execute(createTable("auth_state"))
                database.insert("auth_state", codec.envelope(false, 0, 0, null))
                database.version = CREDENTIAL_VERSION
            }
            1 -> {
                val legacy = database.read(1)
                // Authenticate legacy ciphertext before changing any schema.
                // A missing key, corrupt GCM tag or unusable plaintext aborts
                // the enclosing transaction and preserves the old tombstone.
                val payload = codec.decrypt(legacy)
                val migrated = codec.envelope(
                    legacy.initialized,
                    legacy.revision,
                    if (legacy.initialized) 1 else 0,
                    payload,
                )
                installMigrated(database, migrated)
            }
            CREDENTIAL_VERSION -> Unit
            else -> error("Unsupported authentication storage version")
        }
        val current = database.read(CREDENTIAL_VERSION)
        codec.validate(current)
        check(current.version == CREDENTIAL_VERSION)
    }

    /** Metadata for an explicit replacement, never a source of usable tokens. */
    fun replacementObservation(
        database: CredentialSchemaDatabase,
        codec: CredentialEnvelopeCodec,
    ): CredentialEnvelope {
        check(database.version == 1 || database.version == CREDENTIAL_VERSION)
        val current = database.read(database.version)
        codec.validate(current)
        if (current.version == CREDENTIAL_VERSION) return current
        // This deterministic projection does not commit migration or discard
        // legacy ciphertext. A following CAS is the explicit revocation intent.
        return codec.envelope(
            current.initialized,
            current.revision,
            if (current.initialized) 1 else 0,
            null,
        )
    }

    /** Explicit user revocation can replace valid legacy metadata without a key. */
    fun revokeLegacy(
        database: CredentialSchemaDatabase,
        codec: CredentialEnvelopeCodec,
        expectedRevision: Long,
    ): CredentialEnvelope {
        check(database.version == 1)
        val observed = replacementObservation(database, codec)
        if (observed.revision != expectedRevision) throw RevisionConflict()
        val revoked = codec.next(observed, null, revokeAuthorization = true)
        installMigrated(database, revoked)
        val confirmed = database.read(CREDENTIAL_VERSION)
        codec.validate(confirmed)
        check(confirmed.initialized && confirmed.iv == null && confirmed.ciphertext == null)
        check(confirmed.revision == revoked.revision &&
            confirmed.authorizationGeneration == revoked.authorizationGeneration)
        return confirmed
    }

    private fun installMigrated(database: CredentialSchemaDatabase, row: CredentialEnvelope) {
        database.execute(createTable("auth_state_v2"))
        database.insert("auth_state_v2", row)
        database.execute("DROP TABLE auth_state")
        database.execute("ALTER TABLE auth_state_v2 RENAME TO auth_state")
        database.version = CREDENTIAL_VERSION
    }

    private fun createTable(table: String): String = """
        CREATE TABLE $table (
            singleton INTEGER NOT NULL PRIMARY KEY CHECK (singleton = 1),
            version INTEGER NOT NULL CHECK (version = 2),
            initialized INTEGER NOT NULL CHECK (initialized IN (0, 1)),
            revision INTEGER NOT NULL CHECK (revision >= 0 AND revision <= 9007199254740991),
            authorization_generation INTEGER NOT NULL CHECK (
                authorization_generation >= 0 AND authorization_generation <= revision
            ),
            iv BLOB,
            ciphertext BLOB,
            CHECK ((iv IS NULL) = (ciphertext IS NULL)),
            CHECK (initialized = 1 OR (revision = 0 AND authorization_generation = 0 AND iv IS NULL)),
            CHECK (initialized = 0 OR (revision > 0 AND authorization_generation > 0))
        )
    """.trimIndent()
}

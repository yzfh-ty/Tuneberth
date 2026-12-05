package de.tyverse.tuneberth.auth

import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.DatabaseErrorHandler
import android.database.sqlite.SQLiteDatabase
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

/**
 * A commit-confirmed, revision-fenced token envelope store.
 *
 * Only ciphertext is stored, in a private no-backup SQLite database. UI and
 * headless engines share the same row; compare-and-swap happens inside its write
 * transaction. Network requests, account identity and login intent remain owned
 * by Dart. No path, payload or platform exception is exposed through errors.
 */
class AndroidCredentialStorePlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "tuneberth/credentials"
    }

    private var channel: MethodChannel? = null
    private var executor: ExecutorService? = null
    private var store: CredentialStore? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val attachedStore = CredentialStore(binding.applicationContext)
        store = attachedStore
        executor = Executors.newSingleThreadExecutor { command ->
            Thread(command, "tuneberth-auth-store").apply { isDaemon = true }
        }
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        val detachedExecutor = executor
        val detachedStore = store
        executor = null
        store = null
        // Queued calls retain this exact store. Close only after their readers
        // and transactions finish; detaching another engine cannot close it.
        if (detachedExecutor != null) {
            detachedExecutor.execute {
                try {
                    detachedStore?.close()
                } catch (_: Exception) {
                    // No unhandled platform exception may expose a private path.
                }
            }
            detachedExecutor.shutdown()
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val currentExecutor = executor
        val currentStore = store
        if (currentExecutor == null || currentStore == null) {
            result.error("storage_unavailable", "Authentication storage is unavailable.", null)
            return
        }
        try {
            currentExecutor.execute {
                try {
                    val reply = when (call.method) {
                        "snapshot" -> {
                            requireNoArguments(call)
                            currentStore.snapshot(includePayload = true)
                        }
                        "revision" -> {
                            requireNoArguments(call)
                            currentStore.snapshot(includePayload = false)
                        }
                        "observeForReplacement" -> {
                            requireNoArguments(call)
                            currentStore.observeForReplacement()
                        }
                        "putIfUninitialized" -> {
                            val arguments = arguments(call)
                            requireKeys(arguments, setOf("payload"))
                            currentStore.putIfUninitialized(payload(arguments, nullable = true))
                        }
                        "write" -> {
                            val arguments = arguments(call)
                            requireKeys(arguments, setOf("payload", "expectedRevision"))
                            currentStore.write(
                                payload(arguments, nullable = false)!!,
                                revision(arguments),
                            )
                        }
                        "clear" -> {
                            val arguments = arguments(call)
                            requireKeys(arguments, setOf("expectedRevision"))
                            currentStore.clear(revision(arguments))
                        }
                        "beginReplacement" -> {
                            val arguments = arguments(call)
                            requireKeys(arguments, setOf("expectedRevision"))
                            currentStore.beginReplacement(revision(arguments))
                        }
                        else -> throw UnknownMethod()
                    }
                    mainHandler.post { result.success(reply) }
                } catch (_: InvalidArguments) {
                    mainHandler.post {
                        result.error("invalid_arguments", "Invalid authentication storage request.", null)
                    }
                } catch (_: RevisionConflict) {
                    mainHandler.post {
                        result.error("revision_conflict", "Authentication state has changed.", null)
                    }
                } catch (_: UnknownMethod) {
                    mainHandler.post { result.notImplemented() }
                } catch (_: Exception) {
                    mainHandler.post {
                        result.error("storage_unavailable", "Authentication storage is unavailable.", null)
                    }
                }
            }
        } catch (_: Exception) {
            result.error("storage_unavailable", "Authentication storage is unavailable.", null)
        }
    }

    private fun arguments(call: MethodCall): Map<*, *> =
        CredentialWireArguments.arguments(call.arguments)

    private fun requireNoArguments(call: MethodCall) {
        CredentialWireArguments.requireNoArguments(call.arguments)
    }

    private fun requireKeys(arguments: Map<*, *>, expected: Set<String>) {
        CredentialWireArguments.requireKeys(arguments, expected)
    }

    private fun payload(arguments: Map<*, *>, nullable: Boolean): String? {
        return CredentialWireArguments.payload(arguments, nullable)
    }

    private fun revision(arguments: Map<*, *>): Long {
        return CredentialWireArguments.revision(arguments)
    }
}

private class UnknownMethod : Exception()

private class CredentialStore(context: Context) {
    companion object {
        const val MAX_PAYLOAD_BYTES = MAX_CREDENTIAL_PAYLOAD_BYTES
        const val MAX_REVISION = MAX_CREDENTIAL_REVISION
        private const val VERSION = CREDENTIAL_VERSION
    }

    private val context = context.applicationContext
    private val keyAlias = "${this.context.packageName}.auth.tokens.v1"
    private val codec = CredentialEnvelopeCodec(::encryptionKey)
    private var openedDatabase: SQLiteDatabase? = null
    private var poisoned = false

    fun close() {
        try {
            openedDatabase?.close()
        } finally {
            openedDatabase = null
        }
    }

    fun snapshot(includePayload: Boolean): Map<String, Any?> {
        val row = readRow(database())
        return snapshot(row, includePayload)
    }

    fun observeForReplacement(): Map<String, Any?> {
        if (poisoned) {
            // Only a new explicit sign-in/sign-out intent can recover a failed
            // connection. Reopen and validate durable state before observing a
            // fresh CAS revision; never retry an ambiguous write or erase a
            // corrupt file. Ordinary refresh/write retains its old revision.
            val previous = openedDatabase
            previous?.close()
            openedDatabase = null
            poisoned = false
        }
        return transaction(allowLegacyMetadata = true) { database ->
            snapshot(
                CredentialSchema.replacementObservation(schemaDatabase(database), codec),
                includePayload = false,
            )
        }
    }

    fun putIfUninitialized(payload: String?): Map<String, Any?> = transaction { database ->
        val current = readRow(database)
        if (current.initialized) {
            // A tombstone is initialized too. Legacy secure-storage bytes can
            // never revive an account after this store has acknowledged logout.
            snapshot(current, includePayload = true)
        } else {
            replace(database, current, payload, revokeAuthorization = true)
        }
    }

    fun write(payload: String, expectedRevision: Long): Map<String, Any?> =
        transaction { database ->
            val current = readRow(database)
            if (current.revision != expectedRevision) throw RevisionConflict()
            // A refresh cannot manufacture a first authorization. Explicit
            // login first commits beginReplacement, even from a virgin store.
            if (!current.initialized) throw InvalidArguments()
            replace(database, current, payload, revokeAuthorization = false)
        }

    fun clear(expectedRevision: Long): Map<String, Any?> =
        transaction(allowLegacyMetadata = true) { database -> revoke(database, expectedRevision) }

    fun beginReplacement(expectedRevision: Long): Map<String, Any?> =
        transaction(allowLegacyMetadata = true) { database ->
            // This durable tombstone revokes the old generation before Dart
            // starts the new login's network exchange or token import.
            revoke(database, expectedRevision)
        }

    private fun revoke(database: SQLiteDatabase, expectedRevision: Long): Map<String, Any?> {
        if (database.version == 1) {
            return snapshot(
                CredentialSchema.revokeLegacy(schemaDatabase(database), codec, expectedRevision),
                includePayload = true,
            )
        }
        val current = readRow(database)
        // A late logout from another engine must not revoke a newer login.
        if (current.revision != expectedRevision) throw RevisionConflict()
        return replace(database, current, payload = null, revokeAuthorization = true)
    }

    private fun database(allowLegacyMetadata: Boolean = false): SQLiteDatabase {
        if (poisoned) throw IllegalStateException()
        openedDatabase?.let { existing ->
            // An explicit metadata observation may intentionally leave v1
            // ciphertext intact. Ordinary reads/refresh/migration must still
            // perform the authenticated, lossless upgrade before using it.
            if (existing.version == 1 && !allowLegacyMetadata) {
                try {
                    prepareSchema(existing, allowLegacyMetadata = false)
                } catch (error: Exception) {
                    poisoned = true
                    openedDatabase = null
                    existing.close()
                    throw error
                }
            }
            return existing
        }
        val file = File(context.noBackupFilesDir, "tuneberth-auth-v1.sqlite")
        val database = SQLiteDatabase.openDatabase(
            file.path,
            null,
            SQLiteDatabase.CREATE_IF_NECESSARY or SQLiteDatabase.NO_LOCALIZED_COLLATORS,
            DatabaseErrorHandler {
                // The platform default deletes corrupt databases. Losing this
                // row could erase a tombstone and re-enable legacy migration.
                poisoned = true
                throw IllegalStateException()
            },
        )
        try {
            database.rawQuery("PRAGMA journal_mode=DELETE", null).use { cursor ->
                if (!cursor.moveToFirst() || cursor.getString(0) != "delete") {
                    throw IllegalStateException()
                }
            }
            database.execSQL("PRAGMA synchronous=FULL")
            database.rawQuery("PRAGMA synchronous", null).use { cursor ->
                if (!cursor.moveToFirst() || cursor.getInt(0) != 2) {
                    throw IllegalStateException()
                }
            }
            prepareSchema(database, allowLegacyMetadata)
            openedDatabase = database
            return database
        } catch (error: Exception) {
            poisoned = true
            database.close()
            throw error
        }
    }

    private fun prepareSchema(database: SQLiteDatabase, allowLegacyMetadata: Boolean) {
        // Read the version after obtaining the writer lock. A second engine
        // opening concurrently sees the first engine's committed schema.
        database.beginTransaction()
        try {
            if (allowLegacyMetadata && database.version == 1) {
                codec.validate(readRow(database, 1))
            } else {
                CredentialSchema.upgrade(schemaDatabase(database), codec)
            }
            database.setTransactionSuccessful()
        } finally {
            database.endTransaction()
        }
    }

    private fun schemaDatabase(database: SQLiteDatabase) = object : CredentialSchemaDatabase {
        override var version: Int
            get() = database.version
            set(value) { database.version = value }

        override fun hasUserSchema(): Boolean = database.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' LIMIT 1",
            null,
        ).use { cursor -> cursor.moveToFirst() }

        override fun execute(sql: String) = database.execSQL(sql)

        override fun read(version: Int): CredentialEnvelope = readRow(database, version)

        override fun insert(table: String, row: CredentialEnvelope) {
            check(table == "auth_state" || table == "auth_state_v2")
            database.insertOrThrow(table, null, values(row))
        }
    }

    private fun readRow(database: SQLiteDatabase, version: Int = VERSION): CredentialEnvelope {
        check(version == 1 || version == VERSION)
        val generationColumn = if (version == VERSION) "authorization_generation, " else ""
        val ivIndex = if (version == VERSION) 5 else 4
        val ciphertextIndex = ivIndex + 1
        database.rawQuery(
            "SELECT singleton, version, initialized, revision, ${generationColumn}iv, ciphertext FROM auth_state",
            null,
        ).use { cursor ->
            if (!cursor.moveToFirst() ||
                (0 until ivIndex).any { cursor.getType(it) != Cursor.FIELD_TYPE_INTEGER } ||
                (ivIndex..ciphertextIndex).any {
                    !cursor.isNull(it) && cursor.getType(it) != Cursor.FIELD_TYPE_BLOB
                }
            ) {
                throw IllegalStateException()
            }
            if (cursor.getLong(0) != 1L || cursor.getLong(1) != version.toLong()) {
                throw IllegalStateException()
            }
            val initialized = cursor.getLong(2)
            if (initialized !in 0L..1L) throw IllegalStateException()
            val row = CredentialEnvelope(
                version = version,
                initialized = initialized == 1L,
                revision = cursor.getLong(3),
                authorizationGeneration = if (version == VERSION) cursor.getLong(4) else 0,
                iv = if (cursor.isNull(ivIndex)) null else cursor.getBlob(ivIndex),
                ciphertext = if (cursor.isNull(ciphertextIndex)) null else cursor.getBlob(ciphertextIndex),
            )
            codec.validate(row)
            if (cursor.moveToNext()) throw IllegalStateException()
            return row
        }
    }

    private fun snapshot(row: CredentialEnvelope, includePayload: Boolean): Map<String, Any?> {
        val result = linkedMapOf<String, Any?>(
            "version" to VERSION,
            "initialized" to row.initialized,
            "revision" to row.revision,
            "authorizationGeneration" to row.authorizationGeneration,
        )
        if (includePayload) result["payload"] = codec.decrypt(row)
        return result
    }

    private fun replace(
        database: SQLiteDatabase,
        current: CredentialEnvelope,
        payload: String?,
        revokeAuthorization: Boolean,
    ): Map<String, Any?> {
        val next = codec.next(current, payload, revokeAuthorization)
        val changed = database.update(
            "auth_state",
            values(next),
            "singleton = 1 AND revision = ?",
            arrayOf(current.revision.toString()),
        )
        if (changed != 1) throw RevisionConflict()
        // Returned only after transaction.endTransaction acknowledges commit.
        return linkedMapOf(
            "version" to VERSION,
            "initialized" to true,
            "revision" to next.revision,
            "authorizationGeneration" to next.authorizationGeneration,
            "payload" to payload,
        )
    }

    private fun values(row: CredentialEnvelope): ContentValues = ContentValues().apply {
        put("singleton", 1)
        put("version", row.version)
        put("initialized", if (row.initialized) 1 else 0)
        put("revision", row.revision)
        put("authorization_generation", row.authorizationGeneration)
        if (row.iv == null) {
            putNull("iv")
            putNull("ciphertext")
        } else {
            put("iv", row.iv)
            put("ciphertext", row.ciphertext)
        }
    }

    private fun <T> transaction(
        allowLegacyMetadata: Boolean = false,
        action: (SQLiteDatabase) -> T,
    ): T {
        val database = database(allowLegacyMetadata)
        database.beginTransaction()
        try {
            val result = action(database)
            database.setTransactionSuccessful()
            return result
        } finally {
            try {
                database.endTransaction()
            } catch (error: Exception) {
                // A failed/ambiguous commit must not be followed by a misleading
                // in-memory success on this connection. A new engine can reopen.
                poisoned = true
                throw error
            }
        }
    }

    private fun encryptionKey(create: Boolean): SecretKey {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = keyStore.getKey(keyAlias, null)
        if (existing != null) return existing as? SecretKey ?: throw IllegalStateException()
        if (!create) throw IllegalStateException()
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        generator.init(
            KeyGenParameterSpec.Builder(
                keyAlias,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true)
                .setUserAuthenticationRequired(false)
                .build(),
        )
        return generator.generateKey()
    }
}

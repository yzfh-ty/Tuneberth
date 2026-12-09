package de.tyverse.tuneberth.saf

import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

internal class AndroidSafMediaStoreController(private val context: Context) {
    companion object {
        // A detached messenger does not make failed provider closes disappear.
        private val detachedScopes = ConcurrentHashMap.newKeySet<SafStorageResourceScope>()
    }
    private val main = Handler(Looper.getMainLooper())
    private val workers = ThreadPoolExecutor(2, 2, 0L, TimeUnit.MILLISECONDS, ArrayBlockingQueue<Runnable>(16))
    private val cancellers = ThreadPoolExecutor(2, 2, 0L, TimeUnit.MILLISECONDS, ArrayBlockingQueue<Runnable>(16))
    private val signals = ThreadPoolExecutor(2, 2, 0L, TimeUnit.MILLISECONDS, ArrayBlockingQueue<Runnable>(16))
    private val authority = SafMediaStoreAuthority(File(context.filesDir, "tuneberth-saf-media"))
    private val core = SafMediaStoreCore(AndroidSafMediaStoreProvider(context), authority, File(context.filesDir, "offline_audio"))
    private val operations = ConcurrentHashMap<String, Operation>()
    private val attached = AtomicBoolean(true)

    private class Operation(val result: MethodChannel.Result) {
        val scope = SafStorageResourceScope()
        val cancellations = mutableListOf<MethodChannel.Result>()
        val replyGate = SafStorageReplyGate()
        var workerFinished = false
        var cancelling = false
        var cancellationTasks = 0
        var response: Any? = null
        var error: String? = null
    }

    private fun id(value: Any?): String = (value as? String)?.takeIf { Regex("^[a-f0-9]{32}$").matches(it) }
        ?: throw SafStorageFailure("INVALID_ARGUMENT")

    private fun text(value: Any?, max: Int = 16384): String = (value as? String)?.takeIf {
        it.isNotEmpty() && it.length <= max && !it.contains('\u0000')
    } ?: throw SafStorageFailure("INVALID_ARGUMENT")

    private fun number(value: Any?): Long {
        val result = when (value) { is Int -> value.toLong(); is Long -> value; else -> -1 }
        if (result !in 0..SafMediaStoreCore.MAX_BYTES) throw SafStorageFailure("INVALID_ARGUMENT")
        return result
    }

    private fun objectMap(value: Any?, keys: Set<String>): Map<*, *> {
        if (value !is Map<*, *> || value.keys.toSet() != keys || value["version"] != 1) throw SafStorageFailure("INVALID_ARGUMENT")
        return value
    }

    private fun store(value: Any?): SafNativeStore {
        val data = objectMap(value, setOf("version", "treeUri", "rootUri", "markerUri", "storeId", "grantPersistedAtMillis"))
        return SafNativeStore(text(data["treeUri"]), text(data["rootUri"]), text(data["markerUri"]),
            id(data["storeId"]), number(data["grantPersistedAtMillis"]))
    }

    private fun document(value: Any?): SafNativeDocument {
        val data = objectMap(value, setOf("version", "documentUri", "documentId", "creationId", "storeId", "ownershipProof"))
        return SafNativeDocument(text(data["documentUri"]), text(data["documentId"], 8192), id(data["creationId"]),
            id(data["storeId"]), text(data["ownershipProof"], 4096))
    }

    fun handle(call: MethodCall, result: MethodChannel.Result): Boolean {
        if (call.method == "cancelMediaOperation") {
            try { cancel(id(call.argument<Any>("operationId")), result) }
            catch (failure: Exception) { result.error(code(failure), "SAF storage cancellation could not be confirmed", null) }
            return true
        }
        val methods = setOf("prepareMediaStore", "recoverMediaStore", "createMediaDocument", "copyMediaDocument",
            "copyMediaDocumentToPrivate", "verifyMediaDocument", "deleteMediaDocument", "releaseMediaStore")
        if (call.method !in methods) return false
        try {
            val operationId = id(call.argument<Any>("operationId"))
            val action: (SafStorageResourceScope) -> Any? = when (call.method) {
                "prepareMediaStore" -> {
                    val tree = text(call.argument<Any>("treeUri")); val storeId = id(call.argument<Any>("storeId"))
                    val time = number(call.argument<Any>("grantPersistedAtMillis"))
                    ({ scope: SafStorageResourceScope -> core.prepare(tree, storeId, time, scope).wire() })
                }
                "recoverMediaStore" -> {
                    val store = store(call.argument<Any>("store"))
                    ({ scope: SafStorageResourceScope -> core.recover(store, scope).wire() })
                }
                "createMediaDocument" -> {
                    val store = store(call.argument<Any>("store")); val creation = id(call.argument<Any>("creationId"))
                    val name = text(call.argument<Any>("displayName"), 255); val mime = text(call.argument<Any>("mimeType"), 128)
                    ({ scope: SafStorageResourceScope -> core.create(store, creation, name, mime, scope).wire() })
                }
                "copyMediaDocument", "copyMediaDocumentToPrivate", "verifyMediaDocument" -> {
                    val store = store(call.argument<Any>("store")); val document = document(call.argument<Any>("document"))
                    val sha1 = text(call.argument<Any>("expectedSha1"), 40); val bytes = number(call.argument<Any>("expectedBytes"))
                    val path = if (call.method == "copyMediaDocument") File(text(call.argument<Any>("privateSourcePath")))
                        else if (call.method == "copyMediaDocumentToPrivate") File(text(call.argument<Any>("privateTargetPath"))) else null
                    ({ scope: SafStorageResourceScope -> when (call.method) {
                        "copyMediaDocument" -> core.copy(store, document, path!!, sha1, bytes, scope)
                        "copyMediaDocumentToPrivate" -> core.exportPrivate(store, document, path!!, sha1, bytes, scope)
                        else -> core.verify(store, document, sha1, bytes, scope)
                    } })
                }
                "deleteMediaDocument" -> {
                    val store = store(call.argument<Any>("store")); val document = document(call.argument<Any>("document"))
                    ({ scope: SafStorageResourceScope -> core.delete(store, document, scope); null })
                }
                else -> {
                    val store = store(call.argument<Any>("store"))
                    ({ scope: SafStorageResourceScope -> core.release(store, scope); null })
                }
            }
            start(operationId, result, action)
        } catch (failure: Exception) {
            result.error(code(failure), "SAF media storage operation is unavailable", null)
        }
        return true
    }

    private fun code(error: Exception): String = when (error) {
        is SafStorageFailure -> error.code
        is SafDocumentAccessRegistry.Busy -> "DOCUMENT_BUSY"
        is SecurityException -> "GRANT_DENIED"
        is java.io.FileNotFoundException -> "SOURCE_UNAVAILABLE"
        else -> "STORE_IO_FAILED"
    }

    private fun start(id: String, result: MethodChannel.Result, action: (SafStorageResourceScope) -> Any?) {
        if (!attached.get()) throw SafStorageFailure("ENGINE_DETACHED")
        val operation = Operation(result)
        if (operations.putIfAbsent(id, operation) != null) throw SafStorageFailure("OPERATION_BUSY")
        try {
            workers.execute {
                var response: Any? = null
                var error: String? = null
                try { operation.scope.check(); response = action(operation.scope) }
                catch (failure: Exception) { error = code(failure) }
                finally {
                    try { operation.scope.closeRemaining() }
                    catch (failure: Exception) { error = code(failure) }
                    main.post {
                        operation.response = response
                        operation.error = error
                        operation.workerFinished = true
                        finish(id, operation)
                    }
                }
            }
        } catch (failure: Exception) {
            operations.remove(id, operation)
            throw SafStorageFailure("STORE_BUSY")
        }
    }

    private fun finish(id: String, operation: Operation) {
        if (!operation.workerFinished || operation.cancelling) return
        if (!operation.scope.hasOpenResources) {
            operations.remove(id, operation)
            detachedScopes.remove(operation.scope)
        }
        if (attached.get()) {
            val error = operation.error
            operation.replyGate.replyOnce {
                if (error == null && !operation.scope.hasOpenResources) operation.result.success(operation.response)
                else operation.result.error(error ?: "STORE_CLOSE_FAILED", "SAF media operation did not complete", null)
            }
            val cancellations = operation.cancellations.toList()
            operation.cancellations.clear()
            cancellations.forEach {
                if (operation.scope.hasOpenResources) it.error("STORE_CLOSE_FAILED", "SAF provider resources are still owned", null)
                else it.success(null)
            }
        }
    }

    private fun cancel(id: String, result: MethodChannel.Result?) {
        val operation = operations[id]
        if (operation == null) { result?.success(null); return }
        result?.let(operation.cancellations::add)
        if (operation.cancelling) return
        operation.cancelling = true
        operation.cancellationTasks = 2
        fun submit(executor: ThreadPoolExecutor, action: () -> Unit) {
            try {
                executor.execute {
                    try { action() } catch (_: Exception) { }
                    main.post {
                        operation.cancellationTasks--
                        operation.cancelling = operation.cancellationTasks > 0
                        finish(id, operation)
                    }
                }
            } catch (_: Exception) {
                operation.cancellationTasks--
                operation.cancelling = operation.cancellationTasks > 0
                val pending = operation.cancellations.toList()
                operation.cancellations.clear()
                pending.forEach { it.error("STORE_BUSY", "SAF cancellation lane is unavailable", null) }
            }
        }
        submit(cancellers, operation.scope::cancel)
        submit(signals, operation.scope::cancelSignals)
    }

    fun retainsGrant(treeUri: String): Boolean = authority.retainsGrant(treeUri)
    fun managedRootKeys(): Set<SafDocumentKey> = authority.managedRootKeys(AndroidSafMediaStoreProvider(context)::key)

    fun confirmWritableTree(operationId: String, treeUri: String, flags: Int, result: MethodChannel.Result) {
        try {
            start(id(operationId), result) { scope ->
                val modes = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                if (flags and modes != modes || flags and Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION == 0) {
                    throw SafStorageFailure("GRANT_DENIED")
                }
                val provider = AndroidSafMediaStoreProvider(context)
                val uri = android.net.Uri.parse(treeUri)
                context.contentResolver.takePersistableUriPermission(uri, modes)
                scope.check()
                val grant = provider.grant(treeUri)
                if (!grant.readable || !grant.writable || grant.persistedAtMillis < 0) throw SafStorageFailure("GRANT_DENIED")
                val root = provider.treeRoot(treeUri, scope)
                if (!root.directory) throw SafStorageFailure("INVALID_STORE")
                provider.children(root.uri, scope)
                scope.check()
                mapOf("treeUri" to treeUri, "name" to root.name.ifEmpty { "离线音频目录" },
                    "persistedAtMillis" to grant.persistedAtMillis, "readable" to true, "writable" to true)
            }
        } catch (failure: Exception) { result.error(code(failure), "Writable SAF folder could not be confirmed", null) }
    }

    fun detach() {
        attached.set(false)
        operations.values.forEach { detachedScopes.add(it.scope) }
        operations.keys.toList().forEach { cancel(it, null) }
        workers.shutdown()
        cancellers.shutdown()
        signals.shutdown()
    }
}

package de.tyverse.tuneberth.saf

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.OperationCanceledException
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.OpenableColumns
import android.system.Os
import android.system.OsConstants
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.security.MessageDigest
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** Owns SAF grants, bounded metadata reads, and borrowed mpv fd:// leases.
 *
 * Audio bytes are streamed, never copied into the application cache. An engine
 * detach closes all outstanding descriptors; an Activity detach does not.
 */
class AndroidSafLibraryPlugin : FlutterPlugin, ActivityAware,
    MethodChannel.MethodCallHandler, PluginRegistry.ActivityResultListener {
    companion object {
        private val detachedPlaybackLeases = ConcurrentHashMap<String, SafPlaybackLease<ParcelFileDescriptor>>()
        private val detachedVerificationReads = ConcurrentHashMap.newKeySet<DocumentVerification>()
        private const val CHANNEL = "de.tyverse.tuneberth/android_saf_library"
        private const val PICK_TREE = 0x7453
        private const val PICK_BACKUP = 0x7454
        private const val MAX_COVER = 4 * 1024 * 1024
        private const val MAX_LRC = 512 * 1024
        private const val MAX_RANGE = 8 * 1024 * 1024
        private const val MAX_DOCUMENTS = 100_000
        private const val MAX_TRACKS = 50_000
        private const val MAX_DEPTH = 128
        private val AUDIO_EXTENSIONS = setOf(
            "mp3", "flac", "wav", "m4a", "aac", "ogg", "opus", "wma",
            "alac", "ape", "aiff", "aif", "wv", "dsf", "dff", "mp4a",
        )
        private val PROJECTION = arrayOf(
            Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE,
            Document.COLUMN_LAST_MODIFIED, Document.COLUMN_FLAGS,
        )
    }

    private lateinit var context: Context
    private lateinit var channel: MethodChannel
    private var activityBinding: ActivityPluginBinding? = null
    private var picker: MethodChannel.Result? = null
    private var backupImport: BackupImport? = null
    private val main = Handler(Looper.getMainLooper())
    private val workers = Executors.newFixedThreadPool(2)
    private val rangeWorkers = Executors.newFixedThreadPool(2)
    private val backupWorker = Executors.newSingleThreadExecutor()
    private val verificationWorkers = ThreadPoolExecutor(2, 2, 0L, TimeUnit.MILLISECONDS, ArrayBlockingQueue<Runnable>(8))
    private val verificationCancellers = ThreadPoolExecutor(2, 2, 0L, TimeUnit.MILLISECONDS, ArrayBlockingQueue<Runnable>(8))
    private val verificationSignals = ThreadPoolExecutor(2, 2, 0L, TimeUnit.MILLISECONDS, ArrayBlockingQueue<Runnable>(8))
    // Long scans/providers must not hold up media acquisition or FD cleanup.
    private val playbackWorkers = Executors.newFixedThreadPool(2)
    private val scans = ConcurrentHashMap<String, Scan>()
    private val ranges = ConcurrentHashMap<String, RangeRead>()
    private val documentReads = ConcurrentHashMap.newKeySet<Scan>()
    private val verifications = ConcurrentHashMap<String, DocumentVerification>()
    private val leases = ConcurrentHashMap<String, SafPlaybackLease<ParcelFileDescriptor>>()
    private val mediaStore = AndroidSafMediaStorePlugin()
    private val attached = AtomicBoolean(false)

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        mediaStore.onAttachedToEngine(binding)
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
        attached.set(true)
        playbackWorkers.execute {
            detachedPlaybackLeases.forEach { (id, lease) ->
                try { lease.close(); detachedPlaybackLeases.remove(id, lease) } catch (_: Exception) { }
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        attached.set(false)
        mediaStore.onDetachedFromEngine(binding)
        channel.setMethodCallHandler(null)
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        picker?.error("ENGINE_DETACHED", "The Flutter engine was detached", null)
        picker = null
        cancelBackupImport("ENGINE_DETACHED")
        scans.values.forEach { it.cancel() }
        scans.clear()
        ranges.values.forEach { it.cancel() }
        ranges.clear()
        documentReads.forEach { it.cancel() }
        documentReads.clear()
        verifications.values.forEach {
            detachedVerificationReads.add(it)
            requestVerificationCancellation(it)
        }
        synchronized(leases) {
            leases.forEach { (id, lease) ->
                detachedPlaybackLeases[id] = lease
                try { lease.close(); leases.remove(id, lease); detachedPlaybackLeases.remove(id, lease) }
                catch (_: Exception) { /* Retain the descriptor and registry permit for a later retry. */ }
            }
        }
        workers.shutdownNow()
        rangeWorkers.shutdownNow()
        backupWorker.shutdownNow()
        verificationWorkers.shutdownNow()
        // Removed queued readers never owned a provider resource. A racing
        // starter sees its cancelled flag before it may query/open anything.
        verifications.values.filter { !it.started.get() }.forEach {
            finishVerification(it, error = SafFailure("ENGINE_DETACHED", "Document verification detached"))
        }
        verificationCancellers.shutdown()
        verificationSignals.shutdown()
        // No timeout converts a blocked provider into a closed reader. Replies
        // remain behind the real completion gate. If the engine discards its
        // messenger/reply during detach, delivery to Dart cannot be guaranteed;
        // callers must not infer a drain ACK from that transport disappearing.
        playbackWorkers.shutdownNow()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        mediaStore.onAttachedToActivity(binding)
        binding.addActivityResultListener(this)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivityForConfigChanges() {
        mediaStore.onDetachedFromActivityForConfigChanges()
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
    }

    override fun onDetachedFromActivity() {
        mediaStore.onDetachedFromActivity()
        onDetachedFromActivityForConfigChanges()
        picker?.error("ACTIVITY_DETACHED", "The folder picker Activity was detached", null)
        picker = null
        cancelBackupImport("ACTIVITY_DETACHED")
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "pickTree" -> pickTree(call, result)
                "pickBackupArchive" -> pickBackupArchive(call, result)
                "persistedTrees" -> background(result) { persistedTrees() }
                "releaseGrant" -> {
                    val uri = treeUri(requiredString(call, "treeUri"))
                    background(result, executor = playbackWorkers) { releaseGrant(uri); null }
                }
                "scanTree" -> startScan(call, result)
                "cancelScan" -> {
                    val id = requiredString(call, "scanId")
                    val scan = scans[id]
                    val related = ranges.values.filter { it.scanId == id }
                    scan?.cancel()
                    related.forEach { it.cancel() }
                    result.success(scan != null || related.isNotEmpty())
                }
                "readDocumentRange" -> startRangeRead(call, result)
                "verifyDocumentContent" -> startDocumentVerification(call, result)
                "cancelDocumentVerification" -> {
                    val read = verifications[requiredString(call, "verificationId")]
                    if (read == null) result.success(false)
                    else {
                        // ACK only after the worker has left its resource-owning
                        // scopes; sending CancellationSignal is not completion.
                        read.cancellationResults.add(result)
                        requestVerificationCancellation(read)
                    }
                }
                "cancelReadDocumentRange" -> {
                    val read = ranges[requiredString(call, "rangeId")]
                    read?.cancel()
                    result.success(read != null)
                }
                "openPlayback" -> {
                    val uri = contentPlaybackUri(requiredString(call, "documentUri"))
                    background(result, executor = playbackWorkers) { openPlayback(uri) }
                }
                "readDocument" -> {
                    val uri = localAudioUri(requiredString(call, "documentUri"))
                    val read = Scan(uri)
                    documentReads.add(read)
                    background(result, scan = read) {
                        try { readSingleDocument(uri, read) }
                        finally { documentReads.remove(read) }
                    }
                }
                "releasePlayback" -> {
                    val id = requiredString(call, "leaseId")
                    background(result, executor = playbackWorkers) {
                        val lease = leases[id]
                        if (lease != null) { lease.close(); leases.remove(id, lease) }
                        null
                    }
                }
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            fail(result, error)
        }
    }

    private fun pickTree(call: MethodCall, result: MethodChannel.Result) {
        val activity = activityBinding?.activity
            ?: throw SafFailure("NO_ACTIVITY", "A foreground Activity is required to choose a folder")
        if (picker != null || backupImport != null) throw SafFailure("PICKER_BUSY", "A document picker is already open")
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                Intent.FLAG_GRANT_PREFIX_URI_PERMISSION,
        )
        val initialUri = call.argument<String>("initialUri")
        if (Build.VERSION.SDK_INT >= 26 && !initialUri.isNullOrBlank()) {
            intent.putExtra(DocumentsContract.EXTRA_INITIAL_URI, treeUri(initialUri))
        }
        picker = result
        try {
            activity.startActivityForResult(intent, PICK_TREE)
        } catch (error: Exception) {
            picker = null
            throw error
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == PICK_BACKUP) return onBackupImportResult(resultCode, data)
        if (requestCode != PICK_TREE) return false
        val result = picker ?: return true
        picker = null
        if (resultCode != Activity.RESULT_OK) {
            result.success(null)
            return true
        }
        background(result) {
            val uri = data?.data?.let { treeUri(it.toString()) }
                ?: throw SafFailure("INVALID_TREE", "The provider returned no tree URI")
            if (((data?.flags ?: 0) and Intent.FLAG_GRANT_READ_URI_PERMISSION) == 0) {
                throw SafFailure("GRANT_DENIED", "The provider did not grant read access")
            }
            context.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
            // Never report success just because takePersistableUriPermission did not throw.
            verifyTree(uri)
        }
        return true
    }

    private fun pickBackupArchive(call: MethodCall, result: MethodChannel.Result) {
        val activity = activityBinding?.activity
            ?: throw SafFailure("NO_ACTIVITY", "A foreground Activity is required to choose a backup")
        if (picker != null || backupImport != null) {
            throw SafFailure("PICKER_BUSY", "A document picker is already open")
        }
        val limit = nonNegativeLong(call, "maxBytes")
        if (limit !in 1..BoundedBackupArchiveReader.MAX_ARCHIVE_BYTES.toLong()) {
            throw SafFailure("INVALID_ARGUMENT", "The backup size limit is invalid")
        }
        val request = BackupImport(result, limit.toInt())
        backupImport = request
        // Backups need only this transient read. Never persist a directory or
        // document grant, and never copy the provider's entire file to cache.
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            activity.startActivityForResult(intent, PICK_BACKUP)
        } catch (error: Exception) {
            backupImport = null
            throw SafFailure("READ_FAILED", "The backup picker could not be opened")
        }
    }

    private fun onBackupImportResult(resultCode: Int, data: Intent?): Boolean {
        val request = backupImport ?: return true
        if (request.reading) return true
        if (resultCode != Activity.RESULT_OK) {
            backupImport = null
            request.result.success(null)
            return true
        }
        try {
            val uri = data?.data ?: throw SafFailure("INVALID_DOCUMENT", "No backup was selected")
            if (uri.scheme != "content" || uri.authority.isNullOrBlank() ||
                uri.path.isNullOrBlank() || uri.userInfo != null || uri.fragment != null ||
                (((data?.flags ?: 0) and Intent.FLAG_GRANT_READ_URI_PERMISSION) == 0)) {
                throw SafFailure("GRANT_DENIED", "The selected backup is not readable")
            }
            request.reading = true
            backupWorker.execute {
                try {
                    val bytes = withStream(uri, request) { stream ->
                        BoundedBackupArchiveReader.read(stream, request.limit, request::check)
                    }
                    main.post {
                        if (backupImport === request) {
                            backupImport = null
                            if (attached.get()) request.result.success(bytes)
                        }
                    }
                } catch (error: Exception) {
                    main.post { finishBackupImportFailure(request, error) }
                }
            }
        } catch (error: Exception) {
            finishBackupImportFailure(request, error)
        }
        return true
    }

    private fun finishBackupImportFailure(request: BackupImport, error: Exception) {
        if (backupImport !== request) return
        backupImport = null
        request.cancel()
        if (attached.get()) {
            val code = if (error is BackupArchiveTooLargeException) "BACKUP_TOO_LARGE" else "READ_FAILED"
            request.result.error(code, "The selected backup could not be read", null)
        }
    }

    private fun cancelBackupImport(code: String) {
        val request = backupImport ?: return
        backupImport = null
        request.cancel()
        request.result.error(code, "The backup import was detached", null)
    }

    private fun persistedTrees(): List<Map<String, Any?>> = context.contentResolver
        .persistedUriPermissions.filter { it.isReadPermission && DocumentsContract.isTreeUri(it.uri) }
        .map { permission ->
            try {
                verifyTree(permission.uri)
            } catch (error: Exception) {
                mapOf(
                    "uri" to permission.uri.toString(), "name" to "", "readable" to false,
                    "persistedAtMillis" to permission.persistedTime,
                    "errorCode" to failureCode(error), "errorMessage" to error.message,
                )
            }
        }

    private fun verifyTree(uri: Uri, scan: Scan? = null): Map<String, Any?> {
        val permission = context.contentResolver.persistedUriPermissions.firstOrNull {
            it.uri == uri && it.isReadPermission
        } ?: throw SafFailure("GRANT_DENIED", "No persisted read grant for $uri")
        val root = queryDocument(uri, DocumentsContract.getTreeDocumentId(uri), scan)
        if (!root.isDirectory) throw SafFailure("INVALID_TREE", "The selected document is not a directory")
        // Query the provider as well: grants may survive an unmounted/deleted root.
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(uri, root.id)
        query(childrenUri, scan).use { cursor ->
            cursor.moveToFirst()
            checkComplete(cursor)
        }
        return mapOf(
            "uri" to uri.toString(), "name" to root.name, "readable" to true,
            "persistedAtMillis" to permission.persistedTime,
        )
    }

    private fun releaseGrant(uri: Uri) {
        // Removing an ordinary library source cannot revoke an active offline store.
        if (mediaStore.retainsGrant(uri.toString())) return
        scans.values.filter { it.tree == uri }.forEach { it.cancel() }
        val treeId = DocumentsContract.getTreeDocumentId(uri)
        ranges.values.filter {
            it.uri.authority == uri.authority && DocumentsContract.isTreeUri(it.uri) &&
                DocumentsContract.getTreeDocumentId(it.uri) == treeId
        }.forEach { it.cancel() }
        val permission = context.contentResolver.persistedUriPermissions.firstOrNull { it.uri == uri }
            ?: return
        var modes = 0
        if (permission.isReadPermission) modes = modes or Intent.FLAG_GRANT_READ_URI_PERMISSION
        if (permission.isWritePermission) modes = modes or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        if (modes != 0) context.contentResolver.releasePersistableUriPermission(uri, modes)
    }

    private fun startScan(call: MethodCall, result: MethodChannel.Result) {
        val scanId = requiredString(call, "scanId")
        val tree = treeUri(requiredString(call, "treeUri"))
        val scan = Scan(tree)
        if (scans.putIfAbsent(scanId, scan) != null) {
            throw SafFailure("SCAN_BUSY", "This scan ID is already active")
        }
        val previous = (call.argument<List<*>>("previous") ?: emptyList<Any>())
            .mapNotNull { it as? Map<*, *> }.associateBy { it["uri"] as? String ?: "" }
        background(result, scan) {
            try {
                enumerate(scanId, scan, previous)
            } finally {
                scans.remove(scanId, scan)
            }
        }
    }

    private fun startRangeRead(call: MethodCall, result: MethodChannel.Result) {
        val id = requiredString(call, "rangeId")
        val uri = documentUri(requiredString(call, "documentUri"))
        val offset = nonNegativeLong(call, "offset")
        val length = nonNegativeLong(call, "length")
        if (length > MAX_RANGE || offset > Long.MAX_VALUE - length) {
            throw SafFailure("INVALID_ARGUMENT", "A range must be <= $MAX_RANGE bytes without offset overflow")
        }
        val expectedSize = if (call.hasArgument("expectedSize")) nonNegativeLong(call, "expectedSize") else null
        val expectedModified = if (call.hasArgument("expectedModifiedMillis")) nonNegativeLong(call, "expectedModifiedMillis") else null
        val read = RangeRead(uri, call.argument<String>("scanId"))
        if (ranges.putIfAbsent(id, read) != null) {
            throw SafFailure("RANGE_BUSY", "This range ID is already active")
        }
        background(result, read, rangeWorkers) {
            try {
                readRange(uri, offset, length.toInt(), expectedSize, expectedModified, read)
            } finally {
                ranges.remove(id, read)
            }
        }
    }

    private fun readRange(
        uri: Uri,
        offset: Long,
        length: Int,
        expectedSize: Long?,
        expectedModified: Long?,
        read: RangeRead,
    ): ByteArray {
        read.check()
        val before = queryDocumentUri(uri, read)
        // Size zero plus mtime zero is MusicTrack's unknown fingerprint, not a
        // trustworthy empty-file assertion. Known fingerprints must match the
        // completed SHA scan before bounded metadata is enriched.
        if ((expectedSize != null && (expectedSize > 0 || (expectedModified ?: 0) > 0) && before.size != expectedSize) ||
            (expectedModified != null && expectedModified > 0 && before.modifiedMillis != expectedModified)) {
            throw SafFailure("SOURCE_CHANGED", "The document fingerprint changed before the range read: $uri")
        }
        val descriptor = context.contentResolver.openFileDescriptor(uri, "r", read.signal)
            ?: throw IOException("The provider returned no range descriptor: $uri")
        // This is an independent PFD: seeking must never alter mpv's lease.
        val bytes = ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { stream ->
            read.stream = stream
            try {
                read.check()
                try {
                    stream.channel.position(offset)
                } catch (error: IOException) {
                    read.check()
                    throw SafFailure("NOT_SEEKABLE", "The provider does not expose seekable document ranges: $uri")
                } catch (error: UnsupportedOperationException) {
                    throw SafFailure("NOT_SEEKABLE", "The provider does not expose seekable document ranges: $uri")
                }
                val bytes = ByteArray(length)
                var count = 0
                while (count < length) {
                    read.check()
                    val received = stream.read(bytes, count, length - count)
                    if (received < 0) break
                    count += received
                }
                read.check()
                if (count == length) bytes else bytes.copyOf(count)
            } finally {
                read.stream = null
            }
        }
        val after = queryDocumentUri(uri, read)
        if (after.size != before.size || after.modifiedMillis != before.modifiedMillis || after.name != before.name) {
            throw SafFailure("SOURCE_CHANGED", "The document changed during the range read: $uri")
        }
        if (before.size >= 0) {
            val available = (before.size - offset).coerceAtLeast(0L)
            val expectedBytes = minOf(length.toLong(), available).toInt()
            if (bytes.size != expectedBytes) {
                throw SafFailure("SOURCE_CHANGED", "The range length does not match the document size: $uri")
            }
        }
        read.check()
        return bytes
    }

    private fun enumerate(
        scanId: String,
        scan: Scan,
        previous: Map<String, Map<*, *>>,
    ): List<Map<String, Any?>> {
        scan.check()
        verifyTree(scan.tree, scan)
        val authority = scan.tree.authority.orEmpty()
        val rootId = DocumentsContract.getTreeDocumentId(scan.tree)
        if (mediaStore.isManagedRoot(authority, rootId)) return emptyList()
        val pending = ArrayDeque<Pair<String, Int>>()
        pending.add(rootId to 0)
        val visitedDirectories = HashSet<String>()
        val visitedFiles = HashSet<String>()
        val tracks = ArrayList<Map<String, Any?>>()
        var documentCount = 0
        while (pending.isNotEmpty()) {
            scan.check()
            val (parentId, depth) = pending.removeFirst()
            if (mediaStore.isManagedRoot(authority, parentId)) continue
            if (!visitedDirectories.add(parentId)) continue
            if (depth > MAX_DEPTH) throw SafFailure("SCAN_LIMIT", "The directory tree is too deep")
            val children = ArrayList<Doc>()
            query(DocumentsContract.buildChildDocumentsUriUsingTree(scan.tree, parentId), scan).use { cursor ->
                while (cursor.moveToNext()) {
                    scan.check()
                    if (++documentCount > MAX_DOCUMENTS) {
                        throw SafFailure("SCAN_LIMIT", "The tree exceeds $MAX_DOCUMENTS documents")
                    }
                    children.add(readDocument(cursor))
                }
                checkComplete(cursor)
            }
            val lyrics = children.filter { !it.isDirectory && extension(it.name) == "lrc" }
                .groupBy { stem(it.name) }
            for (doc in children) {
                scan.check()
                if (doc.isDirectory) {
                    // Document IDs are opaque. Track visited IDs instead of reconstructing paths.
                    if (!visitedDirectories.contains(doc.id) && !mediaStore.isManagedRoot(authority, doc.id)) {
                        pending.add(doc.id to depth + 1)
                    }
                    continue
                }
                if (extension(doc.name) !in AUDIO_EXTENSIONS || !visitedFiles.add(doc.id)) continue
                if (tracks.size >= MAX_TRACKS) throw SafFailure("SCAN_LIMIT", "The tree exceeds $MAX_TRACKS tracks")
                if ((doc.flags and Document.FLAG_VIRTUAL_DOCUMENT) != 0) {
                    throw SafFailure("UNSUPPORTED_DOCUMENT", "Virtual audio documents are not supported: ${doc.name}")
                }
                if (Build.VERSION.SDK_INT >= 29 && (doc.flags and Document.FLAG_PARTIAL) != 0) {
                    throw SafFailure("SOURCE_UNAVAILABLE", "The audio document is only partially available: ${doc.name}")
                }
                val uri = DocumentsContract.buildDocumentUriUsingTree(scan.tree, doc.id)
                val cached = previous[uri.toString()]
                val oldDigest = (cached?.get("sha1") as? String).orEmpty()
                val unchanged = doc.size >= 0 && doc.modifiedMillis > 0 &&
                    (cached?.get("size") as? Number)?.toLong() == doc.size &&
                    (cached?.get("modifiedMillis") as? Number)?.toLong() == doc.modifiedMillis &&
                    oldDigest.matches(Regex("[0-9a-fA-F]{40}"))
                val digest = hashOrVerify(uri, scan, if (unchanged) oldDigest else null, doc.size)
                val metadata = readMetadata(uri, scan)
                val companions = lyrics[stem(doc.name)].orEmpty()
                if (companions.size > 1) {
                    throw SafFailure("AMBIGUOUS_LYRICS", "Multiple companion LRC documents for ${doc.name}")
                }
                val lrc = companions.firstOrNull()?.let { readLyrics(scan, it) }.orEmpty()
                val after = queryDocument(scan.tree, doc.id, scan)
                if (after.size != doc.size || after.modifiedMillis != doc.modifiedMillis || after.name != doc.name) {
                    throw SafFailure("SOURCE_CHANGED", "A document changed during scanning: ${doc.name}")
                }
                tracks.add(metadata + mapOf(
                    "documentId" to doc.id, "uri" to uri.toString(),
                    "parentUri" to DocumentsContract.buildDocumentUriUsingTree(scan.tree, parentId).toString(),
                    "name" to doc.name, "size" to doc.size, "modifiedMillis" to doc.modifiedMillis,
                    "sha1" to digest, "lyrics" to lrc,
                ))
                if (tracks.size % 10 == 0) progress(scanId, tracks.size)
            }
        }
        scan.check()
        // A grant revoked while reading must not turn into a successful empty/full scan.
        verifyTree(scan.tree, scan)
        progress(scanId, tracks.size)
        return tracks
    }

    private fun hashOrVerify(uri: Uri, scan: Scan, cached: String?, size: Long): String =
        withStream(uri, scan) { stream ->
            if (cached != null) {
                // Fingerprint reuse still requires opening and reading the actual document.
                if (stream.read() < 0 && size > 0) throw IOException("The document is unexpectedly empty: $uri")
                scan.check()
                cached.lowercase()
            } else {
                val digest = MessageDigest.getInstance("SHA-1")
                val buffer = ByteArray(128 * 1024)
                var bytes = 0L
                while (true) {
                    scan.check()
                    val count = stream.read(buffer)
                    if (count < 0) break
                    if (count == 0) continue
                    digest.update(buffer, 0, count)
                    bytes += count
                }
                if (size >= 0 && bytes != size) throw IOException("The document size changed while reading: $uri")
                hex(digest.digest())
            }
        }

    private fun readMetadata(uri: Uri, scan: Scan, includeCover: Boolean = true): Map<String, Any?> {
        scan.check()
        val values = HashMap<String, Any?>()
        values["metadataLoaded"] = false
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(context, uri)
            scan.check()
            fun tag(key: Int) = retriever.extractMetadata(key).orEmpty().trim()
            values["title"] = tag(MediaMetadataRetriever.METADATA_KEY_TITLE)
            values["artist"] = tag(MediaMetadataRetriever.METADATA_KEY_ARTIST)
            values["album"] = tag(MediaMetadataRetriever.METADATA_KEY_ALBUM)
            values["albumArtist"] = tag(MediaMetadataRetriever.METADATA_KEY_ALBUMARTIST)
            values["genre"] = tag(MediaMetadataRetriever.METADATA_KEY_GENRE)
            values["year"] = tag(MediaMetadataRetriever.METADATA_KEY_YEAR).take(4).toIntOrNull() ?: 0
            values["trackNumber"] = tag(MediaMetadataRetriever.METADATA_KEY_CD_TRACK_NUMBER).substringBefore('/').toIntOrNull() ?: 0
            values["discNumber"] = tag(MediaMetadataRetriever.METADATA_KEY_DISC_NUMBER).substringBefore('/').toIntOrNull() ?: 0
            values["durationMillis"] = tag(MediaMetadataRetriever.METADATA_KEY_DURATION).toLongOrNull() ?: 0L
            values["bitrate"] = tag(MediaMetadataRetriever.METADATA_KEY_BITRATE).toIntOrNull() ?: 0
            if (Build.VERSION.SDK_INT >= 31) {
                values["sampleRate"] = tag(MediaMetadataRetriever.METADATA_KEY_SAMPLERATE).toIntOrNull() ?: 0
            }
            // Android allocates embeddedPicture before its size can be inspected.
            val cover = if (includeCover) retriever.embeddedPicture else null
            if (cover != null && cover.isNotEmpty() && cover.size <= MAX_COVER) {
                values["coverPath"] = cacheCover(cover, scan)
            }
            values["metadataLoaded"] = true
        } catch (error: SecurityException) {
            throw error
        } catch (error: IOException) {
            throw error
        } catch (error: RuntimeException) {
            // Unsupported codec/tags: retain filename fallback, but do not hide IO denial.
            scan.check()
            withStream(uri, scan) { it.read() }
        } finally {
            retriever.release()
        }
        scan.check()
        return values
    }

    private fun cacheCover(bytes: ByteArray, scan: Scan): String {
        scan.check()
        val directory = File(context.cacheDir, "saf_artwork")
        if (!directory.isDirectory && !directory.mkdirs() && !directory.isDirectory) {
            throw IOException("Cannot create the artwork cache")
        }
        val target = File(directory, hex(MessageDigest.getInstance("SHA-1").digest(bytes)) + ".img")
        if (!target.isFile || target.length() != bytes.size.toLong()) {
            val temporary = File.createTempFile("cover-", ".tmp", directory)
            try {
                temporary.outputStream().use { it.write(bytes) }
                scan.check()
                if (!temporary.renameTo(target) && !target.isFile) throw IOException("Cannot commit the artwork cache")
            } finally {
                temporary.delete()
            }
        }
        return target.absolutePath
    }

    private fun readLyrics(scan: Scan, document: Doc): String {
        // Oversized sidecars are deliberately ignored, not truncated into invalid LRC.
        if (document.size > MAX_LRC) return ""
        val uri = DocumentsContract.buildDocumentUriUsingTree(scan.tree, document.id)
        val bytes = withStream(uri, scan) { stream ->
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (true) {
                scan.check()
                val count = stream.read(buffer)
                if (count < 0) break
                if (output.size() + count > MAX_LRC) {
                    if (document.size >= 0) {
                        throw SafFailure("SOURCE_CHANGED", "The LRC grew beyond its scanned size: ${document.name}")
                    }
                    return@withStream null
                }
                output.write(buffer, 0, count)
            }
            output.toByteArray()
        } ?: return ""
        if (document.size >= 0 && bytes.size.toLong() != document.size) {
            throw SafFailure("SOURCE_CHANGED", "The LRC length does not match the document size: ${document.name}")
        }
        val after = queryDocument(scan.tree, document.id, scan)
        if (after.size != document.size || after.modifiedMillis != document.modifiedMillis || after.name != document.name) {
            throw SafFailure("SOURCE_CHANGED", "An LRC document changed during scanning: ${document.name}")
        }
        if (bytes.size >= 2 && bytes[0] == 0xff.toByte() && bytes[1] == 0xfe.toByte()) {
            return String(bytes, 2, bytes.size - 2, Charsets.UTF_16LE).trim()
        }
        if (bytes.size >= 2 && bytes[0] == 0xfe.toByte() && bytes[1] == 0xff.toByte()) {
            return String(bytes, 2, bytes.size - 2, Charsets.UTF_16BE).trim()
        }
        return try {
            Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes)).toString().removePrefix("\uFEFF").trim()
        } catch (_: CharacterCodingException) {
            // Common legacy Chinese sidecars, without adding another native dependency.
            String(bytes, charset("GB18030")).trim()
        }
    }

    private fun openPlayback(uri: Uri): Map<String, Any?> {
        val key = AndroidSafMediaStoreProvider(context).key(uri.toString())
        val permit = SafDocumentAccessRegistry.process.acquireRead(key)
        val descriptor = try {
            context.contentResolver.openFileDescriptor(uri, "r")
                ?: throw IOException("The provider returned no playback descriptor")
        } catch (error: Exception) { permit.close(); throw error }
        val lease = SafPlaybackLease(descriptor, permit)
        val id = UUID.randomUUID().toString()
        try {
            val seekable = try { Os.lseek(descriptor.fileDescriptor, 0, OsConstants.SEEK_CUR); true }
                catch (_: android.system.ErrnoException) { false }
            synchronized(leases) {
                if (!attached.get()) throw SafFailure("ENGINE_DETACHED", "The Flutter engine was detached")
                leases[id] = lease
            }
            return mapOf("leaseId" to id, "uri" to "fd://${descriptor.fd}", "seekable" to seekable)
        } catch (error: Exception) {
            try { lease.close() }
            catch (_: Exception) { detachedPlaybackLeases[id] = lease }
            throw error
        }
    }

    /** Read one explicitly opened local source; no full-file hash or tree grant
     * is fabricated. Metadata/probe descriptors are independent from mpv leases.
     */
    private fun readSingleDocument(uri: Uri, scan: Scan): Map<String, Any?> {
        scan.check()
        var name = uri.lastPathSegment.orEmpty().take(8192)
        var size = -1L
        var modified = 0L
        if (uri.scheme == "file") {
            val file = File(uri.path!!).canonicalFile
            if (!file.isFile) throw FileNotFoundException("The audio file is unavailable")
            name = file.name
            size = file.length()
            modified = file.lastModified()
        } else {
            try {
                context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null, scan.signal)?.use { cursor ->
                    if (!cursor.moveToFirst()) throw FileNotFoundException("The audio source is unavailable")
                    val nameColumn = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameColumn >= 0 && !cursor.isNull(nameColumn)) name = cursor.getString(nameColumn).orEmpty().take(8192)
                    val sizeColumn = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (sizeColumn >= 0 && !cursor.isNull(sizeColumn)) size = cursor.getLong(sizeColumn)
                    checkComplete(cursor)
                }
            } catch (error: SecurityException) { throw error }
            catch (error: FileNotFoundException) { throw error }
            catch (_: IllegalArgumentException) { /* Some readable providers do not support query. */ }
            catch (_: UnsupportedOperationException) { }
        }
        val mime = if (uri.scheme == "content") context.contentResolver.getType(uri).orEmpty()
            .substringBefore(';').trim().lowercase().take(256) else ""
        if (!mime.startsWith("audio/") && mime != "application/ogg" && mime != "application/x-flac" && extension(name) !in AUDIO_EXTENSIONS) {
            throw SafFailure("UNSUPPORTED_AUDIO", "The selected source is not a supported audio file")
        }
        val descriptor = if (uri.scheme == "file") ParcelFileDescriptor.open(File(uri.path!!), ParcelFileDescriptor.MODE_READ_ONLY)
            else context.contentResolver.openFileDescriptor(uri, "r", scan.signal)
                ?: throw FileNotFoundException("The audio source is unavailable")
        val seekable = descriptor.use {
            try { Os.lseek(it.fileDescriptor, 0, OsConstants.SEEK_CUR); true }
            catch (_: android.system.ErrnoException) { false }
        }
        // Embedded artwork has no bounded-read API on Android. Do not allocate
        // an untrusted embeddedPicture merely to inspect a shared audio file.
        val metadata = readMetadata(uri, scan, includeCover = false).mapValues { (_, value) ->
            if (value is String) value.take(8192) else value
        }
        scan.check()
        val documentId = if (uri.scheme == "content" && DocumentsContract.isDocumentUri(context, uri)) DocumentsContract.getDocumentId(uri) else ""
        val persisted = hasPersistedRead(uri)
        return metadata + mapOf(
            "uri" to uri.toString(), "documentId" to documentId,
            "name" to name.ifBlank { "音频文件" }, "size" to size,
            "mimeType" to mime, "extensionHint" to audioExtensionForMime(mime),
            "modifiedMillis" to modified, "persistedRead" to persisted,
            "seekable" to seekable,
        )
    }

    private fun audioExtensionForMime(mime: String): String = when (mime) {
        "audio/mpeg", "audio/mp3", "audio/x-mp3", "audio/mpeg3" -> "mp3"
        "audio/flac", "audio/x-flac", "application/x-flac" -> "flac"
        "audio/wav", "audio/wave", "audio/x-wav", "audio/vnd.wave" -> "wav"
        "audio/mp4", "audio/m4a", "audio/x-m4a" -> "m4a"
        "audio/aac", "audio/aacp", "audio/x-aac" -> "aac"
        "audio/ogg", "application/ogg", "audio/x-ogg" -> "ogg"
        "audio/opus" -> "opus"
        "audio/x-ms-wma", "audio/wma" -> "wma"
        "audio/aiff", "audio/x-aiff" -> "aiff"
        "audio/ape", "audio/x-ape", "audio/x-monkeys-audio" -> "ape"
        "audio/wavpack", "audio/x-wavpack" -> "wv"
        else -> ""
    }

    private fun hasPersistedRead(uri: Uri): Boolean {
        if (uri.scheme == "file") return true
        return try {
            val permissions = context.contentResolver.persistedUriPermissions.filter { it.isReadPermission }
            if (permissions.any { it.uri == uri }) return true
            // A plain /document/id URI does not itself leverage a saved tree
            // grant. Do not promise it can reopen after its direct grant ends.
            if (!DocumentsContract.isDocumentUri(context, uri) || !DocumentsContract.isTreeUri(uri)) return false
            val documentId = DocumentsContract.getDocumentId(uri)
            val viaRootId = DocumentsContract.getTreeDocumentId(uri)
            permissions.any { permission ->
                if (permission.uri.authority != uri.authority || !DocumentsContract.isTreeUri(permission.uri)) false
                else {
                    val rootId = DocumentsContract.getTreeDocumentId(permission.uri)
                    // A caller can forge the tree segment of an arbitrary URI.
                    // Compare actual document identity/ancestry, never just
                    // that untrusted segment against our saved grant.
                    viaRootId == rootId && (documentId == rootId || (Build.VERSION.SDK_INT >= 29 && DocumentsContract.isChildDocument(
                        context.contentResolver,
                        DocumentsContract.buildDocumentUriUsingTree(permission.uri, rootId),
                        DocumentsContract.buildDocumentUriUsingTree(permission.uri, documentId),
                    )))
                }
            }
        } catch (_: Exception) {
            // A readable temporary source remains usable, but an unavailable
            // permission/ancestry query cannot prove restart-safe access.
            false
        }
    }

    private fun startDocumentVerification(call: MethodCall, result: MethodChannel.Result) {
        val uri = documentUri(requiredString(call, "documentUri"))
        if (uri.toString().length > 16 * 1024 || uri.authority.isNullOrBlank() ||
            uri.userInfo != null || uri.query != null || uri.fragment != null) {
            throw SafFailure("INVALID_TARGET", "A canonical SAF document is required")
        }
        val id = requiredString(call, "verificationId")
        if (id.length > 256) throw SafFailure("INVALID_ARGUMENT", "Invalid verification ID")
        val expectedSha1 = requiredString(call, "expectedSha1")
        val expectedBytes = nonNegativeLong(call, "expectedByteSize")
        if (expectedBytes !in 1..FreshDocumentContentReader.MAX_EXACT_BYTES ||
            !Regex("^[0-9a-fA-F]{40}$").matches(expectedSha1)) {
            throw SafFailure("INVALID_TARGET", "A complete expected fingerprint is required")
        }
        val read = DocumentVerification(id, uri, result)
        if (verifications.size >= 8) throw SafFailure("VERIFY_BUSY", "Too many document verifications are pending")
        if (verifications.putIfAbsent(id, read) != null) {
            throw SafFailure("VERIFY_BUSY", "The verification ID is active")
        }
        try {
            verificationWorkers.execute {
                read.started.set(true)
                try {
                    read.check()
                    read.accessPermit = SafDocumentAccessRegistry.process.acquireRead(
                        AndroidSafMediaStoreProvider(context).key(uri.toString()))
                    val before = verificationSnapshot(uri, read)
                    if (before.document.size != expectedBytes) {
                        throw SafFailure("CONTENT_MISMATCH", "The document content differs")
                    }
                    val descriptor = context.contentResolver.openFileDescriptor(uri, "r", read.signal)
                        ?: throw FileNotFoundException("The document is unavailable")
                    val stream = read.resources.attach(ParcelFileDescriptor.AutoCloseInputStream(descriptor))
                    val fingerprint = try {
                        FreshDocumentContentReader.read(stream, expectedSha1, expectedBytes) {
                            read.check(); read.resources.check()
                        }
                    } finally {
                        // A throwing close is uncertainty, not a drain ACK.
                        // Keep that exact resource available for cancel retry.
                        stream.close()
                        read.resources.detach(stream)
                    }
                    val after = verificationSnapshot(uri, read)
                    if (before != after) throw SafFailure("SOURCE_CHANGED", "The document changed during verification")
                    read.check()
                    finishVerification(read, mapOf(
                        "sha1" to fingerprint.sha1,
                        "byteSize" to fingerprint.byteSize,
                        "sourceScope" to after.scope(uri),
                    ))
                } catch (error: Exception) {
                    finishVerification(read, error = if (read.cancelled.get()) read.cancelFailure() else error)
                }
            }
        } catch (error: Exception) {
            verifications.remove(id, read)
            throw error
        }
    }

    private fun finishVerification(
        read: DocumentVerification,
        value: Map<String, Any?>? = null,
        error: Exception? = null,
    ) {
        main.post {
            read.value = value
            read.failure = error
            read.completion.readerFinished()
            completeVerificationIfReady(read)
        }
    }

    private fun requestVerificationCancellation(read: DocumentVerification) {
        // This flag closes source admission immediately, while potentially
        // blocking Binder/provider close calls stay off the Flutter thread.
        read.cancelled.set(true)
        if (!read.completion.requestCancellation(2)) return
        read.cancellationFailure = null
        // A provider can block inside either cursor/FD close or its remote
        // CancellationSignal callback. Separate bounded lanes let both run;
        // neither can starve the other while trying to unblock the reader.
        submitVerificationCancellation(read, verificationCancellers) { read.resources.cancel() }
        submitVerificationCancellation(read, verificationSignals) { read.signal.cancel() }
    }

    private fun submitVerificationCancellation(read: DocumentVerification, executor: ExecutorService, action: () -> Unit) {
        try {
            executor.execute {
                var cancellationFailure: Exception? = null
                try { action() }
                catch (error: Exception) { cancellationFailure = error }
                finally {
                    main.post { verificationCancellationFinished(read, cancellationFailure) }
                }
            }
        } catch (error: Exception) {
            verificationCancellationFinished(read, error)
        }
    }

    private fun verificationCancellationFinished(read: DocumentVerification, error: Exception?) {
        if (error != null && read.cancellationFailure == null) read.cancellationFailure = error
        read.completion.cancellationFinished()
        if (!read.completion.cancellationPending && read.cancellationFailure != null) {
            read.cancellationResults.forEach { fail(it, read.cancellationFailure!!) }
            read.cancellationResults.clear()
        }
        completeVerificationIfReady(read)
    }

    private fun completeVerificationIfReady(read: DocumentVerification) {
        if (!read.completion.ready || read.resources.hasOpenResources) return
        read.accessPermit?.close()
        read.accessPermit = null
        detachedVerificationReads.remove(read)
        verifications.remove(read.id, read)
        if (read.completed.compareAndSet(false, true)) {
            val failure = when {
                !attached.get() -> SafFailure("ENGINE_DETACHED", "Document verification detached")
                read.cancelled.get() -> read.cancelFailure()
                else -> read.failure
            }
            if (failure != null) fail(read.result, failure) else read.result.success(read.value)
            read.cancellationResults.forEach {
                if (failure is SafFailure && failure.code == "ENGINE_DETACHED") fail(it, failure)
                else it.success(true)
            }
            read.cancellationResults.clear()
        }
    }

    private fun verificationSnapshot(uri: Uri, read: DocumentVerification): VerificationSnapshot {
        read.check()
        val documentId = DocumentsContract.getDocumentId(uri)
        if (documentId.isBlank() || documentId.length > 512) {
            throw SafFailure("INVALID_TARGET", "A trustworthy document identity is required")
        }
        val permissions = context.contentResolver.persistedUriPermissions
            .filter { it.isReadPermission && it.uri.authority == uri.authority }
            .sortedBy { it.uri.toString() }
        val permission = permissions.firstOrNull { it.uri == uri } ?: permissions.firstOrNull { permission ->
            read.check()
            if (!DocumentsContract.isTreeUri(uri) || !DocumentsContract.isTreeUri(permission.uri)) false
            else {
                val root = DocumentsContract.getTreeDocumentId(permission.uri)
                DocumentsContract.getTreeDocumentId(uri) == root &&
                    DocumentsContract.buildDocumentUriUsingTree(permission.uri, documentId) == uri &&
                    VerifiedDocumentAncestry.proves(root, documentId, MAX_DOCUMENTS, MAX_DEPTH, read::check) { parent ->
                        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(permission.uri, parent)
                        withVerificationCursor(childrenUri, read) { cursor ->
                            val children = ArrayList<VerifiedDocumentAncestry.Child>()
                            while (cursor.moveToNext()) {
                                read.check()
                                if (children.size >= MAX_DOCUMENTS) {
                                    throw SafFailure("ANCESTRY_UNPROVEN", "The document ancestry exceeds the verification budget")
                                }
                                val child = strictVerificationDocument(cursor, requireAudio = false)
                                children.add(VerifiedDocumentAncestry.Child(child.id, child.isDirectory))
                            }
                            children
                        }
                    }
            }
        } ?: throw SafFailure("PERSISTED_GRANT_REQUIRED", "A proven persisted document read grant is required")
        if (permission.persistedTime < 0) {
            throw SafFailure("UNSUPPORTED_DOCUMENT", "The provider grant has no observable persistence time")
        }
        read.check()
        val document = withVerificationCursor(uri, read) { cursor ->
            if (!cursor.moveToFirst()) throw FileNotFoundException("The document is unavailable")
            val value = strictVerificationDocument(cursor, requireAudio = true)
            if (value.id != documentId || cursor.moveToNext()) {
                throw SafFailure("SOURCE_CHANGED", "The provider document identity changed")
            }
            value
        }
        // A grant may be withdrawn while an ancestry/provider query is running.
        if (context.contentResolver.persistedUriPermissions.none {
                it.isReadPermission && it.uri == permission.uri && it.persistedTime == permission.persistedTime
            }) throw SafFailure("SOURCE_CHANGED", "The persistent document grant changed")
        return VerificationSnapshot(document, permission.uri.toString(), permission.persistedTime)
    }

    private fun <T> withVerificationCursor(uri: Uri, read: DocumentVerification, action: (Cursor) -> T): T {
        read.check()
        val cursor = context.contentResolver.query(uri, PROJECTION, null, null, null, read.signal)
            ?: throw IOException("The document provider returned no cursor")
        read.resources.attach(cursor)
        try {
            read.check(); checkComplete(cursor)
            val value = action(cursor)
            read.check(); checkComplete(cursor)
            return value
        } finally {
            cursor.close()
            read.resources.detach(cursor)
        }
    }

    private fun strictVerificationDocument(cursor: Cursor, requireAudio: Boolean): Doc {
        val requiredColumns = if (requireAudio) PROJECTION else arrayOf(
            Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE,
        )
        for (column in requiredColumns) {
            val index = cursor.getColumnIndex(column)
            if (index < 0 || cursor.isNull(index)) {
                throw SafFailure("UNSUPPORTED_DOCUMENT", "The provider cannot prove complete document metadata")
            }
        }
        for (column in arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE)) {
            if (cursor.getType(cursor.getColumnIndexOrThrow(column)) != Cursor.FIELD_TYPE_STRING) {
                throw SafFailure("UNSUPPORTED_DOCUMENT", "The provider returned an untrusted document identity")
            }
        }
        val numericColumns = if (requireAudio) arrayOf(
            Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED, Document.COLUMN_FLAGS,
        ) else emptyArray()
        for (column in numericColumns) {
            if (cursor.getType(cursor.getColumnIndexOrThrow(column)) != Cursor.FIELD_TYPE_INTEGER) {
                throw SafFailure("UNSUPPORTED_DOCUMENT", "The provider returned untrusted document metadata")
            }
        }
        if (requireAudio && cursor.getLong(cursor.getColumnIndexOrThrow(Document.COLUMN_FLAGS)) !in 0..Int.MAX_VALUE.toLong()) {
            throw SafFailure("UNSUPPORTED_DOCUMENT", "The provider returned invalid document flags")
        }
        val document = readDocument(cursor)
        if (document.id.length > 512 || document.name.length > 8192 || document.mime.isBlank() ||
            (requireAudio && (document.modifiedMillis < 0 ||
                (document.flags and Document.FLAG_VIRTUAL_DOCUMENT) != 0 ||
                (document.flags and Document.FLAG_PARTIAL) != 0))) {
            throw SafFailure("UNSUPPORTED_DOCUMENT", "Virtual, partial or unidentifiable documents cannot be verified")
        }
        if (requireAudio && (document.isDirectory || document.size !in 1..FreshDocumentContentReader.MAX_EXACT_BYTES ||
                (!document.mime.startsWith("audio/") && document.mime != "application/ogg" &&
                    document.mime != "application/x-flac" && extension(document.name) !in AUDIO_EXTENSIONS))) {
            throw SafFailure("UNSUPPORTED_DOCUMENT", "A complete, sized audio document is required")
        }
        return document
    }

    private fun queryDocument(tree: Uri, id: String, scan: IoOperation?): Doc =
        queryDocumentUri(DocumentsContract.buildDocumentUriUsingTree(tree, id), scan)

    private fun queryDocumentUri(uri: Uri, scan: IoOperation?): Doc =
        query(uri, scan).use { cursor ->
            if (!cursor.moveToFirst()) throw FileNotFoundException("The document is no longer available: $uri")
            checkComplete(cursor)
            readDocument(cursor)
        }

    private fun query(uri: Uri, scan: IoOperation?): Cursor {
        scan?.check()
        return context.contentResolver.query(uri, PROJECTION, null, null, null, scan?.signal)
            ?: throw IOException("The document provider returned no cursor: $uri")
    }

    private fun readDocument(cursor: Cursor): Doc {
        fun text(column: String): String = cursor.getColumnIndex(column).let {
            if (it < 0 || cursor.isNull(it)) "" else cursor.getString(it)
        }
        fun number(column: String, fallback: Long): Long = cursor.getColumnIndex(column).let {
            if (it < 0 || cursor.isNull(it)) fallback else cursor.getLong(it)
        }
        val id = text(Document.COLUMN_DOCUMENT_ID)
        val name = text(Document.COLUMN_DISPLAY_NAME)
        if (id.isBlank() || name.isBlank()) throw IOException("The provider returned an unnamed/invalid document")
        return Doc(id, name, text(Document.COLUMN_MIME_TYPE), number(Document.COLUMN_SIZE, -1),
            number(Document.COLUMN_LAST_MODIFIED, 0), number(Document.COLUMN_FLAGS, 0).toInt())
    }

    private fun checkComplete(cursor: Cursor) {
        if (cursor.extras.getBoolean(DocumentsContract.EXTRA_LOADING, false)) {
            throw SafFailure("PROVIDER_LOADING", "The document provider has not finished loading this directory")
        }
        val error = cursor.extras.getString(DocumentsContract.EXTRA_ERROR)
        if (!error.isNullOrBlank()) throw SafFailure("READ_FAILED", error)
    }

    private fun <T> withStream(uri: Uri, scan: IoOperation, action: (InputStream) -> T): T {
        scan.check()
        val descriptor = context.contentResolver.openFileDescriptor(uri, "r", scan.signal)
            ?: throw IOException("The provider returned no descriptor: $uri")
        return ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { stream ->
            scan.stream = stream
            try {
                scan.check()
                action(stream)
            } finally {
                scan.stream = null
            }
        }
    }

    private fun progress(scanId: String, count: Int) {
        main.post {
            if (attached.get()) channel.invokeMethod("scanProgress", mapOf("scanId" to scanId, "scanned" to count, "found" to count))
        }
    }

    private fun <T> background(
        result: MethodChannel.Result,
        scan: IoOperation? = null,
        executor: ExecutorService = workers,
        action: () -> T,
    ) {
        executor.execute {
            try {
                val value = action()
                main.post {
                    if (attached.get()) {
                        if (scan?.cancelled?.get() == true) fail(result, scan.cancelFailure())
                        else result.success(value)
                    }
                }
            } catch (error: Exception) {
                val failure = if (scan?.cancelled?.get() == true) scan.cancelFailure() else error
                main.post { if (attached.get()) fail(result, failure) }
            }
        }
    }

    private fun fail(result: MethodChannel.Result, error: Exception) {
        result.error(failureCode(error), error.message ?: error.javaClass.simpleName, null)
    }

    private fun failureCode(error: Exception): String = when (error) {
        is SafFailure -> error.code
        is SafDocumentAccessRegistry.Busy -> "DOCUMENT_BUSY"
        is FreshDocumentContentReader.Failure -> error.code
        is OperationCanceledException -> "SCAN_CANCELLED"
        is SecurityException -> "GRANT_DENIED"
        is FileNotFoundException -> "SOURCE_UNAVAILABLE"
        is IllegalArgumentException -> "INVALID_ARGUMENT"
        else -> "READ_FAILED"
    }

    private fun requiredString(call: MethodCall, name: String): String =
        call.argument<String>(name)?.takeIf { it.isNotBlank() }
            ?: throw SafFailure("INVALID_ARGUMENT", "$name is required")

    private fun nonNegativeLong(call: MethodCall, name: String): Long {
        val value = when (val argument = call.argument<Any>(name)) {
            is Long -> argument
            is Int -> argument.toLong()
            else -> throw SafFailure("INVALID_ARGUMENT", "$name must be an integer")
        }
        if (value < 0) throw SafFailure("INVALID_ARGUMENT", "$name must not be negative")
        return value
    }

    private fun treeUri(value: String): Uri = Uri.parse(value).also {
        if (it.scheme != "content" || it.authority.isNullOrBlank() || !DocumentsContract.isTreeUri(it)) {
            throw SafFailure("INVALID_TREE", "A content:// tree URI is required")
        }
        DocumentsContract.getTreeDocumentId(it)
    }

    private fun documentUri(value: String): Uri = Uri.parse(value).also {
        if (it.scheme != "content" || !DocumentsContract.isDocumentUri(context, it)) {
            throw SafFailure("INVALID_DOCUMENT", "A content:// document URI is required")
        }
    }

    private fun contentPlaybackUri(value: String): Uri = localAudioUri(value).also {
        if (it.scheme != "content") throw SafFailure("INVALID_DOCUMENT", "A local content URI is required")
    }

    private fun localAudioUri(value: String): Uri = Uri.parse(value).also {
        val valid = value.length <= 16 * 1024 && when (it.scheme) {
            "content" -> !it.authority.isNullOrBlank() && !it.path.isNullOrBlank() && it.userInfo == null && it.fragment == null
            "file" -> (it.authority.isNullOrEmpty() || it.authority == "localhost") && it.path?.startsWith("/") == true && it.query == null && it.fragment == null
            else -> false
        }
        if (!valid) throw SafFailure("INVALID_DOCUMENT", "A local file or content URI is required")
    }

    private fun extension(name: String) = name.substringAfterLast('.', "").lowercase()
    private fun stem(name: String) = name.substringBeforeLast('.', name)
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it.toInt() and 0xff) }
    private fun Closeable.closeQuietly() { try { close() } catch (_: IOException) { } }

    private data class Doc(val id: String, val name: String, val mime: String,
        val size: Long, val modifiedMillis: Long, val flags: Int) {
        val isDirectory get() = mime == Document.MIME_TYPE_DIR
    }

    private open class IoOperation(private val cancelCode: String = "SCAN_CANCELLED") {
        val cancelled = AtomicBoolean(false)
        val signal = CancellationSignal()
        @Volatile var stream: InputStream? = null
        fun cancelFailure(): Exception = SafFailure(cancelCode, "The document operation was cancelled")
        fun check() { if (cancelled.get() || Thread.currentThread().isInterrupted) throw cancelFailure() }
        fun cancel() {
            cancelled.set(true)
            try { signal.cancel() } catch (_: Exception) { }
            try { stream?.close() } catch (_: IOException) { }
        }
    }

    private class Scan(val tree: Uri) : IoOperation()
    private class RangeRead(val uri: Uri, val scanId: String?) : IoOperation("READ_CANCELLED")
    private class DocumentVerification(val id: String, val uri: Uri, val result: MethodChannel.Result) : IoOperation("VERIFY_CANCELLED") {
        @Volatile var accessPermit: SafDocumentAccessRegistry.Permit? = null
        val resources = VerificationResourceScope()
        val completion = VerificationCompletionGate()
        val started = AtomicBoolean(false)
        val completed = AtomicBoolean(false)
        val cancellationResults = mutableListOf<MethodChannel.Result>()
        var value: Map<String, Any?>? = null
        var failure: Exception? = null
        var cancellationFailure: Exception? = null
    }
    private data class VerificationSnapshot(val document: Doc, val grantUri: String, val grantPersistedTime: Long) {
        fun scope(uri: Uri): Map<String, String> = mapOf(
            "documentUri" to uri.toString(), "authority" to uri.authority.orEmpty(),
            "documentId" to document.id, "grantUri" to grantUri,
            "grantPersistedTime" to grantPersistedTime.toString(),
            "byteSize" to document.size.toString(), "modifiedMillis" to document.modifiedMillis.toString(),
            "flags" to document.flags.toString(), "mime" to document.mime, "displayName" to document.name,
        )
    }
    private class BackupImport(val result: MethodChannel.Result, val limit: Int) : IoOperation("BACKUP_CANCELLED") {
        // Main-thread activity results are consumed once; a duplicate result
        // must not enqueue a second reader or complete the same method twice.
        var reading = false
    }

    private class SafFailure(val code: String, message: String) : Exception(message)
}

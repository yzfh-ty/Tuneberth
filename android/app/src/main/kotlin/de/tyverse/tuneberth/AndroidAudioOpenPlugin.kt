package de.tyverse.tuneberth

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.ClipData
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.util.AtomicFile
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.util.UUID
import java.io.File
import java.io.FileNotFoundException
import java.io.ByteArrayOutputStream
import java.security.MessageDigest

/** An acknowledged intent inbox. It never owns or closes playback descriptors. */
class AndroidAudioOpenPlugin : FlutterPlugin, ActivityAware,
    MethodChannel.MethodCallHandler, PluginRegistry.ActivityResultListener {
    companion object {
        private const val CHANNEL = "de.tyverse.tuneberth/android_audio_open"
        private const val DELIVERY = "de.tyverse.tuneberth.externalAudioDelivery"
        private const val SAVED_FINGERPRINT = "de.tyverse.tuneberth.externalAudioFingerprint"
        private const val SAVED_PICKER = "de.tyverse.tuneberth.pendingAudioPicker"
        private const val MAX_URIS = 256
        private const val MAX_URI_LENGTH = 16 * 1024
        // All engines in this process share one journal owner. URI grants are
        // still checked by readDocument; a journal entry never grants access.
        private val inboxLock = Any()
        private var inboxStore: AudioOpenInboxStore? = null
        private var inboxFailure: String? = null
        // Keep abandoned launches reserved until their result is observed;
        // an old Activity must never finish a new picker with a reused code.
        private val pickerCodes = AudioOpenPickerLedger()
    }

    private lateinit var context: Context
    private var channel: MethodChannel? = null
    private var activityBinding: ActivityPluginBinding? = null
    private var picker: MethodChannel.Result? = null
    private var pickerCode: Int? = null
    private var restoredPickerCode: Int? = null
    private var sendingFailure = false

    private fun store(): AudioOpenInboxStore = inboxStore ?: run {
        val file = AtomicFile(File(context.noBackupFilesDir, "audio_open_inbox_v1.json"))
        AudioOpenInboxStore(
            readBytes = { readInboxBytes(file) },
            writeBytes = { bytes ->
                val output = file.startWrite()
                try {
                    output.write(bytes)
                    // AtomicFile.finishWrite logs some failures instead of
                    // throwing. Explicitly sync and verify its published file.
                    output.fd.sync()
                    file.finishWrite(output)
                    if (readInboxBytes(file)?.contentEquals(bytes) != true) {
                        throw AudioOpenInboxStoreException("INBOX_WRITE_FAILED")
                    }
                } catch (error: Exception) {
                    file.failWrite(output)
                    // A failed readback can mean an uncertain commit. Reload
                    // before any later write instead of overwriting from a
                    // stale in-memory snapshot.
                    inboxStore = null
                    throw error
                }
            },
        ).also { inboxStore = it }
    }

    private fun readInboxBytes(file: AtomicFile): ByteArray? {
        try {
            return file.openRead().use { input ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(8192)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    if (output.size() > AudioOpenInboxStore.MAX_FILE_BYTES - count) {
                        throw AudioOpenInboxStoreException("INBOX_CORRUPT")
                    }
                    output.write(buffer, 0, count)
                }
                output.toByteArray()
            }
        } catch (_: FileNotFoundException) {
            // Only a genuinely absent journal represents an empty inbox.
            if (file.baseFile.exists() || File(file.baseFile.path + ".bak").exists()) {
                throw AudioOpenInboxStoreException("INBOX_READ_FAILED")
            }
            return null
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        detachActivity()
        picker?.error("ENGINE_DETACHED", "The audio picker engine was detached", null)
        picker = null
        pickerCode = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addActivityResultListener(this)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    private fun detachActivity() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
    }

    override fun onDetachedFromActivityForConfigChanges() = detachActivity()

    override fun onDetachedFromActivity() {
        detachActivity()
        picker?.error("ACTIVITY_DETACHED", "The audio picker activity was detached", null)
        picker = null
        pickerCode = null
    }

    // MainActivity calls only after super has dispatched to all other plugins.
    // audio_service also updates Activity.intent; plugin listener order is not
    // stable, so capture/replay must never run as another NewIntentListener.
    fun handleActivityIntent(intent: Intent?, replay: Boolean, savedState: Bundle? = null): Boolean {
        // A system document picker can outlive this app process. Its returned
        // result is still an explicit user selection, even though the original
        // Dart method result no longer exists in the replacement engine.
        val savedPicker = savedState?.getInt(SAVED_PICKER, -1) ?: -1
        if (pickerCode != savedPicker && pickerCodes.restore(savedPicker)) {
            restoredPickerCode = savedPicker
        }
        return captureIntent(intent, replay, savedState)
    }

    fun saveActivityDelivery(outState: Bundle) {
        (pickerCode ?: restoredPickerCode)?.let { outState.putInt(SAVED_PICKER, it) }
        val intent = activityBinding?.activity?.intent ?: return
        val delivery = try { intent.getStringExtra(DELIVERY) } catch (_: RuntimeException) { null }
            ?: return
        val fingerprint = fingerprint(intent) ?: return
        outState.putString(DELIVERY, delivery)
        outState.putString(SAVED_FINGERPRINT, fingerprint)
    }

    private fun fingerprint(intent: Intent): String? {
        val uris = collectUris(intent, multiple = intent.action == Intent.ACTION_SEND_MULTIPLE)
        if (uris.isEmpty()) return null
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update((intent.action ?: "").toByteArray(Charsets.UTF_8))
        for (uri in uris) {
            digest.update(0.toByte())
            digest.update(uri.toString().toByteArray(Charsets.UTF_8))
        }
        return digest.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try { when (call.method) {
            "pendingRequests" -> {
                result.success(synchronized(inboxLock) {
                // The journal remembers references, never renewable grants.
                // Report the current grant snapshot after any acquisition.
                val granted = persistedReadUris()
                store().pending().map { record ->
                    record + ("persistedUris" to (record["uris"] as List<*>).filter { granted.contains(it) })
                }
                })
                sendInboxFailure()
            }
            "acknowledgeRequest" -> {
                val id = call.argument<String>("id")
                if (id.isNullOrBlank()) result.error("INVALID_ARGUMENT", "A request ID is required", null)
                else {
                    synchronized(inboxLock) { store().acknowledge(id) }
                    result.success(null)
                }
            }
            "pickAudioFiles" -> pickAudioFiles(result)
            else -> result.notImplemented()
        } } catch (error: AudioOpenInboxStoreException) {
            result.error(error.code, "The audio inbox could not be saved or read", null)
        } catch (_: Exception) {
            result.error("INBOX_UNAVAILABLE", "The audio inbox is unavailable", null)
        }
    }

    private fun pickAudioFiles(result: MethodChannel.Result) {
        val activity = activityBinding?.activity
        if (activity == null) { result.error("NO_ACTIVITY", "A foreground activity is required", null); return }
        if (picker != null) { result.error("PICKER_BUSY", "An audio picker is already open", null); return }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "audio/*"
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("audio/*", "application/ogg", "application/x-flac"))
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        val requestCode = pickerCodes.allocate()
        if (requestCode == null) { result.error("PICKER_BUSY", "Too many unfinished audio pickers", null); return }
        picker = result
        pickerCode = requestCode
        try { activity.startActivityForResult(intent, requestCode) }
        catch (_: Exception) {
            pickerCodes.consume(requestCode)
            picker = null
            pickerCode = null
            result.error("PICKER_FAILED", "The audio picker could not be opened", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (!pickerCodes.consume(requestCode)) return false
        // Consume an abandoned Activity's result without touching the live
        // picker, including when this plugin belongs to a replacement engine.
        val restored = requestCode == restoredPickerCode
        if (requestCode != pickerCode && !restored) return true
        val result = if (requestCode == pickerCode) picker else null
        if (requestCode == pickerCode) {
            picker = null
            pickerCode = null
        }
        if (restored) restoredPickerCode = null
        if (resultCode != Activity.RESULT_OK || data == null) { result?.success(false); return true }
        try {
            val accepted = enqueue("OPEN_DOCUMENT", collectUris(data, multiple = true), data.flags, recovered = restored)
            result?.success(accepted)
            if (!accepted) reportInboxFailure("INBOX_FULL")
        } catch (error: AudioOpenInboxStoreException) {
            result?.error(error.code, "The selected audio could not be saved to the inbox", null)
            reportInboxFailure("INBOX_WRITE_FAILED")
        }
        return true
    }

    private fun captureIntent(intent: Intent?, replay: Boolean, savedState: Bundle?): Boolean {
        if (intent == null) return false
        val action = intent.action
        if (action != Intent.ACTION_VIEW && action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return false
        val type = intent.type?.lowercase()
        if (type != null && !type.startsWith("audio/") && type != "application/ogg" && type != "application/x-flac") return false
        val uris = collectUris(intent, multiple = action == Intent.ACTION_SEND_MULTIPLE)
        if (uris.isEmpty()) return false
        if (replay) {
            val previous = try {
                val restored = savedState?.getString(DELIVERY)
                if (restored != null && savedState.getString(SAVED_FINGERPRINT) == fingerprint(intent)) {
                    restored
                } else intent.getStringExtra(DELIVERY)
            } catch (_: RuntimeException) { null }
            try {
                if (previous != null && synchronized(inboxLock) { store().containsDelivery(previous) }) {
                    activityBinding?.activity?.intent = validatedReplayIntent(action!!, type, uris, intent.flags, previous)
                    return true
                }
            } catch (_: AudioOpenInboxStoreException) {
                notifyPendingChanged()
                return false
            }
        }
        val delivery = UUID.randomUUID().toString()
        // Set the validated replay identity BEFORE committing the journal.
        // Saved Activity state can then carry this identity across process
        // recreation; an OS redelivery without identity cannot be deduplicated.
        activityBinding?.activity?.intent = validatedReplayIntent(action!!, type, uris, intent.flags, delivery)
        try {
            if (!enqueue(action!!, uris, intent.flags, delivery)) return false
        } catch (_: AudioOpenInboxStoreException) {
            notifyPendingChanged()
            return false
        }
        // A refused/full inbox must leave the intent eligible for a later
        // Activity replay. Never evict an unacknowledged earlier request.
        return true
    }

    private fun validatedReplayIntent(action: String, type: String?, uris: List<Uri>, grantFlags: Int, delivery: String): Intent =
        Intent(context, MainActivity::class.java).apply {
            // Do not unpack/rewrite an untrusted extras Bundle to add a marker.
            // Retain only validated local inputs and URI access flags.
            this.action = action
            setDataAndType(uris.first(), type)
            flags = grantFlags
            clipData = ClipData.newRawUri("Audio", uris.first()).also { clip ->
                uris.drop(1).forEach { clip.addItem(ClipData.Item(it)) }
            }
            putExtra(DELIVERY, delivery)
        }

    @Suppress("DEPRECATION")
    private fun collectUris(intent: Intent, multiple: Boolean): List<Uri> {
        val result = linkedSetOf<Uri>()
        fun accept(uri: Uri?) { if (uri != null && localUri(uri)) result.add(uri) }
        accept(intent.data)
        try {
            if (multiple) {
                val streams = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                    else intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
                if ((streams?.size ?: 0) > MAX_URIS) return emptyList()
                streams?.forEach(::accept)
            } else {
                val stream = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                    else intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                accept(stream)
            }
        } catch (_: RuntimeException) { /* Ignore malformed untrusted parcelables. */ }
        try { intent.clipData?.let { clip ->
            if (clip.itemCount > MAX_URIS) return emptyList()
            for (index in 0 until clip.itemCount) accept(clip.getItemAt(index).uri)
        } }
        catch (_: RuntimeException) { /* A malformed clip does not execute or coerce text. */ }
        if (result.size > MAX_URIS) return emptyList()
        return result.toList()
    }

    private fun localUri(uri: Uri): Boolean = uri.toString().length <= MAX_URI_LENGTH && when (uri.scheme) {
        "content" -> !uri.authority.isNullOrBlank() && !uri.path.isNullOrBlank() && uri.userInfo == null && uri.fragment == null
        "file" -> (uri.authority.isNullOrEmpty() || uri.authority == "localhost") && uri.path?.startsWith("/") == true && uri.query == null && uri.fragment == null
        else -> false
    }

    private fun persistedReadUris(): Set<String> = try {
        context.contentResolver.persistedUriPermissions
            .filter { it.isReadPermission }.mapTo(mutableSetOf()) { it.uri.toString() }
    } catch (_: RuntimeException) { emptySet() }

    private fun enqueue(action: String, uris: List<Uri>, flags: Int, id: String = UUID.randomUUID().toString(), recovered: Boolean = false): Boolean {
        if (uris.isEmpty() || uris.size > MAX_URIS) return false
        val granted = persistedReadUris()
        val persisted = uris.map(Uri::toString).filter { granted.contains(it) }
        // Commit admission BEFORE taking new durable grants. A full inbox or
        // failed journal write must not leak rejected documents' permissions.
        val accepted = synchronized(inboxLock) {
            store().enqueue(mapOf("id" to id, "action" to action, "uris" to uris.map(Uri::toString), "persistedUris" to persisted), recovered)
        }
        if (!accepted) return false
        for (uri in uris) {
            if (uri.scheme != "content") continue
            if ((flags and Intent.FLAG_GRANT_READ_URI_PERMISSION) != 0 &&
                (flags and Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION) != 0) {
                try { context.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
                catch (_: Exception) { /* A temporary grant remains temporary. */ }
            }
        }
        notifyPendingChanged()
        return true
    }

    private fun notifyPendingChanged() {
        try { channel?.invokeMethod("pendingChanged", null) }
        catch (_: RuntimeException) { /* A new engine can still pull the retained inbox. */ }
    }

    private fun reportInboxFailure(code: String) {
        inboxFailure = code
        sendInboxFailure()
    }

    private fun sendInboxFailure() {
        val code = inboxFailure ?: return
        val target = channel ?: return
        if (sendingFailure) return
        sendingFailure = true
        try {
            target.invokeMethod("inboxFailure", code, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    if (inboxFailure == code) inboxFailure = null
                    sendingFailure = false
                }
                override fun error(code: String, message: String?, details: Any?) { sendingFailure = false }
                override fun notImplemented() { sendingFailure = false }
            })
        } catch (_: RuntimeException) { sendingFailure = false }
    }
}

package de.tyverse.tuneberth.saf

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/** Safe for the headless storage Owner: only storage workers are initialized.
 * A foreground Activity is required solely for the writable tree picker. */
class AndroidSafMediaStorePlugin : FlutterPlugin, ActivityAware,
    MethodChannel.MethodCallHandler, PluginRegistry.ActivityResultListener {
    companion object {
        private const val CHANNEL = "de.tyverse.tuneberth/android_saf_media_store"
        private const val PICK_WRITABLE_TREE = 0x7455
    }
    private lateinit var channel: MethodChannel
    private lateinit var controller: AndroidSafMediaStoreController
    private var activityBinding: ActivityPluginBinding? = null
    private data class Picker(val operationId: String, val result: MethodChannel.Result)
    private var picker: Picker? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        controller = AndroidSafMediaStoreController(binding.applicationContext)
        channel = MethodChannel(binding.binaryMessenger, CHANNEL)
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        abandonPicker("ENGINE_DETACHED")
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
        controller.detach()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            if (call.method == "pickWritableTree") { pick(call, result); return }
            if (call.method == "cancelMediaOperation" && picker?.operationId == call.argument<String>("operationId")) {
                val pending = picker!!
                picker = null
                try { activityBinding?.activity?.finishActivity(PICK_WRITABLE_TREE) }
                catch (_: Exception) { /* The ignored picker result cannot admit provider work. */ }
                pending.result.success(null)
                result.success(null)
                return
            }
            if (!controller.handle(call, result)) result.notImplemented()
        } catch (error: Exception) {
            result.error((error as? SafStorageFailure)?.code ?: "STORE_IO_FAILED", "SAF media storage is unavailable", null)
        }
    }

    private fun pick(call: MethodCall, result: MethodChannel.Result) {
        val activity = activityBinding?.activity ?: throw SafStorageFailure("NO_ACTIVITY")
        if (picker != null) throw SafStorageFailure("PICKER_BUSY")
        val operationId = call.argument<String>("operationId")
            ?.takeIf { Regex("^[a-f0-9]{32}$").matches(it) } ?: throw SafStorageFailure("INVALID_ARGUMENT")
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
            Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION)
        val initial = call.argument<String>("initialUri")
        if (Build.VERSION.SDK_INT >= 26 && initial != null) {
            val uri = Uri.parse(initial)
            if (uri.scheme != "content" || !DocumentsContract.isTreeUri(uri)) throw SafStorageFailure("INVALID_ARGUMENT")
            intent.putExtra(DocumentsContract.EXTRA_INITIAL_URI, uri)
        }
        picker = Picker(operationId, result)
        try { activity.startActivityForResult(intent, PICK_WRITABLE_TREE) }
        catch (error: Exception) { picker = null; throw error }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != PICK_WRITABLE_TREE) return false
        val pending = picker ?: return true
        picker = null
        if (resultCode != Activity.RESULT_OK) { pending.result.success(null); return true }
        val uri = data?.data
        if (uri == null || uri.scheme != "content" || !DocumentsContract.isTreeUri(uri)) {
            pending.result.error("INVALID_STORE", "The provider returned no writable tree", null)
            return true
        }
        controller.confirmWritableTree(pending.operationId, uri.toString(), data.flags, pending.result)
        return true
    }

    private fun abandonPicker(code: String) {
        val pending = picker ?: return
        picker = null
        pending.result.error(code, "The writable folder picker was detached", null)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addActivityResultListener(this)
    }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivityForConfigChanges() {
        activityBinding?.removeActivityResultListener(this)
        activityBinding = null
    }
    override fun onDetachedFromActivity() {
        onDetachedFromActivityForConfigChanges()
        abandonPicker("ACTIVITY_DETACHED")
    }

    internal fun retainsGrant(treeUri: String): Boolean = controller.retainsGrant(treeUri)
    internal fun isManagedRoot(authority: String, documentId: String): Boolean =
        SafDocumentKey(authority, documentId) in controller.managedRootKeys()
}

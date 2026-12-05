package de.tyverse.tuneberth.owner

import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.lang.ref.WeakReference

/** UI-engine transport only. This plugin never constructs a download writer. */
class AndroidOwnerPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {
    internal val clientId: String = UUID.randomUUID().toString()
    private var channel: MethodChannel? = null
    private var context: Context? = null
    internal val attached: Boolean get() = channel != null
    private var activity: android.app.Activity? = null

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        OwnerScheduleVisibility.activity = WeakReference(binding.activity)
    }
    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivity() {
        if (OwnerScheduleVisibility.activity?.get() === activity) OwnerScheduleVisibility.activity = null
        activity = null
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "tuneberth/owner").also {
            it.setMethodCallHandler(this)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        onDetachedFromActivity()
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
        OfflineOwnerRegistry.detachClient(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val currentContext = context
        if (currentContext == null || !attached) {
            ownerUnavailable(result)
            return
        }
        try {
            when (call.method) {
                "attach" -> {
                    if (call.arguments != null) throw InvalidOwnerFrame()
                    OfflineOwnerRegistry.attach(currentContext, this, result)
                }
                "exchange" -> {
                    val frame = call.arguments as? String ?: throw InvalidOwnerFrame()
                    OfflineOwnerRegistry.exchange(this, frame, result)
                }
                "detach" -> {
                    val connectionId = call.arguments as? String ?: throw InvalidOwnerFrame()
                    if (connectionId.isEmpty() || connectionId.length > 128) throw InvalidOwnerFrame()
                    OfflineOwnerRegistry.detach(this, connectionId, result)
                }
                else -> result.notImplemented()
            }
        } catch (_: InvalidOwnerFrame) {
            invalidRequest(result)
        } catch (_: Exception) {
            // Platform errors must not expose private paths or request frames.
            ownerUnavailable(result)
        }
    }

    internal fun event(frame: String) {
        try {
            channel?.invokeMethod("event", frame)
        } catch (_: Exception) {
            // A disappearing UI messenger cannot revoke the shared owner.
        }
    }

    internal fun closed(bootId: String) {
        try {
            channel?.invokeMethod("closed", bootId)
        } catch (_: Exception) {
            // Engine detach independently releases this client's references.
        }
    }
}

internal fun invalidRequest(result: MethodChannel.Result) {
    result.error("invalid_arguments", "Invalid owner request.", null)
}

internal fun ownerUnavailable(result: MethodChannel.Result) {
    result.error("owner_unavailable", "The account and download owner is unavailable.", null)
}

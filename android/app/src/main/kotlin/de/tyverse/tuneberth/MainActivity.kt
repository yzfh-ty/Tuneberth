package de.tyverse.tuneberth

import android.content.Intent
import android.os.Bundle
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : AudioServiceActivity() {
    private var audioOpen: AndroidAudioOpenPlugin? = null
    private var audioOpenSavedState: Bundle? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        // configureFlutterEngine is called from super.onCreate. Keep the
        // system-restored receipt available only during this cold attach.
        audioOpenSavedState = savedInstanceState
        super.onCreate(savedInstanceState)
        audioOpenSavedState = null
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        audioOpen?.saveActivityDelivery(outState)
    }

    // Local file/content intents belong to the acknowledged audio inbox, not
    // Navigator routes. AudioService also consults this for its cold engine.
    override fun shouldHandleDeeplinking(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        if (!flutterEngine.plugins.has(AndroidAudioOpenPlugin::class.java)) {
            flutterEngine.plugins.add(AndroidAudioOpenPlugin())
        }
        audioOpen = flutterEngine.plugins.get(AndroidAudioOpenPlugin::class.java) as? AndroidAudioOpenPlugin
        // The Activity has attached and other plugins have finished their cold
        // initialization before the inbox receives the Activity's intent.
        audioOpen?.handleActivityIntent(intent, replay = true, savedState = audioOpenSavedState)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // In particular, audio_service has now finished setIntent(original).
        // Our validated replay intent is the final Activity.intent assignment.
        val receiver = audioOpen
        if (receiver == null) setIntent(intent)
        else receiver.handleActivityIntent(intent, replay = false)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        audioOpen = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}

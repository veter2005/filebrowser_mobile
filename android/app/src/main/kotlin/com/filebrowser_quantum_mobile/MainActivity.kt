package com.filebrowser_quantum_mobile

import com.ryanheise.audioservice.AudioServiceFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

// A FragmentActivity is required by local_auth for the biometric prompt; the
// audio_service variant shares one Flutter engine with the media service so
// Android Auto and the notification can run without this activity.
class MainActivity : AudioServiceFragmentActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        // super registers the generated plugins; skipping it loses them all.
        super.configureFlutterEngine(flutterEngine)
        LocalTreeChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        VisualizerChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
    }
}

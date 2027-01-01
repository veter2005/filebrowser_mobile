package com.filebrowser_quantum_mobile

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.media.audiofx.Visualizer
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Waveform source for the audio player's visual equalizer.
 *
 * Uses [Visualizer] on the player's own audio session, so other apps' sound
 * is not shown. That needs RECORD_AUDIO at runtime. Nothing is recorded:
 * Visualizer only reads what is being played. The spectrum is computed in
 * Dart (SpectrumAnalyzer).
 *
 * Method channel: `permission` (asks if needed), `granted`,
 * `start {session}`, `stop`.
 * Event channel: {wave: unsigned 8-bit mono PCM, rate: Hz}.
 */
class VisualizerChannel private constructor(private val activity: Activity) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        const val METHODS = "filebrowser_mobile/visualizer"
        const val EVENTS = "filebrowser_mobile/visualizer/wave"
        private const val TAG = "VisualizerChannel"
        private const val REQ = 4711

        fun register(messenger: BinaryMessenger, activity: Activity) {
            val h = VisualizerChannel(activity)
            MethodChannel(messenger, METHODS).setMethodCallHandler(h)
            EventChannel(messenger, EVENTS).setStreamHandler(h)
        }
    }

    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private var viz: Visualizer? = null
    private var session = -1

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "permission" -> {
                if (granted()) {
                    result.success(true)
                } else {
                    ActivityCompat.requestPermissions(
                        activity, arrayOf(Manifest.permission.RECORD_AUDIO), REQ
                    )
                    // The user answers asynchronously; Dart polls again.
                    result.success(false)
                }
            }
            "granted" -> result.success(granted())
            "start" -> result.success(start(call.argument<Int>("session") ?: 0))
            "stop" -> { stop(); result.success(null) }
            else -> result.notImplemented()
        }
    }

    private fun granted() = ContextCompat.checkSelfPermission(
        activity, Manifest.permission.RECORD_AUDIO
    ) == PackageManager.PERMISSION_GRANTED

    private fun start(id: Int): Boolean {
        if (!granted()) return false
        if (viz != null && session == id) return true
        stop()
        return try {
            val v = Visualizer(id)
            viz = v
            session = id
            v.enabled = false
            v.captureSize = Visualizer.getCaptureSizeRange()[1].coerceAtMost(4096)
            v.setDataCaptureListener(object : Visualizer.OnDataCaptureListener {
                override fun onWaveFormDataCapture(v: Visualizer?, w: ByteArray?, r: Int) {
                    // r is in milliHz; copy, the buffer may be reused.
                    val data = w?.copyOf() ?: return
                    main.post { sink?.success(mapOf("wave" to data, "rate" to r / 1000.0)) }
                }
                override fun onFftDataCapture(v: Visualizer?, fft: ByteArray?, r: Int) {}
            }, Visualizer.getMaxCaptureRate(), true, false)
            v.enabled = true
            true
        } catch (e: Throwable) {
            Log.w(TAG, "Visualizer unavailable", e)
            stop()
            false
        }
    }

    private fun stop() {
        try { viz?.enabled = false } catch (_: Throwable) {}
        try { viz?.release() } catch (_: Throwable) {}
        viz = null
        session = -1
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
        stop()
    }
}

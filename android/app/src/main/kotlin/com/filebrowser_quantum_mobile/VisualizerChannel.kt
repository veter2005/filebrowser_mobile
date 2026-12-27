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
import kotlin.math.hypot
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

/**
 * Spectrum for the audio player's visual equalizer.
 *
 * Uses [Visualizer] on the global output mix (session 0), because
 * video_player does not expose ExoPlayer's audio session id. That needs
 * RECORD_AUDIO at runtime; without it the Dart side falls back to a
 * decorative animation. Nothing is recorded: Visualizer only reads the
 * playback FFT.
 *
 * Method channel: `permission` -> Boolean (asks if needed), `start`, `stop`.
 * Event channel: List<Double> of [BANDS] log-spaced magnitudes in 0..1.
 */
class VisualizerChannel private constructor(private val activity: Activity) :
    MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        const val METHODS = "filebrowser_mobile/visualizer"
        const val EVENTS = "filebrowser_mobile/visualizer/fft"
        private const val TAG = "VisualizerChannel"
        private const val BANDS = 32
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
    private val smooth = DoubleArray(BANDS)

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
            "start" -> result.success(start())
            "stop" -> { stop(); result.success(null) }
            else -> result.notImplemented()
        }
    }

    private fun granted() = ContextCompat.checkSelfPermission(
        activity, Manifest.permission.RECORD_AUDIO
    ) == PackageManager.PERMISSION_GRANTED

    private fun start(): Boolean {
        if (!granted()) return false
        if (viz != null) return true
        return try {
            val v = Visualizer(0)
            v.enabled = false
            v.captureSize = Visualizer.getCaptureSizeRange()[1].coerceAtMost(1024)
            v.setDataCaptureListener(object : Visualizer.OnDataCaptureListener {
                override fun onWaveFormDataCapture(v: Visualizer?, w: ByteArray?, r: Int) {}
                override fun onFftDataCapture(v: Visualizer?, fft: ByteArray?, r: Int) {
                    if (fft != null) emit(fft)
                }
            }, min(Visualizer.getMaxCaptureRate(), 20000), false, true)
            v.enabled = true
            viz = v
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
    }

    private fun emit(fft: ByteArray) {
        val n = fft.size / 2
        if (n < 2) return
        val out = ArrayList<Double>(BANDS)
        for (b in 0 until BANDS) {
            // Log-spaced bins so bass and treble both get room.
            val lo = max(1, (n.toDouble().pow(b.toDouble() / BANDS)).toInt())
            val hi = max(lo + 1, min(n, (n.toDouble().pow((b + 1).toDouble() / BANDS)).toInt()))
            var peak = 0.0
            for (k in lo until hi) {
                val re = fft[2 * k].toDouble()
                val im = fft[2 * k + 1].toDouble()
                peak = max(peak, hypot(re, im))
            }
            val db = if (peak <= 0.0) 0.0 else 20 * log10(peak)
            val level = (db / 42.0).coerceIn(0.0, 1.0)
            // Fast attack, slow decay.
            smooth[b] = if (level > smooth[b]) level else smooth[b] * 0.82 + level * 0.18
            out.add(smooth[b])
        }
        main.post { sink?.success(out) }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
        stop()
    }
}

package com.filebrowser_quantum_mobile

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Build
import android.os.IBinder
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaSessionCompat
import android.support.v4.media.session.PlaybackStateCompat
import androidx.core.app.NotificationCompat
import androidx.media.app.NotificationCompat.MediaStyle
import androidx.media.session.MediaButtonReceiver
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Lock-screen / notification media controls for the Dart audio player.
 *
 * video_player does not expose ExoPlayer's session, so this owns a
 * [MediaSessionCompat]: Dart pushes metadata and playback state with
 * `update`, the system's transport controls come back as `command` calls
 * (play, pause, next, previous, seek). A `mediaPlayback` foreground service
 * keeps the media notification (shown on the lock screen) alive while
 * playing.
 */
class MediaSessionChannel private constructor(private val context: Context) :
    MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "filebrowser_mobile/media_session"
        const val NOTIFICATION_CHANNEL = "playback"
        const val NOTIFICATION_ID = 7301

        @Volatile
        var instance: MediaSessionChannel? = null

        fun register(messenger: BinaryMessenger, context: Context) {
            val h = MediaSessionChannel(context.applicationContext)
            h.channel = MethodChannel(messenger, CHANNEL).also { it.setMethodCallHandler(h) }
            instance = h
        }
    }

    private var channel: MethodChannel? = null
    private var session: MediaSessionCompat? = null
    private var art: Bitmap? = null
    private var artKey: Int = 0
    var notification: Notification? = null
        private set
    private var serviceRunning = false

    private fun ensureSession(): MediaSessionCompat {
        session?.let { return it }
        val s = MediaSessionCompat(context, "FileBrowserAudio")
        s.setCallback(object : MediaSessionCompat.Callback() {
            override fun onPlay() = send("play")
            override fun onPause() = send("pause")
            override fun onSkipToNext() = send("next")
            override fun onSkipToPrevious() = send("previous")
            override fun onStop() = send("pause")
            override fun onSeekTo(pos: Long) = send("seek", pos)
        })
        val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
        if (launch != null) {
            s.setSessionActivity(
                PendingIntent.getActivity(
                    context, 0, launch,
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                )
            )
        }
        s.isActive = true
        session = s
        return s
    }

    private fun send(action: String, position: Long? = null) {
        channel?.invokeMethod(
            "command",
            mapOf("action" to action, "position" to position)
        )
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "update" -> { update(call); result.success(null) }
            "stop" -> { stop(); result.success(null) }
            else -> result.notImplemented()
        }
    }

    private fun update(call: MethodCall) {
        val s = ensureSession()
        val title = call.argument<String>("title") ?: ""
        val artist = call.argument<String>("artist")
        val album = call.argument<String>("album")
        val duration = (call.argument<Number>("durationMs") ?: 0).toLong()
        val position = (call.argument<Number>("positionMs") ?: 0).toLong()
        val playing = call.argument<Boolean>("playing") ?: false
        val hasPrev = call.argument<Boolean>("hasPrevious") ?: false
        val hasNext = call.argument<Boolean>("hasNext") ?: false
        val artBytes = call.argument<ByteArray>("art")
        val key = artBytes?.contentHashCode() ?: 0
        if (key != artKey) {
            artKey = key
            art = artBytes?.let {
                try { BitmapFactory.decodeByteArray(it, 0, it.size) } catch (_: Throwable) { null }
            }
        }

        val meta = MediaMetadataCompat.Builder()
            .putString(MediaMetadataCompat.METADATA_KEY_TITLE, title)
            .putString(MediaMetadataCompat.METADATA_KEY_ARTIST, artist)
            .putString(MediaMetadataCompat.METADATA_KEY_ALBUM, album)
            .putLong(MediaMetadataCompat.METADATA_KEY_DURATION, duration)
        art?.let { meta.putBitmap(MediaMetadataCompat.METADATA_KEY_ALBUM_ART, it) }
        s.setMetadata(meta.build())

        var actions = PlaybackStateCompat.ACTION_PLAY or PlaybackStateCompat.ACTION_PAUSE or
            PlaybackStateCompat.ACTION_PLAY_PAUSE or PlaybackStateCompat.ACTION_SEEK_TO or
            PlaybackStateCompat.ACTION_STOP
        if (hasPrev) actions = actions or PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS
        if (hasNext) actions = actions or PlaybackStateCompat.ACTION_SKIP_TO_NEXT
        s.setPlaybackState(
            PlaybackStateCompat.Builder()
                .setActions(actions)
                .setState(
                    if (playing) PlaybackStateCompat.STATE_PLAYING else PlaybackStateCompat.STATE_PAUSED,
                    position, if (playing) 1f else 0f
                )
                .build()
        )

        notification = buildNotification(s, title, artist, album, playing, hasPrev, hasNext)
        if (!serviceRunning) {
            serviceRunning = true
            val i = Intent(context, MediaPlaybackService::class.java)
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(i) else context.startService(i)
        } else {
            context.getSystemService(NotificationManager::class.java)
                .notify(NOTIFICATION_ID, notification)
        }
    }

    private fun buildNotification(
        s: MediaSessionCompat, title: String, artist: String?, album: String?,
        playing: Boolean, hasPrev: Boolean, hasNext: Boolean,
    ): Notification {
        val nm = context.getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= 26 && nm.getNotificationChannel(NOTIFICATION_CHANNEL) == null) {
            nm.createNotificationChannel(
                NotificationChannel(NOTIFICATION_CHANNEL, "Playback", NotificationManager.IMPORTANCE_LOW)
                    .apply { setShowBadge(false) }
            )
        }
        fun action(icon: Int, label: String, a: Long) = NotificationCompat.Action(
            icon, label, MediaButtonReceiver.buildMediaButtonPendingIntent(context, a)
        )
        val b = NotificationCompat.Builder(context, NOTIFICATION_CHANNEL)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle(title)
            .setContentText(listOfNotNull(artist, album).joinToString(" — "))
            .setLargeIcon(art)
            .setContentIntent(s.controller.sessionActivity)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setOnlyAlertOnce(true)
            .setOngoing(playing)
            .setDeleteIntent(
                MediaButtonReceiver.buildMediaButtonPendingIntent(context, PlaybackStateCompat.ACTION_STOP)
            )
        val compact = mutableListOf<Int>()
        if (hasPrev) {
            b.addAction(action(android.R.drawable.ic_media_previous, "Previous",
                PlaybackStateCompat.ACTION_SKIP_TO_PREVIOUS))
            compact.add(compact.size)
        }
        b.addAction(
            if (playing) action(android.R.drawable.ic_media_pause, "Pause", PlaybackStateCompat.ACTION_PAUSE)
            else action(android.R.drawable.ic_media_play, "Play", PlaybackStateCompat.ACTION_PLAY)
        )
        compact.add(compact.size)
        if (hasNext) {
            b.addAction(action(android.R.drawable.ic_media_next, "Next",
                PlaybackStateCompat.ACTION_SKIP_TO_NEXT))
            compact.add(compact.size)
        }
        b.setStyle(
            MediaStyle().setMediaSession(s.sessionToken)
                .setShowActionsInCompactView(*compact.toIntArray())
        )
        return b.build()
    }

    /** Routes a media button intent (notification / headset) to the session. */
    fun handleMediaButton(intent: Intent?) {
        val s = session ?: return
        MediaButtonReceiver.handleIntent(s, intent)
    }

    fun stop() {
        session?.let {
            it.isActive = false
            it.release()
        }
        session = null
        notification = null
        if (serviceRunning) {
            serviceRunning = false
            context.stopService(Intent(context, MediaPlaybackService::class.java))
        }
        context.getSystemService(NotificationManager::class.java).cancel(NOTIFICATION_ID)
    }
}

/** Foreground service that keeps the media notification and process alive. */
class MediaPlaybackService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val ch = MediaSessionChannel.instance
        val n = ch?.notification
        if (n == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        // Always enter the foreground first: media-button intents arrive via
        // startForegroundService from MediaButtonReceiver too.
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(
                MediaSessionChannel.NOTIFICATION_ID, n,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
            )
        } else {
            startForeground(MediaSessionChannel.NOTIFICATION_ID, n)
        }
        if (intent?.action == Intent.ACTION_MEDIA_BUTTON) ch.handleMediaButton(intent)
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        MediaSessionChannel.instance?.stop()
        stopSelf()
    }
}

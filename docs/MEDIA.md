# Media playback (fork)

How video and audio playback work in this fork against Filebrowser Quantum
v2.1.0, where the code lives, and what is known to be missing.

## Server contract (Quantum v2.1.0)

| Step | Request | Notes |
| --- | --- | --- |
| View token | `GET /api/resources?path=<file>&source=<S>` → `{viewToken, …}` | Token is valid for **15 min** (`viewGrantTTL`); re-minting via the same call or `POST /api/resources/view-token?viewToken=<t>` extends it |
| Stream | `GET /api/media/stream?source=<S>&file=<p>&viewToken=<t>` + `Authorization: Bearer <jwt>` | **Range requests only**; each response capped at **4 MiB** (`maxStreamRangeBytes`); plain GET → 416 |
| Legacy | `GET /api/resources/download?…&inline=true` | For audio/video v2 returns **403** `use /media/stream for audio and video` |
| Tags | `GET /api/media/metadata?source=<S>&path=<p>[&albumArt=true]` | `{metadata:{title, artist, album, year, track, duration, albumArt(base64)}}` |

`FileBrowserClient.mediaStreamUri()` builds the stream URL. When the server
issues no `viewToken` (v1) it falls back to the legacy inline download URL.

## Pipeline

```
VideoPlayerScreen / AudioPlayerScreen
        │  VideoPlayerController.networkUrl(http://127.0.0.1:<port>/media)
        ▼
MediaStreamProxy (lib/src/api/media_stream_proxy.dart)
   ├─ serves the player: any Range, one continuous 200/206 body
   ├─ reads from the sparse cache file, waits for missing chunks
   └─ prefetch workers (6) ──► GET /api/media/stream  Range: 4 MiB chunks
        ▼
cache/media_cache/<key>.bin  (data, sparse)
cache/media_cache/<key>.map  (1 byte per 4 MiB chunk: 1 = present)
```

- **Cache key**: `host|source|file` (FNV-1a hash), without the view token, so
  a file reopened later reuses what is already on disk.
- **Read-ahead**: workers download missing chunks from the playback chunk
  forward, up to `readAheadBytes` (video 3 GiB, audio 512 MiB). They do not
  depend on the player, so they keep going while playback is paused.
- **Priority**: when the player asks for a chunk that is not cached, the
  cursor jumps there; after 20 s without a worker picking it up the request
  fetches it directly.
- **Limit**: on `close()` the cache directory is trimmed LRU (by mtime) to
  `cacheLimitBytes` (8 GiB), never deleting the file being closed.
- **UI**: the video player shows `Cache <cached> / <total> GB` in the app bar.

## Audio player

`lib/src/ui/audio_player_screen.dart`, opened for `ResourceActivation.playAudio`
(`mp3 m4a aac wav flac ogg oga opus wma aiff alac`).

- **Playlist**: all audio files of the current folder in on-screen order;
  tap to switch, previous/next, auto-advance when a track ends.
- **Tags/cover**: tags for the list are fetched without art, three at a time;
  the cover is fetched for the current track only. File names are used when
  tags are missing.
- **Visualizer**: `VisualizerChannel.kt` runs `android.media.audiofx.Visualizer`
  on session 0 (video_player does not expose ExoPlayer's session id) and
  streams 32 log-spaced FFT bands. It needs `RECORD_AUDIO`; nothing is recorded.
  If the permission is denied or Visualizer fails, the bars animate decoratively.
- **Lock screen / notification**: `MediaSessionChannel.kt` owns a
  `MediaSessionCompat` and a `MediaStyle` notification kept by
  `MediaPlaybackService` (`foregroundServiceType="mediaPlayback"`). Dart pushes
  `update` (title, artist, album, art, duration, position, playing,
  hasPrevious, hasNext) on change or every 5 s; transport controls come back as
  `command` (`play`, `pause`, `next`, `previous`, `seek`). Closing the player
  calls `stop`, which removes the notification and stops the service.

## Native channels

| Channel | Direction | Methods / events |
| --- | --- | --- |
| `filebrowser_mobile/visualizer` | Dart → Kotlin | `permission`, `granted`, `start`, `stop` |
| `filebrowser_mobile/visualizer/fft` | Kotlin → Dart (events) | `List<double>` of 32 bands, 0..1 |
| `filebrowser_mobile/media_session` | both | Dart → `update`, `stop`; Kotlin → `command {action, position}` |

Manifest additions: `RECORD_AUDIO`, `MODIFY_AUDIO_SETTINGS`,
`FOREGROUND_SERVICE_MEDIA_PLAYBACK`, `MediaPlaybackService`,
`androidx.media.session.MediaButtonReceiver`. Gradle: `androidx.core:core-ktx`,
`androidx.media:media`.

## Builds and device testing

- `.github/workflows/build-apk.yml`: `flutter analyze` (strict), unit tests,
  `flutter build apk --debug`, artifact `app-debug`. Runs on pushes to `main`
  and `fix/**`.
- Debug builds are signed with `android/app/debug.keystore` (public
  `android`/`android` credentials, debug only) so each artifact installs as an
  update: `adb install -r app-debug.apk`.
- Useful checks on a device:
  - `adb logcat | grep -E "ExoPlayer|Response code"` — stream errors
    (403 = token/legacy URL, 416 = no Range, i.e. proxy bypassed);
  - `adb shell dumpsys media_session` — session state and position;
  - `adb shell dumpsys notification --noredact | grep -A4 filebrowser` —
    media notification.

## Known issues

See the review for details; highest impact first.

1. **View token expiry**: the proxy keeps the token from `mediaStreamUri()`;
   after 15 min new chunk requests get 403, so long pauses and long films stop
   once the cached part runs out.
2. **JWT expiry**: the proxy copies `Authorization` at start; after the
   server's token lifetime (default 2 h) chunk requests get 401.
3. **Cache size while playing**: trimming runs only on close and skips the open
   file; watching a whole large file stores all of it. Free space is not
   checked.
4. **Loopback access**: the proxy accepts any request on its port; other apps
   on the device could read the stream. A secret path segment is needed.
5. **Media button with the player closed**: `MediaPlaybackService` stops without
   `startForeground()` when there is no notification, which can crash on
   Android 8+.
6. **Search on v1**: `scope=<source>:<path>` is v2 syntax; v1 is untested.
7. **Visualizer**: session 0 is deprecated; `RECORD_AUDIO` would need
   justification for Google Play.
8. No tests for the proxy, cache, audio player or session; CI integration tests
   still run against Quantum v1.4.0. `targetSdk` is 36.

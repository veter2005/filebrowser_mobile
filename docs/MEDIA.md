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
        │  VideoPlayerController.networkUrl(http://127.0.0.1:<port>/media/<secret>)
        ▼
MediaStreamProxy (lib/src/api/media_stream_proxy.dart)
   ├─ serves the player: any Range, one continuous 200/206 body
   ├─ reads chunk files, waits for missing chunks
   ├─ URL provider: current viewToken, refreshed every 10 min and on 401/403
   ├─ headers provider: JWT renewed before expiry
   └─ prefetch workers (6) ──► GET /api/media/stream  Range: 4 MiB chunks
        ▼
cache/media_cache/<key>/<index>.c   (one file per 4 MiB chunk)
```

- **Cache key** (`mediaCacheKey`): host, source, path, size and date, without
  the view token. A reopened file reuses what is on disk; a file replaced on the
  server does not.
- **Read-ahead**: workers download missing chunks from the playback chunk
  forward, up to `readAheadBytes` (video 3 GiB, audio 512 MiB). They do not
  depend on the player, so they keep going while playback is paused.
- **Priority**: when the player asks for a chunk that is not cached, the
  cursor jumps there; after 20 s without a worker picking it up the request
  fetches it directly.
- **Credentials**: the proxy never holds a fixed token. Every upstream
  request asks `FileBrowserClient.mediaStreamUrlProvider()` for the current URL
  and `freshAuthHeaders()` for the JWT (renewed by `renewIfNeeded()`). The view
  token is re-minted every 10 min (it lives 15 min) and on any 401/403, after
  which the request is retried once.
- **Limit**: after each stored chunk the whole cache is kept under
  `cacheLimitBytes` (8 GiB): other files are removed first (least recently used
  directory first), then chunks of the current file more than two chunks behind
  the playback position. Read-ahead is capped at half the limit. Free disk space
  is not checked separately.
- **Isolation**: the loopback URL contains a random 128-bit path secret; any
  other path gets 404, so other apps on the device cannot read the stream.
- **UI**: the video player shows `Cache <cached> / <total> GB` in the app bar.

## Audio

Playback lives in `FbAudioHandler` (`lib/src/media/audio_handler.dart`,
`audio_service` + `just_audio`), created in `main()` before any UI. The player
screen, the mini player, the notification, the lock screen and Android Auto are
all clients of it, so closing the screen does not stop the music.

- **Queue**: the audio files of the folder; next/previous, auto-advance,
  shuffle, repeat one/all. Each track gets its own `MediaStreamProxy`.
- **Tags/cover**: tags are fetched without art, three at a time; the cover only
  for the current track. File names are used when tags are missing.
- **Resume and Recent**: kept per source in `SharedPreferences`, position saved
  every 5 s, up to 15 recent folders.
- **Play with an empty queue** (headset button, car, possibly a cold start)
  continues the last track, or stops the service when the app is locked or has
  no history. Otherwise an empty foreground notification stays.
- **Search** for the car: v2 returns paths without a leading slash, while
  listings have one; `searchItems()` normalises them. Queries under three
  characters are answered with 400, so they are not sent.
- **After `stop()`** the proxy is closed and the old source is dead; `play()`
  loads the track again.

### Visual equalizer

48 bars with peak marks, the same maths as the Tizen TV client.
`VisualizerChannel.kt` captures the waveform of the player's own audio session;
`SpectrumAnalyzer` (`spectrum.dart`) does the FFT and the animation;
`SpectrumView` draws it. Android requires `RECORD_AUDIO` for this; nothing is
recorded. Without the permission the view offers to grant it, and music plays
as usual.

It only displays. An equalizer that changes the sound was tried and removed
because it stopped playback.

| Channel | Direction | Payload |
| --- | --- | --- |
| `filebrowser_mobile/visualizer` | Dart → Kotlin | `permission`, `granted`, `start {session}`, `stop` |
| `filebrowser_mobile/visualizer/wave` | Kotlin → Dart (events) | `{wave: unsigned 8-bit mono PCM, rate: Hz}` |

## Photo and video viewers

- **Orientation** (`orientation.dart`): auto (by aspect ratio), landscape,
  portrait, sensor; the choice is stored separately for photos and videos.
  `MediaViewers` counts open viewers, because the next video opens before the
  previous one is disposed; defaults return when the last one closes.
- **Video**: chewie's own full screen is off, since it would fight the
  orientation logic. In landscape the app bar is replaced by overlay buttons.
  Double tap seeks 10 s; vertical drag sets brightness (left) or volume
  (right). The next video of the folder starts automatically.
- **Photo rotation**: a button or a two-finger twist, in quarter turns. Call
  `refitPhoto()` after every turn. `PhotoViewController.reset()` alone leaves
  photo_view's scale state at "zoomed out", and it then ignores later changes
  of the photo or screen size. `test/photo_refit_test.dart` covers the phone
  and the car case.

- **Photo source**: the server's large preview; if it fails (HEIC on a server
  without ffmpeg), the original, decoded by Android at up to 4096 px. The grid
  does not fall back, it shows the file name.
- **Photo scale** is `photoFit`, slightly under "contained": at exactly
  contained, rounding could make the first swipe a pan instead of a page turn.

## Builds and device testing

- CI `integration` job boots Quantum **v2.1.0** (`tool/serve.sh`, seeded
  9 MiB `Music/tone.flac`) and runs `test/integration/*`, including
  `quantum_v2_media_test.dart` (stream URL, range-only 416, proxy whole-file
  read, token refresh, metadata, search).

- `.github/workflows/build-apk.yml`: `flutter analyze` (strict), unit tests,
  debug APKs of both packages in the artifact `app-debug`. Runs on pushes to
  `main` and `fix/**`, or by hand.
- Debug builds are signed with `android/app/debug.keystore` (public
  `android`/`android` credentials, debug only) so each artifact installs as an
  update with `adb install -r`. Head-unit testing is in
  [ANDROID_AUTO.md](ANDROID_AUTO.md).
- Useful checks on a device:
  - `adb logcat | grep -E "ExoPlayer|Response code"` — stream errors
    (403 = token/legacy URL, 416 = no Range, i.e. proxy bypassed);
  - `adb shell dumpsys media_session` — session state and position;
  - `adb shell dumpsys notification --noredact | grep -A4 filebrowser` —
    media notification.

## Known issues

Highest impact first.

Fixed: view token and JWT expiry, cache size while playing, loopback access
(see above). `test/media_stream_proxy_test.dart` covers them against a fake
range-only v2 server.

1. **Not tested**: a real car, and a spoken query through Google Assistant. The
   command it sends (`playFromSearch`) is tested on a phone.
2. **No thumbnails for HEIC** in the grid when the server has no ffmpeg.
3. **Search on v1**: `scope=<source>:<path>` is v2 syntax; v1 is untested.
4. **`RECORD_AUDIO`** would need justification for Google Play.
5. Tests cover the audio helpers (IDs, browse items, recent list, spectrum), not
   playback or the media session. `targetSdk` is 36.

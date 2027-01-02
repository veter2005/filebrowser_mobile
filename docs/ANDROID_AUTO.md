# Android Auto

## Two packages

| | Quantum Files | Quantum Music |
| --- | --- | --- |
| Package | `com.filebrowser_quantum_mobile` | `com.filebrowser_quantum_mobile.music` |
| Build | `flutter build apk` | `flutter build apk -P carMusic=true` |
| Overlay | `android/app/src/carFiles` | `android/app/src/carMusic` |
| Car role | parked app, `CAR_LAUNCHER` on `MainActivity` | media app, `com.google.android.gms.car.application` |
| In the car | whole app: files, photos, video; parked only | folders, queue, Recent; also while driving |
| Share-into-app | yes | no |

Both builds write `build/app/outputs/flutter-apk/app-debug.apk`, so copy the
first before building the second. `build-apk.yml` uploads both in the
`app-debug` artifact as `quantum-files.apk` and `quantum-music.apk`.

Why two: with both roles in one package Android Auto drops the parked activity
and logs `Skipping ... due to a conflicting driving optimized app`.

Each package has its own storage, so its own login, resume point and history.

## Platform limits

- Google calls the Android Auto
  [video category a beta](https://developer.android.com/training/cars/parked/video).
  [Video while parked](https://support.google.com/androidauto/answer/19093605?hl=en)
  needs Android 17 and a supported car. Only the DHU has been tested so far.
- When the car starts moving, Android Auto closes the parked app. Video pauses;
  after reopening, the app is where it was left.
- Google also describes
  [audio while driving](https://developer.android.com/training/cars/parked/video)
  for video apps, limited to early access partners. It is not implemented.
- Sideloaded builds need "Unknown sources" in Android Auto's developer settings.

## Quantum Music: browsing

`FbAudioHandler` (`lib/src/media/audio_handler.dart`) is the media browser.

- Root tabs: the current source, and Recent once something has been played.
  Android Auto hides playable items at the root, which is why "Continue" is
  inside Recent.
- IDs (`media_ids.dart`): `dir:<path>`, `file:<path>`, `resume`, `recents`,
  `locked`.
- `AuthController` attaches the client only while the app is unlocked. Without
  it the car shows "Open Quantum Music on the phone".
- While a track is being replaced the handler reports `loading` instead of the
  player's brief stop. Reporting the stop makes Android Auto leave its player
  screen.

## Car screen layout

- The system bar covers about 80 px on the left and is reported as
  `MediaQuery` padding. Grids and viewers must apply the horizontal padding.
- The screen never turns. `setPreferredOrientations` has no effect there, so a
  rotated photo must be refitted without relying on a new screen size.
- The biometric prompt appears on the phone, not in the car.

## Testing with the Desktop Head Unit

Needs a phone with USB debugging, Android Auto developer mode with the head
unit server started, and the DHU from the SDK (`extras/google/auto`).

```bash
adb forward tcp:5277 tcp:5277
./desktop-head-unit --adb=5277
```

DHU console commands used here:

| Command | Effect |
| --- | --- |
| `tap X Y` | touch the car screen |
| `screenshot FILE` | save the car screen |
| `restrict all` / `restrict none` | simulate driving / parked |
| `quit` | disconnect |

Against a local server instead of a real one:

```bash
FB_TEST_PORT=18080 ./tool/serve.sh run     # admin / admin12345
adb reverse tcp:18080 tcp:18080            # in the app: http://localhost:18080
```

`serve.sh` seeds no playable media. Put real photos, videos and tracks into
`.quantum-test/fbdata`.

What to check:

- **Files**: grid clear of the side bar; a photo fits in all four rotations;
  swipe and full screen; a landscape and a portrait video; `restrict all`
  closes the app, and reopening it after `restrict none` restores the screen.
- **Music**: folders open, a track plays, and it keeps playing after
  `restrict all`.
- **Phone**: the same photo in all four rotations, and three grid columns in
  portrait.
- **Log**: `adb logcat -d | grep -E "E flutter|FATAL|ExoPlaybackException"` is
  empty.

Pitfalls:

- A newly installed package shows up only after the DHU reconnects.
- If the DHU stops after printing its version, start it again.
- After reinstalling or clearing an app with the DHU connected, its first
  launch may be blocked (`BlockedAppStreamingActivity` in the log). Open it
  again.
- The button at the bottom left toggles: from a full-screen app it opens the
  dashboard, from the dashboard the app list. Take a screenshot before tapping,
  or the tap lands on the map's destinations.
- `uiautomator dump` sees only the phone screen and fails while the equalizer
  or a video is moving. For the car use screenshots.
  `adb shell input -d <display>` types into the car app; the display id is in
  `dumpsys activity activities` and changes with every connection.
- Installing over a running app restarts it locked. Someone has to confirm the
  fingerprint or PIN on the phone.
- To test without the owner's login, temporarily set
  `applicationIdSuffix = ".phototest"` in `build.gradle.kts`, install that
  copy, then revert the edit and uninstall it.
- The phone may be in use. Before each `input tap` or `input text`, check that
  the expected app is in front; otherwise the input lands in another app.
- DHU screenshots of the launcher show the map with the phone's location. Crop
  it before sharing.

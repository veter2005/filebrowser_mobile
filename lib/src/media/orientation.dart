import 'package:flutter/services.dart';

/// How a media viewer picks the screen orientation.
enum OrientationMode {
  /// Follow the content: landscape video/photo → landscape (either side),
  /// portrait → portrait; square content follows the sensor.
  auto,

  /// Lock to landscape (either side, by sensor).
  landscape,

  /// Lock to portrait.
  portrait,

  /// Free rotation by the sensor, ignoring the content.
  sensor;

  OrientationMode get next =>
      OrientationMode.values[(index + 1) % OrientationMode.values.length];
}

const _landscape = [
  DeviceOrientation.landscapeLeft,
  DeviceOrientation.landscapeRight,
];
const _portrait = [DeviceOrientation.portraitUp];
const _all = [
  DeviceOrientation.portraitUp,
  DeviceOrientation.landscapeLeft,
  DeviceOrientation.landscapeRight,
];

/// Orientations to allow for [mode] and content [aspectRatio] (w/h; 0 when
/// unknown).
List<DeviceOrientation> orientationsFor(OrientationMode mode, double aspectRatio) {
  switch (mode) {
    case OrientationMode.landscape:
      return _landscape;
    case OrientationMode.portrait:
      return _portrait;
    case OrientationMode.sensor:
      return _all;
    case OrientationMode.auto:
      if (aspectRatio <= 0) return _all;
      if (aspectRatio > 1.05) return _landscape;
      if (aspectRatio < 0.95) return _portrait;
      return _all;
  }
}

/// Open media viewers. One viewer can replace another (next video), and the
/// old one is disposed only after the new one has set its orientation, so the
/// app-wide defaults are restored when the last viewer closes.
abstract final class MediaViewers {
  static int _open = 0;

  static void enter() => _open++;

  static Future<void> leave() async {
    if (--_open > 0) return;
    await SystemChrome.setPreferredOrientations(const []);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
}

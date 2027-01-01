import 'package:filebrowser_mobile/src/media/orientation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('auto follows the content aspect ratio', () {
    expect(orientationsFor(OrientationMode.auto, 16 / 9),
        [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
    expect(orientationsFor(OrientationMode.auto, 9 / 16),
        [DeviceOrientation.portraitUp]);
    expect(orientationsFor(OrientationMode.auto, 1), hasLength(3));
    expect(orientationsFor(OrientationMode.auto, 0), hasLength(3));
  });

  test('locks ignore the content', () {
    expect(orientationsFor(OrientationMode.portrait, 16 / 9),
        [DeviceOrientation.portraitUp]);
    expect(orientationsFor(OrientationMode.landscape, 9 / 16), hasLength(2));
    expect(orientationsFor(OrientationMode.sensor, 16 / 9), hasLength(3));
  });

  test('mode cycles through all values', () {
    var m = OrientationMode.auto;
    final seen = <OrientationMode>{};
    for (var i = 0; i < OrientationMode.values.length; i++) {
      seen.add(m);
      m = m.next;
    }
    expect(seen, OrientationMode.values.toSet());
    expect(m, OrientationMode.auto);
  });

  testWidgets('defaults are restored only when the last viewer closes',
      (tester) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      calls.add(call.method);
      return null;
    });
    MediaViewers.enter(); // first video
    MediaViewers.enter(); // replaced by the next one
    await MediaViewers.leave();
    expect(calls, isEmpty);
    await MediaViewers.leave();
    expect(calls, contains('SystemChrome.setPreferredOrientations'));
  });
}

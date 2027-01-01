import 'dart:math' as math;
import 'dart:typed_data';

import 'package:filebrowser_mobile/src/media/spectrum.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _sine(double hz, {double amp = 100, double rate = 48000}) =>
    Uint8List.fromList([
      for (var i = 0; i < 1024; i++)
        (128 + amp * math.sin(2 * math.pi * hz * i / rate)).round()
    ]);

int _loudest(List<double> v) => v.indexOf(v.reduce(math.max));

void main() {
  test('a tone lights up the bar of its frequency', () {
    for (final hz in [200.0, 1000.0, 5000.0]) {
      final expected = (48 * math.log(hz / 40) / math.log(250)).floor();
      final db = SpectrumAnalyzer().bandsDb(_sine(hz), 48000);
      expect(_loudest(db), closeTo(expected, 1), reason: '$hz Hz');
    }
  });

  test('silence keeps the bars down', () {
    final a = SpectrumAnalyzer()
      ..addWaveform(Uint8List(1024)..fillRange(0, 1024, 128), 48000);
    expect(a.tick(1 / 60), isFalse);
    expect(a.levels.every((l) => l == 0), isTrue);
  });

  test('bars rise fast, fall slower, peaks fall slowest, then settle', () {
    final a = SpectrumAnalyzer()..addWaveform(_sine(1000), 48000);
    for (var i = 0; i < 10; i++) {
      a.tick(1 / 60);
    }
    final k = _loudest(a.levels);
    expect(a.levels[k], greaterThan(0.95));
    a.silence();
    for (var i = 0; i < 20; i++) {
      a.tick(1 / 60);
    }
    expect(a.levels[k], inExclusiveRange(0.2, 0.6));
    expect(a.peaks[k], greaterThan(a.levels[k]));
    for (var i = 0; i < 300; i++) {
      a.tick(1 / 60);
    }
    expect(a.tick(1 / 60), isFalse);
  });
}

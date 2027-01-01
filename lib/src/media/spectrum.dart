import 'dart:math' as math;
import 'dart:typed_data';

/// Spectrum maths of the visual equalizer, matching the Tizen client
/// (filebrowser-tizen js/visualizer.js) so both look the same.
class SpectrumAnalyzer {
  static const bars = 48;
  static const _low = 40.0, _high = 10000.0;
  static const _rangeDb = 45.0;

  /// Zero-padded FFT size: a phone capture is only ~1024 samples, padding
  /// interpolates the bass bands that would otherwise share one bin.
  static const _n = 4096;

  final levels = Float64List(bars);
  final peaks = Float64List(bars);
  final _target = Float64List(bars);
  double _ref = -45;
  final _re = Float64List(_n), _im = Float64List(_n);

  static final _cos = Float64List.fromList(
      [for (var i = 0; i < _n ~/ 2; i++) math.cos(2 * math.pi * i / _n)]);
  static final _sin = Float64List.fromList(
      [for (var i = 0; i < _n ~/ 2; i++) math.sin(2 * math.pi * i / _n)]);

  /// Feeds one capture of unsigned 8-bit mono PCM at [rate] Hz.
  void addWaveform(Uint8List wave, double rate) {
    final db = bandsDb(wave, rate);
    // Adapts to quiet recordings. -0.03 per 60 Hz frame on the TV; captures
    // arrive at about 20 Hz.
    _ref = math.max(-45, math.max(_ref - 0.09, db.reduce(math.max)));
    for (var k = 0; k < bars; k++) {
      _target[k] = ((db[k] - _ref + _rangeDb) / _rangeDb).clamp(0.0, 1.0);
    }
  }

  /// Lets the bars fall (paused, stopped or no data).
  void silence() => _target.fillRange(0, bars, 0);

  /// Advances the animation by [dt] seconds. Returns false once settled.
  bool tick(double dt) {
    final f = math.min(dt, 0.1) * 60; // TV constants are per 60 Hz frame
    final attack = 1 - math.pow(0.4, f);
    var moving = false;
    for (var k = 0; k < bars; k++) {
      final old = levels[k], oldPeak = peaks[k], t = _target[k];
      levels[k] = t > old ? old + (t - old) * attack : math.max(t, old - 0.03 * f);
      peaks[k] = math.max(levels[k], oldPeak - 0.007 * f);
      if (levels[k] != old || peaks[k] != oldPeak) moving = true;
    }
    return moving;
  }

  /// Loudness of every band in dB; highs are raised by 3 dB/octave because
  /// music has less energy there.
  Float64List bandsDb(Uint8List wave, double rate) {
    final len = math.min(wave.length, _n);
    var mean = 0.0;
    for (var i = 0; i < len; i++) {
      mean += wave[i];
    }
    mean = len == 0 ? 128 : mean / len;
    _re.fillRange(0, _n, 0);
    _im.fillRange(0, _n, 0);
    for (var i = 0; i < len; i++) {
      final window = 0.5 - 0.5 * math.cos(2 * math.pi * i / len);
      _re[i] = (wave[i] - mean) / 128 * window;
    }
    _fft();
    final out = Float64List(bars);
    final norm = 20 * math.log(math.max(len, 4) / 4) / math.ln10;
    for (var k = 0; k < bars; k++) {
      final f1 = _low * math.pow(_high / _low, k / bars);
      final f2 = _low * math.pow(_high / _low, (k + 1) / bars);
      final b1 = (f1 * _n / rate).round().clamp(1, _n ~/ 2 - 1);
      final b2 = math.min(_n ~/ 2, math.max(b1 + 1, (f2 * _n / rate).round()));
      var top = 1e-9;
      for (var b = b1; b < b2; b++) {
        top = math.max(top, _re[b] * _re[b] + _im[b] * _im[b]);
      }
      out[k] = 10 * math.log(top) / math.ln10 -
          norm +
          3 * math.max(0, math.log(f1 / 200) / math.ln2);
    }
    return out;
  }

  void _fft() {
    for (var i = 1, j = 0; i < _n; i++) {
      var bit = _n >> 1;
      for (; j & bit != 0; bit >>= 1) {
        j ^= bit;
      }
      j ^= bit;
      if (i < j) {
        final r = _re[i], m = _im[i];
        _re[i] = _re[j];
        _im[i] = _im[j];
        _re[j] = r;
        _im[j] = m;
      }
    }
    for (var size = 2; size <= _n; size *= 2) {
      final half = size ~/ 2, step = _n ~/ size;
      for (var i = 0; i < _n; i += size) {
        for (var j = 0; j < half; j++) {
          final a = i + j, b = a + half;
          final c = _cos[j * step], s = _sin[j * step];
          final tr = _re[b] * c + _im[b] * s, ti = _im[b] * c - _re[b] * s;
          _re[b] = _re[a] - tr;
          _im[b] = _im[a] - ti;
          _re[a] += tr;
          _im[a] += ti;
        }
      }
    }
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../media/audio_handler.dart';
import '../media/spectrum.dart';

/// Visual equalizer of the music player: the same 48 coloured bars with peak
/// marks as on the TV client, drawn from the sound being played.
///
/// Android exposes the player's waveform only with RECORD_AUDIO; without it
/// the view says so instead of faking an animation.
class SpectrumView extends StatefulWidget {
  const SpectrumView({super.key, required this.audio});

  final FbAudioHandler audio;

  @override
  State<SpectrumView> createState() => _SpectrumViewState();
}

class _SpectrumViewState extends State<SpectrumView>
    with SingleTickerProviderStateMixin {
  static const _methods = MethodChannel('filebrowser_mobile/visualizer');
  static const _events = EventChannel('filebrowser_mobile/visualizer/wave');

  final _analyzer = SpectrumAnalyzer();
  final _repaint = ValueNotifier<int>(0);
  late final Ticker _ticker;
  late final AppLifecycleListener _lifecycle;
  final _subs = <StreamSubscription<dynamic>>[];
  Duration _last = Duration.zero;
  int? _session;
  bool _playing = false;
  bool _visible = true;
  bool _granted = true;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((now) {
      final dt = (now - _last).inMicroseconds / 1e6;
      _last = now;
      if (_analyzer.tick(dt)) _repaint.value++;
    });
    unawaited(_ticker.start());
    _lifecycle = AppLifecycleListener(
      onHide: () {
        _visible = false;
        unawaited(_stop());
      },
      onShow: () {
        _visible = true;
      },
      // Also fires after the permission dialog closes.
      onResume: () => unawaited(_start()),
    );
    _subs
      ..add(_events.receiveBroadcastStream().listen((e) {
        if (!_playing || e is! Map) return;
        _analyzer.addWaveform(
            e['wave'] as Uint8List, (e['rate'] as num).toDouble());
      }, onError: (_) {}))
      ..add(widget.audio.playbackState.listen((s) {
        _playing = s.playing;
        if (!_playing) _analyzer.silence();
      }))
      ..add(widget.audio.androidAudioSessionIdStream.listen((id) {
        _session = id;
        unawaited(_start());
      }));
    unawaited(_requestPermission());
  }

  Future<void> _requestPermission() async {
    try {
      await _methods.invokeMethod<bool>('permission');
    } catch (_) {}
  }

  Future<void> _start() async {
    try {
      final granted = await _methods.invokeMethod<bool>('granted') ?? false;
      if (!mounted) return;
      if (granted != _granted) setState(() => _granted = granted);
      final id = _session;
      if (granted && _visible && id != null) {
        await _methods.invokeMethod<bool>('start', {'session': id});
      }
    } catch (_) {
      // No visualizer on this platform: music plays without the bars.
    }
  }

  Future<void> _stop() async {
    try {
      await _methods.invokeMethod<void>('stop');
    } catch (_) {}
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    unawaited(_stop());
    _lifecycle.dispose();
    _ticker.dispose();
    _repaint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_granted) {
      return Center(
        child: TextButton.icon(
          icon: const Icon(Icons.graphic_eq),
          label: const Text(
              'Allow microphone access to show the spectrum. Nothing is recorded.'),
          onPressed: () => unawaited(_requestPermission()),
        ),
      );
    }
    return RepaintBoundary(
      child: CustomPaint(
        size: Size.infinite,
        painter: SpectrumPainter(
            _analyzer, Theme.of(context).colorScheme.onSurface, _repaint),
      ),
    );
  }
}

/// Blue-to-pink bars with falling peak marks.
class SpectrumPainter extends CustomPainter {
  SpectrumPainter(this.analyzer, this.peakColor, Listenable repaint)
      : super(repaint: repaint);

  final SpectrumAnalyzer analyzer;
  final Color peakColor;

  @override
  void paint(Canvas canvas, Size size) {
    const bars = SpectrumAnalyzer.bars;
    final cell = size.width / bars, gap = cell / 6;
    final area = size.height - 6; // room for the peak mark above a full bar
    final paint = Paint();
    final peakPaint = Paint()..color = peakColor.withValues(alpha: 0.75);
    for (var k = 0; k < bars; k++) {
      final x = k * cell + gap, w = cell - 2 * gap;
      final h = analyzer.levels[k] * area + 2;
      paint.color = HSLColor.fromAHSL(1, 207 + k * 1.6, 0.9, 0.58).toColor();
      canvas.drawRect(Rect.fromLTWH(x, size.height - h, w, h), paint);
      final p = analyzer.peaks[k];
      if (p > 0.01) {
        canvas.drawRect(
            Rect.fromLTWH(x, size.height - p * area - 6, w, 2), peakPaint);
      }
    }
  }

  @override
  bool shouldRepaint(SpectrumPainter old) => old.peakColor != peakColor;
}

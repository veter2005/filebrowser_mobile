import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../api/models.dart';
import '../media/audio_handler.dart';
import 'equalizer_screen.dart';

/// In-app view of the background audio player ([FbAudioHandler]): cover,
/// tags, spectrum, transport and the queue. Playback keeps going after this
/// screen is closed (notification, lock screen, Android Auto).
class AudioPlayerScreen extends StatefulWidget {
  const AudioPlayerScreen({super.key});

  /// Starts [tracks] at [initial] and opens the player.
  static Future<void> open(
      BuildContext context, List<FbResource> tracks, int initial) {
    final audio = context.read<FbAudioHandler>();
    unawaited(audio.playTracks(tracks, initial));
    return Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const AudioPlayerScreen()));
  }

  @override
  State<AudioPlayerScreen> createState() => _AudioPlayerScreenState();
}

class _AudioPlayerScreenState extends State<AudioPlayerScreen> {
  final _spectrum = _Spectrum();
  final _listController = ScrollController();
  late final FbAudioHandler _audio = context.read<FbAudioHandler>();
  final _subs = <StreamSubscription<dynamic>>[];
  int _lastIndex = -1;

  @override
  void initState() {
    super.initState();
    unawaited(_spectrum.start());
    _subs.add(_audio.playbackState.listen((s) {
      _spectrum.playing = s.playing;
      final i = s.queueIndex ?? 0;
      if (i != _lastIndex) {
        _lastIndex = i;
        _scrollToCurrent(i);
      }
    }));
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _spectrum.dispose();
    _listController.dispose();
    super.dispose();
  }

  void _scrollToCurrent(int i) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_listController.hasClients) return;
      final target = (i * 56.0 - 56)
          .clamp(0.0, _listController.position.maxScrollExtent);
      unawaited(_listController.animateTo(target,
          duration: const Duration(milliseconds: 250), curve: Curves.easeOut));
    });
  }

  static String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return StreamBuilder<List<MediaItem>>(
      stream: _audio.queue,
      builder: (context, qSnap) {
        final queue = qSnap.data ?? const <MediaItem>[];
        return StreamBuilder<PlaybackState>(
          stream: _audio.playbackState,
          builder: (context, sSnap) {
            final state = sSnap.data ?? PlaybackState();
            final index = math.min(
                math.max(0, state.queueIndex ?? 0), math.max(0, queue.length - 1));
            final item = queue.isEmpty ? null : queue[index];
            final loading = state.processingState ==
                    AudioProcessingState.loading ||
                state.processingState == AudioProcessingState.buffering;
            return Scaffold(
              appBar: AppBar(
                title: Text(queue.isEmpty ? '' : '${index + 1} / ${queue.length}'),
                actions: [
                  IconButton(
                    tooltip: 'Equalizer',
                    icon: const Icon(Icons.equalizer),
                    onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                            builder: (_) => const EqualizerScreen())),
                  ),
                ],
              ),
              body: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: SizedBox(
                            width: 112,
                            height: 112,
                            child: item?.artUri?.scheme == 'file'
                                ? Image.file(File.fromUri(item!.artUri!),
                                    fit: BoxFit.cover, gaplessPlayback: true)
                                : ColoredBox(
                                    color: scheme.surfaceContainerHighest,
                                    child: Icon(Icons.album,
                                        size: 64,
                                        color: scheme.onSurfaceVariant)),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(item?.title ?? '',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.titleLarge),
                              if (item?.artist != null)
                                Text(item!.artist!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: text.titleSmall),
                              if (item?.album != null)
                                Text(item!.album!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: text.bodySmall?.copyWith(
                                        color: scheme.onSurfaceVariant)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(
                    height: 110,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 12),
                      child: AnimatedBuilder(
                        animation: _spectrum,
                        builder: (_, __) => CustomPaint(
                          size: Size.infinite,
                          painter: _BarsPainter(
                              _spectrum.bands, scheme.primary, scheme.tertiary),
                        ),
                      ),
                    ),
                  ),
                  if (state.processingState == AudioProcessingState.error)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text(state.errorMessage ?? 'Playback error',
                          style: TextStyle(color: scheme.error), maxLines: 3),
                    ),
                  StreamBuilder<Duration>(
                    stream: _audio.player.positionStream,
                    builder: (context, pSnap) {
                      final pos = pSnap.data ?? Duration.zero;
                      final dur = item?.duration ?? Duration.zero;
                      return Column(children: [
                        Slider(
                          value: dur.inMilliseconds == 0
                              ? 0
                              : pos.inMilliseconds
                                  .clamp(0, dur.inMilliseconds)
                                  .toDouble(),
                          max: math.max(1, dur.inMilliseconds).toDouble(),
                          onChanged: dur == Duration.zero
                              ? null
                              : (x) => _audio
                                  .seek(Duration(milliseconds: x.toInt())),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [Text(_fmt(pos)), Text(_fmt(dur))],
                          ),
                        ),
                      ]);
                    },
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton(
                        iconSize: 40,
                        tooltip: 'Previous',
                        icon: const Icon(Icons.skip_previous),
                        onPressed: queue.isEmpty ? null : _audio.skipToPrevious,
                      ),
                      const SizedBox(width: 12),
                      loading
                          ? const SizedBox(
                              width: 64,
                              height: 64,
                              child: Padding(
                                padding: EdgeInsets.all(14),
                                child: CircularProgressIndicator(),
                              ))
                          : IconButton.filled(
                              iconSize: 44,
                              tooltip: state.playing ? 'Pause' : 'Play',
                              icon: Icon(state.playing
                                  ? Icons.pause
                                  : Icons.play_arrow),
                              onPressed: queue.isEmpty
                                  ? null
                                  : state.playing
                                      ? _audio.pause
                                      : _audio.play,
                            ),
                      const SizedBox(width: 12),
                      IconButton(
                        iconSize: 40,
                        tooltip: 'Next',
                        icon: const Icon(Icons.skip_next),
                        onPressed: index + 1 < queue.length
                            ? _audio.skipToNext
                            : null,
                      ),
                    ],
                  ),
                  const Divider(height: 16),
                  Expanded(
                    child: ListView.builder(
                      controller: _listController,
                      itemCount: queue.length,
                      itemExtent: 56,
                      itemBuilder: (_, i) {
                        final q = queue[i];
                        final current = i == index;
                        final size = i < _audio.tracks.length
                            ? _audio.tracks[i].size
                            : 0;
                        return ListTile(
                          dense: true,
                          selected: current,
                          leading: current
                              ? const Icon(Icons.graphic_eq)
                              : Text('${i + 1}'.padLeft(2, '0'),
                                  style: text.labelLarge),
                          title: Text(q.title,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: q.artist == null
                              ? null
                              : Text(q.artist!,
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                          trailing: Text(formatBytes(size),
                              style: text.labelSmall),
                          onTap: current
                              ? null
                              : () => _audio.skipToQueueItem(i),
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// Spectrum source: real FFT bands from the native Visualizer when the
/// RECORD_AUDIO permission is granted, else a decorative animation.
class _Spectrum extends ChangeNotifier {
  static const _methods = MethodChannel('filebrowser_mobile/visualizer');
  static const _events = EventChannel('filebrowser_mobile/visualizer/fft');
  static const count = 32;

  List<double> bands = List.filled(count, 0);
  bool playing = false;
  bool _real = false;
  bool _disposed = false;
  StreamSubscription<dynamic>? _sub;
  Timer? _fake;
  final _rnd = math.Random();

  Future<void> start() async {
    try {
      var ok = await _methods.invokeMethod<bool>('permission') ?? false;
      for (var i = 0; !ok && i < 30 && !_disposed; i++) {
        await Future<void>.delayed(const Duration(seconds: 1));
        ok = await _methods.invokeMethod<bool>('granted') ?? false;
      }
      if (ok && !_disposed) {
        _sub = _events.receiveBroadcastStream().listen((e) {
          if (e is List) {
            bands = e.map((x) => (x as num).toDouble()).toList();
            _real = true;
            notifyListeners();
          }
        });
        ok = await _methods.invokeMethod<bool>('start') ?? false;
      }
      if (!ok) _startFake();
    } catch (_) {
      _startFake();
    }
  }

  void _startFake() {
    if (_disposed || _real) return;
    var t = 0.0;
    _fake = Timer.periodic(const Duration(milliseconds: 60), (_) {
      t += 0.12;
      bands = List.generate(count, (i) {
        if (!playing) return bands[i] * 0.85;
        final base = 0.55 + 0.35 * math.sin(t + i * 0.45);
        return (base * (1 - i / (count * 1.6)) + _rnd.nextDouble() * 0.25)
            .clamp(0.0, 1.0);
      });
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _fake?.cancel();
    _sub?.cancel();
    unawaited(_methods.invokeMethod('stop').catchError((_) {}));
    super.dispose();
  }
}

class _BarsPainter extends CustomPainter {
  _BarsPainter(this.bands, this.low, this.high);
  final List<double> bands;
  final Color low;
  final Color high;

  @override
  void paint(Canvas canvas, Size size) {
    if (bands.isEmpty) return;
    final w = size.width / bands.length;
    final paint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.bottomCenter,
        end: Alignment.topCenter,
        colors: [low, high],
      ).createShader(Offset.zero & size);
    for (var i = 0; i < bands.length; i++) {
      final h = math.max(3.0, bands[i] * size.height);
      final r = RRect.fromRectAndRadius(
        Rect.fromLTWH(i * w + w * 0.15, size.height - h, w * 0.7, h),
        const Radius.circular(3),
      );
      canvas.drawRRect(r, paint);
    }
  }

  @override
  bool shouldRepaint(_BarsPainter old) => true;
}

/// Compact “now playing” bar for the browser while background audio plays.
class MiniPlayerBar extends StatelessWidget {
  const MiniPlayerBar({super.key});

  @override
  Widget build(BuildContext context) {
    final FbAudioHandler audio;
    try {
      audio = context.read<FbAudioHandler>();
    } on ProviderNotFoundException {
      return const SizedBox.shrink(); // widget tests without audio
    }
    return StreamBuilder<MediaItem?>(
      stream: audio.mediaItem,
      builder: (context, itemSnap) {
        final item = itemSnap.data;
        return StreamBuilder<PlaybackState>(
          stream: audio.playbackState,
          builder: (context, stateSnap) {
            final state = stateSnap.data;
            if (item == null ||
                state == null ||
                state.processingState == AudioProcessingState.idle) {
              return const SizedBox.shrink();
            }
            return Material(
              color: Theme.of(context).colorScheme.surfaceContainerHigh,
              child: SafeArea(
                top: false,
                child: ListTile(
                  leading: const Icon(Icons.music_note),
                  title: Text(item.title,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: item.artist == null
                      ? null
                      : Text(item.artist!,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const AudioPlayerScreen())),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(
                      tooltip: state.playing ? 'Pause' : 'Play',
                      icon: Icon(state.playing ? Icons.pause : Icons.play_arrow),
                      onPressed: state.playing ? audio.pause : audio.play,
                    ),
                    IconButton(
                      tooltip: 'Stop',
                      icon: const Icon(Icons.close),
                      onPressed: audio.stop,
                    ),
                  ]),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

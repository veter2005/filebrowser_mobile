import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../api/filebrowser_client.dart';
import '../api/media_stream_proxy.dart';
import '../api/models.dart';

/// In-app audio player for a folder: plays [tracks] starting at [initial],
/// shows a spectrum visualizer and the folder's track list, and advances to
/// the next track when one ends.
class AudioPlayerScreen extends StatefulWidget {
  const AudioPlayerScreen({
    super.key,
    required this.client,
    required this.tracks,
    required this.initial,
  });

  final FileBrowserClient client;
  final List<FbResource> tracks;
  final int initial;

  @override
  State<AudioPlayerScreen> createState() => _AudioPlayerScreenState();
}

class _AudioPlayerScreenState extends State<AudioPlayerScreen> {
  late int _index = widget.initial;
  VideoPlayerController? _player;
  MediaStreamProxy? _proxy;
  String? _error;
  bool _loading = false;
  bool _advancing = false;
  int _generation = 0;
  final _spectrum = _Spectrum();
  final _listController = ScrollController();
  final Map<int, FbMediaTags> _tags = {};
  final Map<int, Uint8List> _art = {};
  static const _session = MethodChannel('filebrowser_mobile/media_session');
  String _sessionSig = '';
  DateTime _sessionAt = DateTime(0);

  FbResource get _track => widget.tracks[_index];

  @override
  void initState() {
    super.initState();
    unawaited(_spectrum.start());
    unawaited(_load(_index));
    unawaited(_loadTags());
    _session.setMethodCallHandler(_onSessionCommand);
  }

  /// Lock-screen / notification transport controls.
  Future<void> _onSessionCommand(MethodCall call) async {
    if (call.method != 'command' || !mounted) return;
    final args = (call.arguments as Map).cast<String, dynamic>();
    final p = _player;
    switch (args['action']) {
      case 'play':
        await p?.play();
      case 'pause':
        await p?.pause();
      case 'next':
        if (_index + 1 < widget.tracks.length) await _load(_index + 1);
      case 'previous':
        if (_index > 0) await _load(_index - 1);
      case 'seek':
        final ms = args['position'];
        if (ms is int) await p?.seekTo(Duration(milliseconds: ms));
    }
  }

  /// Pushes track info and state to the system media session; called on
  /// every player tick but only sent on change (or every 5 s for position).
  void _syncSession() {
    final v = _player?.value;
    final tags = _tags[_index];
    final playing = v?.isPlaying ?? false;
    final sig = '$_index|$playing|${tags?.title}|${_art[_index]?.length}'
        '|${v?.duration.inSeconds}';
    final now = DateTime.now();
    if (sig == _sessionSig && now.difference(_sessionAt).inSeconds < 5) return;
    _sessionSig = sig;
    _sessionAt = now;
    unawaited(_session.invokeMethod('update', {
      'title': _trackTitle(_index),
      'artist': tags?.artist,
      'album': tags?.album,
      'art': _art[_index],
      'durationMs': v?.duration.inMilliseconds ?? 0,
      'positionMs': v?.position.inMilliseconds ?? 0,
      'playing': playing,
      'hasPrevious': _index > 0,
      'hasNext': _index + 1 < widget.tracks.length,
    }).catchError((_) {}));
  }

  /// Fetches tags (without art) for the whole playlist, a few at a time.
  Future<void> _loadTags() async {
    var next = 0;
    Future<void> worker() async {
      while (mounted && next < widget.tracks.length) {
        final i = next++;
        final t = await widget.client.mediaMetadata(widget.tracks[i].path);
        if (t != null && mounted) setState(() => _tags[i] = t);
      }
    }

    await Future.wait([worker(), worker(), worker()]);
  }

  /// Fetches the embedded cover (and tags) for track [i] once.
  Future<void> _loadArt(int i) async {
    if (_art.containsKey(i)) return;
    final t = await widget.client
        .mediaMetadata(widget.tracks[i].path, albumArt: true);
    if (t == null || !mounted) return;
    setState(() {
      _tags[i] = t;
      if (t.albumArt != null) _art[i] = t.albumArt!;
    });
  }

  String _trackTitle(int i) => _tags[i]?.title ?? _title(widget.tracks[i].name);

  @override
  void dispose() {
    _generation++;
    _session.setMethodCallHandler(null);
    unawaited(_session.invokeMethod('stop').catchError((_) {}));
    _player?.removeListener(_onTick);
    _player?.dispose();
    _proxy?.close();
    _spectrum.dispose();
    _listController.dispose();
    super.dispose();
  }

  Future<void> _load(int i) async {
    final gen = ++_generation;
    final old = _player;
    final oldProxy = _proxy;
    setState(() {
      _index = i;
      _loading = true;
      _error = null;
      _player = null;
      _proxy = null;
    });
    old?.removeListener(_onTick);
    unawaited(_loadArt(i));
    unawaited(old?.dispose());
    unawaited(oldProxy?.close());
    try {
      final client = widget.client;
      final url = await client.mediaStreamUri(_track.path);
      VideoPlayerController player;
      MediaStreamProxy? proxy;
      final opts = VideoPlayerOptions(allowBackgroundPlayback: true);
      if (url.path.endsWith('/media/stream')) {
        final q = url.queryParameters;
        proxy = await MediaStreamProxy.start(
            url: client.mediaStreamUrlProvider(_track.path, url),
            headers: client.freshAuthHeaders,
            cacheKey: '${url.host}|${q['source']}|${q['file']}',
            readAheadBytes: 512 << 20);
        player = VideoPlayerController.networkUrl(proxy.url,
            videoPlayerOptions: opts);
      } else {
        player = VideoPlayerController.networkUrl(url,
            httpHeaders: client.authHeaders, videoPlayerOptions: opts);
      }
      await player.initialize();
      if (!mounted || gen != _generation) {
        await player.dispose();
        await proxy?.close();
        return;
      }
      player.addListener(_onTick);
      await player.play();
      setState(() {
        _player = player;
        _proxy = proxy;
        _loading = false;
        _advancing = false;
      });
      _scrollToCurrent();
    } catch (e) {
      if (mounted && gen == _generation) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  void _onTick() {
    final p = _player;
    if (p == null || !mounted) return;
    final v = p.value;
    _spectrum.playing = v.isPlaying;
    if (!_advancing &&
        v.isInitialized &&
        v.duration > Duration.zero &&
        !v.isPlaying &&
        v.position >= v.duration - const Duration(milliseconds: 300)) {
      _advancing = true;
      if (_index + 1 < widget.tracks.length) unawaited(_load(_index + 1));
    }
    _syncSession();
    setState(() {});
  }

  void _scrollToCurrent() {
    if (!_listController.hasClients) return;
    final target = (_index * 56.0 - 56)
        .clamp(0.0, _listController.position.maxScrollExtent);
    unawaited(_listController.animateTo(target,
        duration: const Duration(milliseconds: 250), curve: Curves.easeOut));
  }

  static String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  static String _title(String name) {
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final v = _player?.value;
    final pos = v?.position ?? Duration.zero;
    final dur = v?.duration ?? Duration.zero;
    return Scaffold(
      appBar: AppBar(
        title: Text('${_index + 1} / ${widget.tracks.length}'),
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
                    child: _art[_index] != null
                        ? Image.memory(_art[_index]!,
                            fit: BoxFit.cover, gaplessPlayback: true)
                        : ColoredBox(
                            color: scheme.surfaceContainerHighest,
                            child: Icon(Icons.album,
                                size: 64, color: scheme.onSurfaceVariant)),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_trackTitle(_index),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleLarge),
                      if (_tags[_index]?.artist != null)
                        Text(_tags[_index]!.artist!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleSmall),
                      if (_tags[_index]?.albumLine != null)
                        Text(_tags[_index]!.albumLine!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant)),
                    ],
                  ),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 110,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: AnimatedBuilder(
                animation: _spectrum,
                builder: (_, __) => CustomPaint(
                  size: Size.infinite,
                  painter: _BarsPainter(_spectrum.bands, scheme.primary,
                      scheme.tertiary),
                ),
              ),
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(_error!,
                  style: TextStyle(color: scheme.error), maxLines: 3),
            ),
          Slider(
            value: dur.inMilliseconds == 0
                ? 0
                : pos.inMilliseconds.clamp(0, dur.inMilliseconds).toDouble(),
            max: math.max(1, dur.inMilliseconds).toDouble(),
            onChanged: _player == null
                ? null
                : (x) => _player!.seekTo(Duration(milliseconds: x.toInt())),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [Text(_fmt(pos)), Text(_fmt(dur))],
            ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                iconSize: 40,
                tooltip: 'Previous',
                icon: const Icon(Icons.skip_previous),
                onPressed: _index > 0 ? () => _load(_index - 1) : null,
              ),
              const SizedBox(width: 12),
              _loading
                  ? const SizedBox(
                      width: 64,
                      height: 64,
                      child: Padding(
                        padding: EdgeInsets.all(14),
                        child: CircularProgressIndicator(),
                      ))
                  : IconButton.filled(
                      iconSize: 44,
                      tooltip: (v?.isPlaying ?? false) ? 'Pause' : 'Play',
                      icon: Icon((v?.isPlaying ?? false)
                          ? Icons.pause
                          : Icons.play_arrow),
                      onPressed: _player == null
                          ? null
                          : () => (v?.isPlaying ?? false)
                              ? _player!.pause()
                              : _player!.play(),
                    ),
              const SizedBox(width: 12),
              IconButton(
                iconSize: 40,
                tooltip: 'Next',
                icon: const Icon(Icons.skip_next),
                onPressed: _index + 1 < widget.tracks.length
                    ? () => _load(_index + 1)
                    : null,
              ),
            ],
          ),
          const Divider(height: 16),
          Expanded(
            child: ListView.builder(
              controller: _listController,
              itemCount: widget.tracks.length,
              itemExtent: 56,
              itemBuilder: (_, i) {
                final t = widget.tracks[i];
                final current = i == _index;
                return ListTile(
                  dense: true,
                  selected: current,
                  leading: current
                      ? const Icon(Icons.graphic_eq)
                      : Text('${i + 1}'.padLeft(2, '0'),
                          style: Theme.of(context).textTheme.labelLarge),
                  title: Text(_trackTitle(i),
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: _tags[i]?.artist == null
                      ? null
                      : Text(_tags[i]!.artist!,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                  trailing: Text(formatBytes(t.size),
                      style: Theme.of(context).textTheme.labelSmall),
                  onTap: current ? null : () => _load(i),
                );
              },
            ),
          ),
        ],
      ),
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

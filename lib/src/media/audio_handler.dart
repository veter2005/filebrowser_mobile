import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:rxdart/rxdart.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/filebrowser_client.dart';
import '../api/media_stream_proxy.dart';
import '../api/models.dart';
import 'media_ids.dart';

/// Background audio playback shared by the in-app player, the notification /
/// lock screen and Android Auto.
///
/// Playback lives here rather than in a widget so it survives leaving the
/// player screen and can be driven by a car head unit with no UI at all.
/// Each track is streamed through its own [MediaStreamProxy] (Quantum v2
/// answers only 4 MiB ranges), created when the track starts and closed
/// when it is replaced.
class FbAudioHandler extends BaseAudioHandler with SeekHandler {
  FbAudioHandler._(this._prefs) {
    _player = AudioPlayer(
      audioPipeline: AudioPipeline(androidAudioEffects: [equalizer, loudness]),
    );
    _player.playbackEventStream.listen(_broadcast, onError: (Object e, _) {
      _error(e);
    });
    _player.processingStateStream.listen((s) {
      if (s == ProcessingState.completed) unawaited(_onCompleted());
    });
    _player.positionStream.listen(_maybeSavePosition);
  }

  static Future<FbAudioHandler> init() async {
    final prefs = await SharedPreferences.getInstance();
    final session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.music());
    return AudioService.init(
      builder: () => FbAudioHandler._(prefs),
      config: const AudioServiceConfig(
        androidNotificationChannelId: 'filebrowser_mobile.audio',
        androidNotificationChannelName: 'Audio playback',
        androidNotificationOngoing: false,
        androidStopForegroundOnPause: true,
        artDownscaleWidth: 512,
        artDownscaleHeight: 512,
      ),
    );
  }

  final SharedPreferences _prefs;
  late final AudioPlayer _player;
  final equalizer = AndroidEqualizer();
  final loudness = AndroidLoudnessEnhancer();

  FileBrowserClient? _client;
  List<FbResource> _tracks = const [];
  final Map<String, FbMediaTags> _tags = {};
  MediaStreamProxy? _proxy;
  int _index = 0;
  int _generation = 0;
  DateTime _savedAt = DateTime(0);

  /// The raw player, for widgets that want its streams (position, buffered).
  AudioPlayer get player => _player;

  /// Android audio session id, for the spectrum visualizer.
  Stream<int?> get androidAudioSessionIdStream =>
      _player.androidAudioSessionIdStream;

  int get currentIndex => _index;
  List<FbResource> get tracks => _tracks;
  bool get hasClient => _client != null;

  // ---------------------------------------------------------------------------
  // Session: the authenticated client comes and goes with the app's lock.

  /// Called by the auth layer whenever the signed-in client changes. Without
  /// a client Android Auto only shows a hint to unlock the phone app.
  void attachClient(FileBrowserClient? client) {
    if (identical(client, _client)) return;
    final hadClient = _client != null;
    _client = client;
    if (client == null && hadClient) unawaited(stop());
    unawaited(_notifyBrowseChanged());
  }

  final _children = <String, BehaviorSubject<Map<String, dynamic>>>{};

  @override
  ValueStream<Map<String, dynamic>> subscribeToChildren(String parentMediaId) =>
      _children.putIfAbsent(
          parentMediaId, () => BehaviorSubject.seeded(<String, dynamic>{}));

  /// Makes connected browsers (Android Auto) re-query the root and recents.
  Future<void> _notifyBrowseChanged() async {
    for (final id in [AudioService.browsableRootId, AudioService.recentRootId]) {
      _children[id]?.add(<String, dynamic>{});
    }
  }

  // ---------------------------------------------------------------------------
  // Queue / playback.

  /// Replaces the queue with [tracks] and starts at [index].
  Future<void> playTracks(
    List<FbResource> tracks,
    int index, {
    Duration start = Duration.zero,
  }) async {
    if (tracks.isEmpty) return;
    _tracks = List.unmodifiable(tracks);
    queue.add([for (final t in _tracks) _itemFor(t)]);
    unawaited(_loadTags());
    await _loadTrack(index.clamp(0, _tracks.length - 1), start: start);
  }

  Future<void> _loadTrack(int i, {Duration start = Duration.zero}) async {
    final client = _client;
    if (client == null || i < 0 || i >= _tracks.length) return;
    final gen = ++_generation;
    _index = i;
    final track = _tracks[i];
    mediaItem.add(queue.value[i]);
    unawaited(_loadArt(i));
    final oldProxy = _proxy;
    _proxy = null;
    try {
      await _player.stop();
      await oldProxy?.close();
      final url = await client.mediaStreamUri(track.path);
      if (gen != _generation) return;
      AudioSource source;
      if (url.path.endsWith('/media/stream')) {
        final q = url.queryParameters;
        final proxy = await MediaStreamProxy.start(
            url: client.mediaStreamUrlProvider(track.path, url),
            headers: client.freshAuthHeaders,
            cacheKey: '${url.host}|${q['source']}|${q['file']}',
            readAheadBytes: 512 << 20);
        if (gen != _generation) {
          await proxy.close();
          return;
        }
        _proxy = proxy;
        source = AudioSource.uri(proxy.url);
      } else {
        source = AudioSource.uri(url, headers: client.authHeaders);
      }
      final duration = await _player.setAudioSource(source,
          initialPosition: start);
      if (gen != _generation) return;
      if (duration != null) {
        final item = queue.value[i].copyWith(duration: duration);
        _replaceItem(i, item);
      }
      await _restoreEqualizer();
      _saveResume(force: true);
      unawaited(_player.play());
    } catch (e) {
      if (gen == _generation) _error(e);
    }
  }

  Future<void> _onCompleted() async {
    if (_index + 1 < _tracks.length) {
      await _loadTrack(_index + 1);
    } else {
      await _player.pause();
      await _player.seek(Duration.zero);
    }
  }

  void _error(Object e) {
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.error,
      errorMessage: '$e',
      playing: false,
    ));
  }

  @override
  Future<void> play() async {
    if (_player.audioSource == null && _tracks.isNotEmpty) {
      await _loadTrack(_index);
      return;
    }
    await _player.play();
  }

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> skipToNext() async {
    if (_index + 1 < _tracks.length) await _loadTrack(_index + 1);
  }

  @override
  Future<void> skipToPrevious() async {
    // Like most players: restart the track unless we're near its start.
    if (_player.position > const Duration(seconds: 3) || _index == 0) {
      await _player.seek(Duration.zero);
    } else {
      await _loadTrack(_index - 1);
    }
  }

  @override
  Future<void> skipToQueueItem(int index) => _loadTrack(index);

  @override
  Future<void> stop() async {
    _generation++;
    _saveResume(force: true);
    await _player.stop();
    await _proxy?.close();
    _proxy = null;
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
    await super.stop();
  }

  void _broadcast(PlaybackEvent event) {
    final playing = _player.playing;
    playbackState.add(playbackState.value.copyWith(
      controls: [
        MediaControl.skipToPrevious,
        if (playing) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
        MediaAction.playFromMediaId,
        MediaAction.skipToQueueItem,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: const {
        ProcessingState.idle: AudioProcessingState.idle,
        ProcessingState.loading: AudioProcessingState.loading,
        ProcessingState.buffering: AudioProcessingState.buffering,
        ProcessingState.ready: AudioProcessingState.ready,
        ProcessingState.completed: AudioProcessingState.completed,
      }[_player.processingState]!,
      playing: playing,
      updatePosition: _player.position,
      bufferedPosition: _player.bufferedPosition,
      speed: _player.speed,
      queueIndex: _index,
    ));
  }

  // ---------------------------------------------------------------------------
  // Metadata.

  MediaItem _itemFor(FbResource r, {bool playable = true}) {
    final tags = _tags[r.path];
    return MediaItem(
      id: MediaIds.file(r.path),
      title: tags?.title ?? trackTitleFromName(r.name),
      artist: tags?.artist,
      album: tags?.album ?? MediaIds.parentName(r.path),
      playable: playable,
    );
  }

  void _replaceItem(int i, MediaItem item) {
    final q = [...queue.value];
    if (i >= q.length) return;
    q[i] = item;
    queue.add(q);
    if (i == _index) mediaItem.add(item);
  }

  Future<void> _loadTags() async {
    final client = _client;
    if (client == null) return;
    final tracks = _tracks;
    var next = 0;
    Future<void> worker() async {
      while (identical(tracks, _tracks) && next < tracks.length) {
        final i = next++;
        final r = tracks[i];
        if (_tags.containsKey(r.path)) continue;
        final t = await client.mediaMetadata(r.path).catchError((_) => null);
        if (t == null || !identical(tracks, _tracks)) continue;
        _tags[r.path] = t;
        final old = queue.value[i];
        _replaceItem(
            i,
            old.copyWith(
              title: t.title ?? old.title,
              artist: t.artist,
              album: t.album ?? old.album,
            ));
      }
    }

    await Future.wait([worker(), worker(), worker()]);
  }

  Future<void> _loadArt(int i) async {
    final client = _client;
    if (client == null) return;
    final r = _tracks[i];
    final t = await client
        .mediaMetadata(r.path, albumArt: true)
        .catchError((_) => null);
    final art = t?.albumArt;
    if (t == null || i >= queue.value.length) return;
    _tags[r.path] = t;
    Uri? artUri;
    if (art != null) {
      final dir = Directory('${(await getTemporaryDirectory()).path}/art');
      await dir.create(recursive: true);
      final f = File('${dir.path}/${r.path.hashCode.toUnsigned(32)}.img');
      await f.writeAsBytes(art, flush: true);
      artUri = f.uri;
    }
    final old = queue.value[i];
    _replaceItem(
        i,
        old.copyWith(
          title: t.title ?? old.title,
          artist: t.artist ?? old.artist,
          album: t.album ?? old.album,
          artUri: artUri,
        ));
  }

  // ---------------------------------------------------------------------------
  // Resume (“Continue listening” in Android Auto and the app).

  static const _kResumeFolder = 'audio_resume_folder';
  static const _kResumeFile = 'audio_resume_file';
  static const _kResumePos = 'audio_resume_pos_ms';

  void _maybeSavePosition(Duration _) => _saveResume();

  void _saveResume({bool force = false}) {
    if (_tracks.isEmpty) return;
    final now = DateTime.now();
    if (!force && now.difference(_savedAt) < const Duration(seconds: 5)) {
      return;
    }
    _savedAt = now;
    final path = _tracks[_index].path;
    unawaited(_prefs.setString(_kResumeFolder, MediaIds.parentPath(path)));
    unawaited(_prefs.setString(_kResumeFile, path));
    unawaited(_prefs.setInt(_kResumePos, _player.position.inMilliseconds));
  }

  ({String folder, String file, Duration position})? get resumePoint {
    final folder = _prefs.getString(_kResumeFolder);
    final file = _prefs.getString(_kResumeFile);
    if (folder == null || file == null) return null;
    return (
      folder: folder,
      file: file,
      position: Duration(milliseconds: _prefs.getInt(_kResumePos) ?? 0),
    );
  }

  /// Plays every audio file of [folder], starting at [file].
  Future<void> playFolder(String folder, String? file,
      {Duration start = Duration.zero}) async {
    final client = _client;
    if (client == null) return;
    final listing = await client.listDirectory(folder);
    final tracks = sortedAudio(listing.items);
    if (tracks.isEmpty) return;
    var i = file == null ? 0 : tracks.indexWhere((t) => t.path == file);
    if (i < 0) {
      i = 0;
      start = Duration.zero;
    }
    await playTracks(tracks, i, start: start);
  }

  // ---------------------------------------------------------------------------
  // Browsing (Android Auto / any MediaBrowser client).

  @override
  Future<List<MediaItem>> getChildren(String parentMediaId,
      [Map<String, dynamic>? options]) async {
    final client = _client;
    if (parentMediaId == AudioService.recentRootId) {
      final r = resumePoint;
      if (client == null || r == null) return const [];
      return [
        MediaItem(
          id: MediaIds.resume,
          title: trackTitleFromName(MediaIds.name(r.file)),
          album: MediaIds.name(r.folder),
          playable: true,
        ),
      ];
    }
    if (client == null) {
      return const [
        MediaItem(
          id: MediaIds.locked,
          title: 'Open FileBrowser on the phone',
          displaySubtitle: 'Unlock the app to browse your files',
          playable: false,
        ),
      ];
    }
    if (parentMediaId == AudioService.browsableRootId) {
      final r = resumePoint;
      return [
        if (r != null)
          MediaItem(
            id: MediaIds.resume,
            title: 'Continue: ${trackTitleFromName(MediaIds.name(r.file))}',
            album: MediaIds.name(r.folder),
            playable: true,
          ),
        MediaItem(
          id: MediaIds.dir('/'),
          title: client.source ?? 'Files',
          playable: false,
        ),
      ];
    }
    final dir = MediaIds.dirPath(parentMediaId);
    if (dir == null) return const [];
    final listing = await client.listDirectory(dir);
    return browseItems(listing.items);
  }

  @override
  Future<MediaItem?> getMediaItem(String mediaId) async {
    final q = queue.value;
    for (final item in q) {
      if (item.id == mediaId) return item;
    }
    return null;
  }

  @override
  Future<void> playFromMediaId(String mediaId,
      [Map<String, dynamic>? extras]) async {
    if (mediaId == MediaIds.resume) {
      final r = resumePoint;
      if (r != null) await playFolder(r.folder, r.file, start: r.position);
      return;
    }
    final file = MediaIds.filePath(mediaId);
    if (file != null) {
      await playFolder(MediaIds.parentPath(file), file);
      return;
    }
    final dir = MediaIds.dirPath(mediaId);
    if (dir != null) await playFolder(dir, null);
  }

  @override
  Future<void> playFromSearch(String query,
      [Map<String, dynamic>? extras]) async {
    final results = await search(query, extras);
    if (results.isEmpty) return;
    await playFromMediaId(results.first.id);
  }

  @override
  Future<List<MediaItem>> search(String query,
      [Map<String, dynamic>? extras]) async {
    final client = _client;
    if (client == null || query.trim().isEmpty) return const [];
    final hits = await client.search('/', query.trim());
    return [
      for (final h in hits)
        if (h.isDir)
          MediaItem(id: MediaIds.dir(h.path), title: h.name, playable: false)
        else if (isAudioName(h.name))
          MediaItem(
            id: MediaIds.file(h.path),
            title: trackTitleFromName(h.name),
            album: MediaIds.parentName(h.path),
            playable: true,
          ),
    ].take(50).toList();
  }

  @override
  Future<void> onTaskRemoved() => stop();

  // ---------------------------------------------------------------------------
  // Equalizer (persisted; applied after each source load).

  static const _kEqEnabled = 'eq_enabled';
  static const _kEqGains = 'eq_gains';
  static const _kLoudness = 'eq_loudness_db';

  bool get equalizerEnabled => _prefs.getBool(_kEqEnabled) ?? false;
  double get loudnessGain => _prefs.getDouble(_kLoudness) ?? 0;

  Future<AndroidEqualizerParameters> get equalizerParameters =>
      equalizer.parameters;

  Future<void> setEqualizerEnabled(bool on) async {
    await _prefs.setBool(_kEqEnabled, on);
    await equalizer.setEnabled(on);
    await loudness.setEnabled(on && loudnessGain > 0);
  }

  Future<void> setBandGain(int band, double gain) async {
    final params = await equalizer.parameters;
    await params.bands[band].setGain(gain);
    await _prefs.setStringList(
        _kEqGains, [for (final b in params.bands) b.gain.toStringAsFixed(2)]);
  }

  Future<void> setLoudness(double db) async {
    await _prefs.setDouble(_kLoudness, db);
    await loudness.setTargetGain(db);
    await loudness.setEnabled(equalizerEnabled && db > 0);
  }

  /// Applies [preset] gains (dB by band centre frequency) to all bands.
  Future<void> applyPreset(EqPreset preset) async {
    final params = await equalizer.parameters;
    for (var i = 0; i < params.bands.length; i++) {
      final g = preset.gainAt(params.bands[i].centerFrequency)
          .clamp(params.minDecibels, params.maxDecibels);
      await params.bands[i].setGain(g);
    }
    await _prefs.setStringList(
        _kEqGains, [for (final b in params.bands) b.gain.toStringAsFixed(2)]);
  }

  Future<void> _restoreEqualizer() async {
    try {
      final on = equalizerEnabled;
      await equalizer.setEnabled(on);
      final saved = _prefs.getStringList(_kEqGains);
      if (saved != null) {
        final params = await equalizer.parameters;
        for (var i = 0; i < params.bands.length && i < saved.length; i++) {
          final g = double.tryParse(saved[i]);
          if (g != null) await params.bands[i].setGain(g);
        }
      }
      await loudness.setTargetGain(loudnessGain);
      await loudness.setEnabled(on && loudnessGain > 0);
    } catch (_) {
      // Effects unavailable on this device: play without them.
    }
  }
}

/// Built-in equalizer presets: gain in dB at a few anchor frequencies,
/// interpolated on a log-frequency scale for whatever bands the device has.
class EqPreset {
  const EqPreset(this.id, this.anchors);

  final String id;

  /// (Hz, dB) pairs, ascending by frequency.
  final List<(double, double)> anchors;

  static const flat = EqPreset('flat', [(60, 0), (16000, 0)]);
  static const bass = EqPreset('bass', [(60, 6), (230, 4), (910, 0), (16000, 0)]);
  static const rock =
      EqPreset('rock', [(60, 5), (230, 2), (910, -2), (3600, 2), (14000, 4)]);
  static const pop =
      EqPreset('pop', [(60, -1), (230, 2), (910, 4), (3600, 2), (14000, -1)]);
  static const vocal =
      EqPreset('vocal', [(60, -2), (230, 0), (910, 3), (3600, 4), (14000, 1)]);
  static const classical =
      EqPreset('classical', [(60, 4), (230, 2), (910, -1), (3600, 2), (14000, 3)]);
  static const treble = EqPreset('treble', [(60, 0), (910, 0), (3600, 3), (14000, 6)]);

  static const all = [flat, bass, rock, pop, vocal, classical, treble];

  /// [centerFrequency] is what Android reports (Hz).
  double gainAt(double centerFrequency) {
    final f = math.log(math.max(centerFrequency, 1));
    if (f <= math.log(anchors.first.$1)) return anchors.first.$2;
    for (var i = 1; i < anchors.length; i++) {
      final lo = math.log(anchors[i - 1].$1), hi = math.log(anchors[i].$1);
      if (f <= hi) {
        final t = (f - lo) / (hi - lo);
        return anchors[i - 1].$2 + t * (anchors[i].$2 - anchors[i - 1].$2);
      }
    }
    return anchors.last.$2;
  }
}

/// Audio files of a listing, in name order (track-numbered names sort right).
List<FbResource> sortedAudio(List<FbResource> items) =>
    items.where((r) => r.isAudio).toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

/// Browse tree items for a listing: folders first, then audio files.
List<MediaItem> browseItems(List<FbResource> items) {
  final dirs = items.where((r) => r.isDir).toList()
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  return [
    for (final d in dirs)
      MediaItem(id: MediaIds.dir(d.path), title: d.name, playable: false),
    for (final f in sortedAudio(items))
      MediaItem(
        id: MediaIds.file(f.path),
        title: trackTitleFromName(f.name),
        album: MediaIds.parentName(f.path),
        playable: true,
      ),
  ];
}

/// File name without extension, underscores as spaces.
String trackTitleFromName(String name) {
  final dot = name.lastIndexOf('.');
  final base = dot > 0 ? name.substring(0, dot) : name;
  return base.replaceAll('_', ' ');
}

import 'dart:async';
import 'dart:io';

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
    _player.playbackEventStream.listen((_) => _broadcast(), onError: (Object e, _) {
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
        androidNotificationIcon: 'drawable/ic_stat_music',
        androidNotificationOngoing: false,
        androidStopForegroundOnPause: true,
        artDownscaleWidth: 512,
        artDownscaleHeight: 512,
      ),
    );
  }

  final SharedPreferences _prefs;
  final _player = AudioPlayer();

  FileBrowserClient? _client;
  List<FbResource> _tracks = const [];
  final Map<String, FbMediaTags> _tags = {};
  MediaStreamProxy? _proxy;
  int _index = 0;
  int _generation = 0;

  /// A track is being replaced. The player is briefly stopped then, but
  /// reporting that would make Android Auto leave its player screen and drop
  /// the foreground service, so clients see "loading" instead.
  bool _switching = false;
  bool _playAfterLoad = true;
  Duration _loadStart = Duration.zero;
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
    // stop() first saves the position under the old client's source.
    if (client == null && hadClient) unawaited(stop());
    _client = client;
    unawaited(_notifyBrowseChanged());
  }

  final _children = <String, BehaviorSubject<Map<String, dynamic>>>{};

  @override
  ValueStream<Map<String, dynamic>> subscribeToChildren(String parentMediaId) =>
      _children.putIfAbsent(
          parentMediaId, () => BehaviorSubject.seeded(<String, dynamic>{}));

  /// Makes connected browsers (Android Auto) re-query every open folder.
  Future<void> _notifyBrowseChanged() async {
    for (final c in _children.values) {
      c.add(<String, dynamic>{});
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
    _index = index.clamp(0, tracks.length - 1);
    _resetOrder();
    queue.add([for (final t in _tracks) _itemFor(t)]);
    unawaited(_loadTags());
    await _loadTrack(index.clamp(0, _tracks.length - 1), start: start);
  }

  Future<void> _loadTrack(int i, {Duration start = Duration.zero}) async {
    final client = _client;
    if (client == null || i < 0 || i >= _tracks.length) return;
    final gen = ++_generation;
    _index = i;
    _switching = true;
    _playAfterLoad = true;
    _loadStart = start;
    _broadcast();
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
        final proxy = await MediaStreamProxy.start(
            url: client.mediaStreamUrlProvider(track.path, url),
            headers: client.freshAuthHeaders,
            cacheKey: mediaCacheKey(url, track),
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
      _switching = false;
      _saveResume(force: true);
      _rememberFolder(MediaIds.parentPath(track.path));
      if (_playAfterLoad) unawaited(_player.play());
      _broadcast();
    } catch (e) {
      if (gen == _generation) _error(e);
    }
  }

  /// Play order as queue indices; shuffled with the current track first.
  List<int> _order = const [];

  void _resetOrder() {
    _order = List.generate(_tracks.length, (i) => i);
    if (playbackState.value.shuffleMode != AudioServiceShuffleMode.none) {
      _order
        ..remove(_index)
        ..shuffle()
        ..insert(0, _index);
    }
  }

  /// Queue index [delta] steps away in play order, or null at the ends.
  int? _step(int delta) {
    if (_order.isEmpty) return null;
    final i = _order.indexOf(_index) + delta;
    if (i >= 0 && i < _order.length) return _order[i];
    return playbackState.value.repeatMode == AudioServiceRepeatMode.all
        ? _order[i % _order.length]
        : null;
  }

  bool get hasNext => _step(1) != null;

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    playbackState.add(playbackState.value.copyWith(shuffleMode: shuffleMode));
    _resetOrder();
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    playbackState.add(playbackState.value.copyWith(repeatMode: repeatMode));
  }

  Future<void> _onCompleted() async {
    final next = _step(1);
    if (playbackState.value.repeatMode == AudioServiceRepeatMode.one) {
      await _player.seek(Duration.zero);
      unawaited(_player.play());
    } else if (next != null) {
      await _loadTrack(next);
    } else {
      await _player.pause();
      await _player.seek(Duration.zero);
    }
  }

  void _error(Object e) {
    _switching = false;
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.error,
      errorMessage: '$e',
      playing: false,
    ));
  }

  @override
  Future<void> play() async {
    if (_switching) {
      _playAfterLoad = true;
      _broadcast();
      return;
    }
    // Play on a headset or in the car with nothing loaded, possibly right
    // after Android started the app for it: continue the last track. When that
    // is impossible (locked, no history) stop, or an empty notification stays.
    if (_tracks.isEmpty) {
      if (!await _resume()) await stop();
      return;
    }
    // stop() closed the stream proxy: the old source is dead, load it again.
    if (_player.processingState == ProcessingState.idle && _tracks.isNotEmpty) {
      await _loadTrack(_index, start: _player.position);
      return;
    }
    await _player.play();
  }

  @override
  Future<void> pause() async {
    if (_switching) {
      _playAfterLoad = false;
      _broadcast();
      return;
    }
    await _player.pause();
  }

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> skipToNext() async {
    final next = _step(1);
    if (next != null) await _loadTrack(next);
  }

  @override
  Future<void> skipToPrevious() async {
    // Like most players: restart the track unless we're near its start.
    final previous = _step(-1);
    if (_player.position > const Duration(seconds: 3) || previous == null) {
      await _player.seek(Duration.zero);
    } else {
      await _loadTrack(previous);
    }
  }

  @override
  Future<void> skipToQueueItem(int index) => _loadTrack(index);

  @override
  Future<void> stop() async {
    _generation++;
    if (!_switching) _saveResume(force: true);
    _switching = false;
    await _player.stop();
    await _proxy?.close();
    _proxy = null;
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
    await super.stop();
  }

  void _broadcast() {
    final playing = _switching ? _playAfterLoad : _player.playing;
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
        MediaAction.setShuffleMode,
        MediaAction.setRepeatMode,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: _switching
          ? AudioProcessingState.loading
          : const {
        ProcessingState.idle: AudioProcessingState.idle,
        ProcessingState.loading: AudioProcessingState.loading,
        ProcessingState.buffering: AudioProcessingState.buffering,
        ProcessingState.ready: AudioProcessingState.ready,
        ProcessingState.completed: AudioProcessingState.completed,
      }[_player.processingState]!,
      playing: playing,
      updatePosition: _switching ? _loadStart : _player.position,
      bufferedPosition:
          _switching ? _loadStart : _player.bufferedPosition,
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

  void _maybeSavePosition(Duration _) {
    if (!_switching) _saveResume();
  }

  // Paths are relative to a source, so the history is kept per source.
  String _key(String key) => '$key:${_client?.source ?? ''}';

  static const _kRecent = 'audio_recent_folders';
  static const _maxRecent = 15;

  /// Folders played last in the current source, newest first.
  List<String> get recentFolders =>
      _prefs.getStringList(_key(_kRecent)) ?? const [];

  void _rememberFolder(String folder) {
    final old = recentFolders;
    if (old.isNotEmpty && old.first == folder) {
      // Same album, next track: only the "Continue" title changes.
      _children[MediaIds.recentTab]?.add(<String, dynamic>{});
      return;
    }
    unawaited(_prefs.setStringList(
        _key(_kRecent), pushRecent(old, folder, _maxRecent)));
    unawaited(_notifyBrowseChanged());
  }

  void _saveResume({bool force = false}) {
    if (_tracks.isEmpty) return;
    final now = DateTime.now();
    if (!force && now.difference(_savedAt) < const Duration(seconds: 5)) {
      return;
    }
    _savedAt = now;
    final path = _tracks[_index].path;
    unawaited(_prefs.setString(_key(_kResumeFolder), MediaIds.parentPath(path)));
    unawaited(_prefs.setString(_key(_kResumeFile), path));
    unawaited(_prefs.setInt(_key(_kResumePos), _player.position.inMilliseconds));
  }

  ({String folder, String file, Duration position})? get resumePoint {
    final folder = _prefs.getString(_key(_kResumeFolder));
    final file = _prefs.getString(_key(_kResumeFile));
    if (folder == null || file == null) return null;
    return (
      folder: folder,
      file: file,
      position: Duration(milliseconds: _prefs.getInt(_key(_kResumePos)) ?? 0),
    );
  }

  /// Continues the last track. False when there is nothing to continue.
  Future<bool> _resume() async {
    final r = resumePoint;
    if (_client == null || r == null) return false;
    return playFolder(r.folder, r.file, start: r.position);
  }

  /// Plays every audio file of [folder], starting at [file]. False when the
  /// folder has none.
  Future<bool> playFolder(String folder, String? file,
      {Duration start = Duration.zero}) async {
    final client = _client;
    if (client == null) return false;
    final listing = await client.listDirectory(folder);
    final tracks = sortedAudio(listing.items);
    if (tracks.isEmpty) return false;
    var i = file == null ? 0 : tracks.indexWhere((t) => t.path == file);
    if (i < 0) {
      i = 0;
      start = Duration.zero;
    }
    await playTracks(tracks, i, start: start);
    return true;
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
          title: 'Open Quantum Music on the phone',
          displaySubtitle: 'Unlock the app to browse your files',
          playable: false,
        ),
      ];
    }
    if (parentMediaId == AudioService.browsableRootId) {
      // Android Auto shows these as tabs and hides playable root items.
      return [
        MediaItem(
          id: MediaIds.dir('/'),
          title: client.source ?? 'Files',
          playable: false,
        ),
        if (recentFolders.isNotEmpty)
          const MediaItem(
              id: MediaIds.recentTab, title: 'Recent', playable: false),
      ];
    }
    if (parentMediaId == MediaIds.recentTab) {
      final r = resumePoint;
      return [
        if (r != null)
          MediaItem(
            id: MediaIds.resume,
            title: 'Continue: ${trackTitleFromName(MediaIds.name(r.file))}',
            album: MediaIds.name(r.folder),
            playable: true,
          ),
        for (final f in recentFolders)
          MediaItem(
            id: MediaIds.dir(f),
            title: f == '/' ? client.source ?? 'Files' : MediaIds.name(f),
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
      await _resume();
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
    // "Play music" with no name arrives as an empty query.
    if (query.trim().isEmpty) {
      await _resume();
      return;
    }
    final results = await search(query, extras);
    // A hit may be a folder of photos: take the first one with music in it.
    for (final r in results.take(5)) {
      final file = MediaIds.filePath(r.id);
      final folder =
          file != null ? MediaIds.parentPath(file) : MediaIds.dirPath(r.id);
      if (folder != null && await playFolder(folder, file)) return;
    }
  }

  @override
  Future<List<MediaItem>> search(String query,
      [Map<String, dynamic>? extras]) async {
    final client = _client;
    // The server answers 400 to queries shorter than three characters.
    if (client == null || query.trim().length < 3) return const [];
    return searchItems(await client.search('/', query.trim()));
  }

  @override
  Future<void> onTaskRemoved() => stop();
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
        playable: true,
      ),
  ];
}

/// Folders and audio files among search [hits]. Quantum v2 returns paths
/// without the leading slash that directory listings have.
List<MediaItem> searchItems(List<FbSearchResult> hits) {
  String abs(String path) => path.startsWith('/') ? path : '/$path';
  return [
    for (final h in hits)
      if (h.isDir)
        MediaItem(id: MediaIds.dir(abs(h.path)), title: h.name, playable: false)
      else if (isAudioName(h.name))
        MediaItem(
          id: MediaIds.file(abs(h.path)),
          title: trackTitleFromName(h.name),
          album: MediaIds.parentName(abs(h.path)),
          playable: true,
        ),
  ].take(50).toList();
}

/// File name without extension, underscores as spaces.
String trackTitleFromName(String name) {
  final dot = name.lastIndexOf('.');
  final base = dot > 0 ? name.substring(0, dot) : name;
  return base.replaceAll('_', ' ');
}

/// [folder] moved to the front of [recent], without duplicates, at most [max].
List<String> pushRecent(List<String> recent, String folder, int max) =>
    [folder, ...recent.where((f) => f != folder)].take(max).toList();

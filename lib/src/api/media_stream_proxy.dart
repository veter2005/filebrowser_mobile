import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import 'models.dart';

/// Supplies the current upstream stream URL. Called again with
/// `force: true` after a 401/403 so the caller can re-mint the view token.
typedef StreamUrlProvider = Future<Uri> Function({bool force});

/// Supplies fresh auth headers (renewing the JWT when close to expiry).
typedef AuthHeadersProvider = Future<Map<String, String>> Function();

/// Disk-cache key of a stream [url]: stable per file version. It excludes the
/// per-session view token and includes [file]'s size and date, so a file
/// replaced on the server is not mixed with cached chunks of the old one.
String mediaCacheKey(Uri url, FbResource? file) {
  final q = url.queryParameters;
  return '${url.host}|${q['source']}|${q['file']}|${file?.size}|${file?.modified}';
}

/// Loopback HTTP proxy with a read-ahead disk cache for Quantum v2
/// `/api/media/stream`.
///
/// The server only answers byte-range requests capped at 4 MiB (416 for a
/// plain GET), while platform players (ExoPlayer via video_player) want one
/// continuous body. The proxy serves the player on 127.0.0.1 from a chunked
/// disk cache, and background workers keep downloading ahead of the playback
/// position — also while playback is paused.
///
/// Credentials: the view token expires 15 min after it was minted and the
/// JWT after the server's session lifetime. The proxy asks [StreamUrlProvider]
/// and [AuthHeadersProvider] for fresh values on every upstream request, keeps
/// the view token alive with a periodic refresh, and on 401/403 forces a
/// refresh and retries once.
///
/// Cache layout: `<cache>/media_cache/<key>/<index>.c`, one file per 4 MiB
/// chunk, so space can be reclaimed while a file is playing. The whole cache
/// is kept under [cacheLimitBytes]: chunks of other files go first (least
/// recently used file first), then chunks of the current file behind the
/// playback position.
///
/// The loopback endpoint carries a random secret path, so other apps on the
/// device cannot read the stream through the proxy.
class MediaStreamProxy {
  MediaStreamProxy._(
    this._server,
    this._urlProvider,
    this._headersProvider,
    this._root,
    this._key, {
    required this.readAheadBytes,
    required this.cacheLimitBytes,
  }) : _secret = _randomHex(16) {
    _server.listen(_handle, onError: (_) {});
  }

  /// Upstream range cap enforced by the server.
  static const int chunkSize = 4 << 20;

  /// Parallel upstream connections used by the prefetcher.
  static const int _workers = 6;

  /// View tokens live 15 min server-side; refresh well before that.
  static const Duration _tokenRefresh = Duration(minutes: 10);

  final HttpServer _server;
  final StreamUrlProvider _urlProvider;
  final AuthHeadersProvider _headersProvider;
  final Directory _root;
  final String _key;
  final String _secret;

  /// How far ahead of the playback position to keep downloading.
  final int readAheadBytes;

  /// Upper bound for the whole media cache directory.
  final int cacheLimitBytes;

  final HttpClient _client = HttpClient()
    ..idleTimeout = const Duration(seconds: 30);

  late Directory _dir;
  Uri? _upstream;
  Future<Uri>? _refreshing;
  Timer? _refreshTimer;
  int _total = -1;
  String? _contentType;
  late Uint8List _have; // per-chunk presence
  final Map<int, Completer<void>> _waiters = {};
  final Set<int> _inFlight = {};
  int _cursor = 0; // chunk the player is currently reading
  bool _closed = false;
  Completer<void>? _wake;
  int _cacheBytes = 0; // whole cache dir, all files
  bool _evicting = false;
  final List<Future<void>> _workersDone = [];

  /// Starts a proxy. [cacheKey] should identify the file stably across
  /// sessions (e.g. `host|source|path`); it must not contain the view token.
  static Future<MediaStreamProxy> start({
    required StreamUrlProvider url,
    required AuthHeadersProvider headers,
    required String cacheKey,
    int readAheadBytes = 3 << 30,
    int cacheLimitBytes = 8 << 30,
    Directory? cacheRoot,
  }) async {
    final root = cacheRoot ??
        Directory('${(await getApplicationCacheDirectory()).path}/media_cache');
    await root.create(recursive: true);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final p = MediaStreamProxy._(server, url, headers, root, _hash(cacheKey),
        readAheadBytes: min(readAheadBytes, cacheLimitBytes ~/ 2),
        cacheLimitBytes: cacheLimitBytes);
    try {
      await p._open();
    } catch (_) {
      await p.close();
      rethrow;
    }
    return p;
  }

  /// URL the player should open.
  Uri get url => Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _server.port,
      path: '/media/$_secret');

  /// Bytes of the file currently on disk (for UI).
  int get cachedBytes {
    if (_total <= 0) return 0;
    var n = 0;
    for (var i = 0; i < _have.length; i++) {
      if (_have[i] == 1) n += _chunkLen(i);
    }
    return n;
  }

  int get totalBytes => _total;

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _refreshTimer?.cancel();
    _kick();
    for (final w in _waiters.values) {
      if (!w.isCompleted) w.completeError(StateError('closed'));
    }
    _client.close(force: true);
    await _server.close(force: true);
    // Let workers finish their current write so nothing touches the cache
    // directory after close() returns.
    await Future.wait(_workersDone).catchError((_) => <void>[]);
  }

  // ---- setup ---------------------------------------------------------------

  Future<void> _open() async {
    await _removeLegacyCache();
    _dir = Directory('${_root.path}/$_key');
    await _dir.create(recursive: true);
    await _dir.setLastModifiedCompat(DateTime.now());

    // Probe the first chunk: learns size + type and seeds the cache.
    final first = await _fetch(0, chunkSize - 1);
    _total = first.total;
    _contentType = first.contentType;
    final chunks = (_total + chunkSize - 1) ~/ chunkSize;
    _have = Uint8List(chunks);
    await for (final e in _dir.list()) {
      if (e is! File) continue;
      final name = e.uri.pathSegments.last;
      if (!name.endsWith('.c')) continue;
      final i = int.tryParse(name.substring(0, name.length - 2));
      if (i == null || i >= chunks || (await e.length()) != _chunkLen(i)) {
        await e.delete().catchError((_) => e);
        continue;
      }
      _have[i] = 1;
    }
    _cacheBytes = await _dirSize(_root);
    if (_have[0] == 0) {
      await _store(0, await first.readAll());
    } else {
      await first.body.drain<void>();
    }

    _refreshTimer = Timer.periodic(_tokenRefresh, (_) {
      unawaited(_refreshUrl().then((_) {}, onError: (_) {}));
    });
    for (var i = 0; i < _workers; i++) {
      _workersDone.add(_prefetchLoop());
    }
  }

  // ---- credentials ---------------------------------------------------------

  Future<Uri> _currentUrl() async => _upstream ??= await _urlProvider();

  /// Re-mints the view token; concurrent callers share one refresh.
  Future<Uri> _refreshUrl() {
    return _refreshing ??= _urlProvider(force: true).then((u) {
      _upstream = u;
      return u;
    }).whenComplete(() => _refreshing = null);
  }

  // ---- prefetch ------------------------------------------------------------

  int get _chunks => _have.length;

  int _chunkLen(int i) =>
      i == _chunks - 1 ? _total - i * chunkSize : chunkSize;

  File _chunkFile(int i) => File('${_dir.path}/$i.c');

  int? _nextMissing() {
    final limit = _cursor + (readAheadBytes ~/ chunkSize);
    for (var i = _cursor; i < _chunks && i <= limit; i++) {
      if (_have[i] == 0 && !_inFlight.contains(i)) return i;
    }
    return null;
  }

  Future<void> _prefetchLoop() async {
    var failures = 0;
    while (!_closed) {
      final i = _nextMissing();
      if (i == null) {
        _wake ??= Completer<void>();
        await _wake!.future;
        continue;
      }
      _inFlight.add(i);
      try {
        final start = i * chunkSize;
        final c = await _fetch(start, start + _chunkLen(i) - 1);
        await _store(i, await c.readAll());
        failures = 0;
      } catch (_) {
        if (_closed) return;
        failures++;
        await Future<void>.delayed(
            Duration(seconds: failures > 5 ? 10 : failures * 2));
      } finally {
        _inFlight.remove(i);
      }
    }
  }

  void _kick() {
    final w = _wake;
    _wake = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  Future<void> _store(int i, Uint8List bytes) async {
    if (_closed || _have[i] == 1) return;
    final tmp = File('${_dir.path}/$i.part');
    await tmp.writeAsBytes(bytes, flush: true);
    if (_closed) {
      await tmp.delete().catchError((_) => tmp);
      return;
    }
    await tmp.rename(_chunkFile(i).path);
    _have[i] = 1;
    _cacheBytes += bytes.length;
    final w = _waiters.remove(i);
    if (w != null && !w.isCompleted) w.complete();
    if (_cacheBytes > cacheLimitBytes) await _evict();
  }

  /// Keeps the cache under [cacheLimitBytes]: other files first (LRU), then
  /// this file's chunks furthest behind the playback position.
  Future<void> _evict() async {
    if (_evicting) return;
    _evicting = true;
    try {
      final others = <Directory, DateTime>{};
      await for (final e in _root.list()) {
        if (e is Directory && e.path != _dir.path) {
          others[e] = (await e.stat()).modified;
        }
      }
      final byAge = others.keys.toList()
        ..sort((a, b) => others[a]!.compareTo(others[b]!));
      for (final d in byAge) {
        if (_cacheBytes <= cacheLimitBytes) return;
        final size = await _dirSize(d);
        try {
          await d.delete(recursive: true);
          _cacheBytes -= size;
        } catch (_) {}
      }
      // Still over: drop played chunks of this file, oldest position first.
      final keepFrom = max(0, _cursor - 2);
      for (var i = 0; i < keepFrom && _cacheBytes > cacheLimitBytes; i++) {
        if (_have[i] == 0) continue;
        try {
          await _chunkFile(i).delete();
        } catch (_) {}
        _have[i] = 0;
        _cacheBytes -= _chunkLen(i);
      }
    } catch (_) {
    } finally {
      _evicting = false;
    }
  }

  Future<void> _ensure(int i) async {
    if (_have[i] == 1) return;
    _cursor = i;
    _kick();
    final w = _waiters.putIfAbsent(i, () => Completer<void>());
    // If no worker picks it up soon (all busy far ahead), fetch directly.
    await w.future.timeout(const Duration(seconds: 20), onTimeout: () async {
      if (_have[i] == 1) return;
      final start = i * chunkSize;
      final c = await _fetch(start, start + _chunkLen(i) - 1);
      await _store(i, await c.readAll());
    });
  }

  // ---- upstream ------------------------------------------------------------

  Future<_Chunk> _fetch(int start, int end, {bool retried = false}) async {
    final url = await _currentUrl();
    final headers = await _headersProvider();
    final req = await _client.getUrl(url);
    headers.forEach(req.headers.set);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    final resp = await req.close();
    final code = resp.statusCode;
    if ((code == HttpStatus.unauthorized || code == HttpStatus.forbidden) &&
        !retried) {
      // Expired view token or JWT: refresh both and retry once.
      await resp.drain<void>();
      await _refreshUrl();
      return _fetch(start, end, retried: true);
    }
    if (code != HttpStatus.partialContent) {
      await resp.drain<void>();
      throw HttpException('upstream $code', uri: url);
    }
    final cr = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
    final m = RegExp(r'bytes (\d+)-(\d+)/(\d+)').firstMatch(cr);
    if (m == null) {
      await resp.drain<void>();
      throw HttpException('bad Content-Range "$cr"', uri: url);
    }
    return _Chunk(resp, int.parse(m[3]!), resp.headers.contentType?.toString());
  }

  // ---- player side ---------------------------------------------------------

  Future<void> _handle(HttpRequest req) async {
    final out = req.response;
    if (req.uri.path != '/media/$_secret') {
      out.statusCode = HttpStatus.notFound;
      await out.close();
      return;
    }
    try {
      var start = 0;
      int? want;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      final m =
          range == null ? null : RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
      if (m != null && m[1]!.isNotEmpty) {
        start = int.parse(m[1]!);
        if (m[2]!.isNotEmpty) want = int.parse(m[2]!);
      }
      if (start >= _total) {
        out.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        out.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$_total');
        await out.close();
        return;
      }
      final last = (want == null || want >= _total) ? _total - 1 : want;

      out.statusCode = range == null ? HttpStatus.ok : HttpStatus.partialContent;
      out.headers
        ..set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..contentLength = last - start + 1;
      if (_contentType != null) {
        out.headers.set(HttpHeaders.contentTypeHeader, _contentType!);
      }
      if (range != null) {
        out.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes $start-$last/$_total');
      }
      if (req.method == 'HEAD') {
        await out.close();
        return;
      }

      var pos = start;
      while (pos <= last && !_closed) {
        final i = pos ~/ chunkSize;
        _cursor = i;
        _kick();
        await _ensure(i);
        final chunkStart = i * chunkSize;
        final chunkEnd = chunkStart + _chunkLen(i) - 1;
        final end = chunkEnd < last ? chunkEnd : last;
        final f = await _chunkFile(i).open();
        try {
          await f.setPosition(pos - chunkStart);
          out.add(await f.read(end - pos + 1));
        } finally {
          await f.close();
        }
        await out.flush();
        pos = end + 1;
      }
      await out.close();
    } catch (_) {
      // Player went away (seek/close) or upstream failed: drop the socket.
      await out.close().catchError((_) {});
    }
  }

  // ---- housekeeping --------------------------------------------------------

  /// Drops the earlier single-file cache format (`<key>.bin` / `.map`).
  Future<void> _removeLegacyCache() async {
    try {
      await for (final e in _root.list()) {
        if (e is File && (e.path.endsWith('.bin') || e.path.endsWith('.map'))) {
          await e.delete();
        }
      }
    } catch (_) {}
  }

  static Future<int> _dirSize(Directory d) async {
    var n = 0;
    try {
      await for (final e in d.list(recursive: true)) {
        if (e is File) n += await e.length();
      }
    } catch (_) {}
    return n;
  }

  static String _randomHex(int bytes) {
    final r = Random.secure();
    return List.generate(bytes, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'))
        .join();
  }

  /// FNV-1a 32-bit (twice, different seeds) as hex — stable directory name
  /// for a cache key across app runs.
  static String _hash(String s) {
    String fnv(int seed) {
      var h = seed;
      for (final c in s.codeUnits) {
        h ^= c;
        h = (h * 0x01000193) & 0xFFFFFFFF;
      }
      return h.toRadixString(16).padLeft(8, '0');
    }

    return fnv(0x811c9dc5) + fnv(0x01000193);
  }
}

extension on Directory {
  /// Marks the directory as recently used for LRU eviction.
  Future<void> setLastModifiedCompat(DateTime t) async {
    try {
      final f = File('$path/.used');
      await f.writeAsString(t.toIso8601String(), flush: true);
    } catch (_) {}
  }
}

class _Chunk {
  _Chunk(this.body, this.total, this.contentType);
  final HttpClientResponse body;
  final int total;
  final String? contentType;

  Future<Uint8List> readAll() async {
    final b = BytesBuilder(copy: false);
    await for (final part in body) {
      b.add(part);
    }
    return b.takeBytes();
  }
}

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

/// Loopback HTTP proxy with a read-ahead disk cache for Quantum v2
/// `/api/media/stream`.
///
/// The server only answers byte-range requests capped at 4 MiB (416 for a
/// plain GET), while platform players (ExoPlayer via video_player) want one
/// continuous body. The proxy serves the player on 127.0.0.1 from a sparse
/// cache file, and a background prefetcher keeps downloading ahead of the
/// playback position — also while playback is paused — so heavy files
/// (4K remuxes) can buffer up before/while watching.
///
/// Cache layout: `<cache>/media_cache/<key>.bin` (sparse data file) and
/// `<key>.map` (one byte per 4 MiB chunk, 1 = present), so a reopened file
/// resumes with what it already has. Total size is capped LRU by mtime.
class MediaStreamProxy {
  MediaStreamProxy._(this._server, this._upstream, this._headers, this._dir,
      this._key, {required this.readAheadBytes, required this.cacheLimitBytes}) {
    _server.listen(_handle, onError: (_) {});
  }

  /// Upstream range cap enforced by the server.
  static const int chunkSize = 4 << 20;

  /// Parallel upstream connections used by the prefetcher.
  static const int _workers = 6;

  final HttpServer _server;
  final Uri _upstream;
  final Map<String, String> _headers;
  final Directory _dir;
  final String _key;

  /// How far ahead of the playback position to keep downloading.
  final int readAheadBytes;

  /// Upper bound for the whole media cache directory.
  final int cacheLimitBytes;

  final HttpClient _client = HttpClient()..idleTimeout = const Duration(seconds: 30);

  int _total = -1;
  String? _contentType;
  late Uint8List _have; // per-chunk presence
  RandomAccessFile? _data;
  RandomAccessFile? _map;
  Future<void> _io = Future.value(); // serialises file writes
  final Map<int, Completer<void>> _waiters = {};
  final Set<int> _inFlight = {};
  int _cursor = 0; // chunk the player is currently reading
  bool _closed = false;
  Completer<void>? _wake;

  /// Starts a proxy for [upstream] with auth [headers]. [cacheKey] should
  /// identify the file stably across sessions (e.g. `source:path:size`);
  /// it must not contain the per-session view token.
  static Future<MediaStreamProxy> start(
    Uri upstream,
    Map<String, String> headers, {
    required String cacheKey,
    int readAheadBytes = 3 << 30,
    int cacheLimitBytes = 8 << 30,
  }) async {
    final base = await getApplicationCacheDirectory();
    final dir = Directory('${base.path}/media_cache');
    await dir.create(recursive: true);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final p = MediaStreamProxy._(
        server, upstream, Map.of(headers), dir, _hash(cacheKey),
        readAheadBytes: readAheadBytes, cacheLimitBytes: cacheLimitBytes);
    await p._open();
    return p;
  }

  /// URL the player should open.
  Uri get url => Uri(
      scheme: 'http', host: '127.0.0.1', port: _server.port, path: '/media');

  /// Bytes of the file already on disk (for UI).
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
    _closed = true;
    _wake?.complete();
    for (final w in _waiters.values) {
      if (!w.isCompleted) w.completeError(StateError('closed'));
    }
    _client.close(force: true);
    await _server.close(force: true);
    await _io;
    await _data?.close();
    await _map?.close();
    await _trimCache();
  }

  // ---- setup ---------------------------------------------------------------

  Future<void> _open() async {
    // Probe the first chunk: learns size + type and seeds the cache.
    final first = await _fetch(0, chunkSize - 1);
    _total = first.total;
    _contentType = first.contentType;
    final chunks = (_total + chunkSize - 1) ~/ chunkSize;

    final dataFile = File('${_dir.path}/$_key.bin');
    final mapFile = File('${_dir.path}/$_key.map');
    var have = Uint8List(chunks);
    if (await mapFile.exists() && await dataFile.exists()) {
      final bytes = await mapFile.readAsBytes();
      if (bytes.length == chunks) have = Uint8List.fromList(bytes);
    }
    _have = have;
    _data = await dataFile.open(mode: FileMode.append);
    _map = await mapFile.open(mode: FileMode.append);
    if ((await _map!.length()) != chunks) {
      await _map!.setPosition(0);
      await _map!.writeFrom(_have);
    }
    final now = DateTime.now();
    await dataFile.setLastModified(now);

    if (_have[0] == 0) {
      await _store(0, await first.readAll());
    } else {
      await first.body.drain<void>();
    }
    for (var i = 0; i < _workers; i++) {
      unawaited(_prefetchLoop());
    }
  }

  // ---- prefetch ------------------------------------------------------------

  int get _chunks => _have.length;

  int _chunkLen(int i) =>
      i == _chunks - 1 ? _total - i * chunkSize : chunkSize;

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

  Future<void> _store(int i, Uint8List bytes) {
    final op = _io.then((_) async {
      if (_closed) return;
      await _data!.setPosition(i * chunkSize);
      await _data!.writeFrom(bytes);
      await _map!.setPosition(i);
      await _map!.writeByte(1);
      _have[i] = 1;
    });
    _io = op.catchError((_) {});
    return op.then((_) {
      final w = _waiters.remove(i);
      if (w != null && !w.isCompleted) w.complete();
    });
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

  Future<_Chunk> _fetch(int start, int end) async {
    final req = await _client.getUrl(_upstream);
    _headers.forEach(req.headers.set);
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    final resp = await req.close();
    if (resp.statusCode != HttpStatus.partialContent) {
      await resp.drain<void>();
      throw HttpException('upstream ${resp.statusCode}', uri: _upstream);
    }
    final cr = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
    final m = RegExp(r'bytes (\d+)-(\d+)/(\d+)').firstMatch(cr);
    if (m == null) {
      await resp.drain<void>();
      throw HttpException('bad Content-Range "$cr"', uri: _upstream);
    }
    return _Chunk(resp, int.parse(m[3]!), resp.headers.contentType?.toString());
  }

  // ---- player side ---------------------------------------------------------

  Future<void> _handle(HttpRequest req) async {
    final out = req.response;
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

      final reader = await File('${_dir.path}/$_key.bin').open();
      try {
        var pos = start;
        while (pos <= last && !_closed) {
          final i = pos ~/ chunkSize;
          _cursor = i;
          _kick();
          await _ensure(i);
          final chunkEnd = i * chunkSize + _chunkLen(i) - 1;
          final end = chunkEnd < last ? chunkEnd : last;
          await reader.setPosition(pos);
          out.add(await reader.read(end - pos + 1));
          await out.flush();
          pos = end + 1;
        }
      } finally {
        await reader.close();
      }
      await out.close();
    } catch (_) {
      // Player went away (seek/close) or upstream failed: drop the socket.
      await out.close().catchError((_) {});
    }
  }

  // ---- housekeeping --------------------------------------------------------

  Future<void> _trimCache() async {
    try {
      final files = <File, FileStat>{};
      await for (final e in _dir.list()) {
        if (e is File && e.path.endsWith('.bin')) files[e] = await e.stat();
      }
      var used = files.values.fold<int>(0, (a, s) => a + s.size);
      final byAge = files.keys.toList()
        ..sort((a, b) => files[a]!.modified.compareTo(files[b]!.modified));
      for (final f in byAge) {
        if (used <= cacheLimitBytes) break;
        if (f.path.endsWith('$_key.bin')) continue;
        used -= files[f]!.size;
        await f.delete();
        final map = File(f.path.replaceFirst(RegExp(r'\.bin$'), '.map'));
        if (await map.exists()) await map.delete();
      }
    } catch (_) {}
  }

  /// FNV-1a 32-bit (twice, different seeds) as hex — stable file name for
  /// a cache key across app runs.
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

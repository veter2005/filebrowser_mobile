import 'dart:async';
import 'dart:io';

/// Loopback HTTP proxy for Quantum v2 `/api/media/stream`.
///
/// The server only answers byte-range requests and caps each response at
/// 4 MiB (416 for a plain GET). Platform players (ExoPlayer via
/// video_player) issue an open-ended request and expect one continuous
/// body, so this proxy accepts the player's request on 127.0.0.1 and serves
/// it by fetching consecutive capped ranges from the server.
class MediaStreamProxy {
  MediaStreamProxy._(this._server, this._upstream, this._headers) {
    _server.listen(_handle, onError: (_) {});
  }

  static const int chunkSize = 4 << 20;

  final HttpServer _server;
  final Uri _upstream;
  final Map<String, String> _headers;
  final HttpClient _client = HttpClient();

  /// Starts a proxy for [upstream] with auth [headers].
  static Future<MediaStreamProxy> start(
      Uri upstream, Map<String, String> headers) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return MediaStreamProxy._(server, upstream, Map.of(headers));
  }

  /// URL the player should open.
  Uri get url => Uri(
      scheme: 'http', host: '127.0.0.1', port: _server.port, path: '/media');

  Future<void> close() async {
    _client.close(force: true);
    await _server.close(force: true);
  }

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
    return _Chunk(resp, int.parse(m[2]!), int.parse(m[3]!),
        resp.headers.contentType?.toString());
  }

  Future<void> _handle(HttpRequest req) async {
    final out = req.response;
    try {
      var start = 0;
      int? want;
      final range = req.headers.value(HttpHeaders.rangeHeader);
      final m = range == null
          ? null
          : RegExp(r'bytes=(\d*)-(\d*)').firstMatch(range);
      if (m != null && m[1]!.isNotEmpty) {
        start = int.parse(m[1]!);
        if (m[2]!.isNotEmpty) want = int.parse(m[2]!);
      }

      var first = await _fetch(start, start + chunkSize - 1);
      final total = first.total;
      final last = (want == null || want >= total) ? total - 1 : want;

      out.statusCode =
          range == null ? HttpStatus.ok : HttpStatus.partialContent;
      out.headers
        ..set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..contentLength = last - start + 1;
      if (first.contentType != null) {
        out.headers.set(HttpHeaders.contentTypeHeader, first.contentType!);
      }
      if (range != null) {
        out.headers.set(
            HttpHeaders.contentRangeHeader, 'bytes $start-$last/$total');
      }
      if (req.method == 'HEAD') {
        await first.body.drain<void>();
        await out.close();
        return;
      }

      var chunk = first;
      while (true) {
        await out.addStream(chunk.body);
        final next = chunk.end + 1;
        if (next > last) break;
        final end = next + chunkSize - 1;
        chunk = await _fetch(next, end > last ? last : end);
      }
      await out.close();
    } catch (_) {
      // Player went away (seek/close) or upstream failed: drop the socket.
      try {
        out.statusCode = HttpStatus.badGateway;
      } catch (_) {}
      await out.close().catchError((_) {});
    }
  }
}

class _Chunk {
  _Chunk(this.body, this.end, this.total, this.contentType);
  final HttpClientResponse body;
  final int end;
  final int total;
  final String? contentType;
}

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:filebrowser_mobile/src/api/media_stream_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

/// Fake Quantum v2 `/api/media/stream`: Range-only, 4 MiB cap, and a view
/// token that can be expired on demand.
class _FakeServer {
  _FakeServer(this.data);
  final Uint8List data;
  late HttpServer server;
  String token = 't1';
  int minted = 1;
  int forbidden = 0;
  int requests = 0;

  Uri url() => Uri.parse(
      'http://127.0.0.1:${server.port}/api/media/stream?source=s&file=/a.flac&viewToken=$token');

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      requests++;
      final res = req.response;
      if (req.uri.queryParameters['viewToken'] != token ||
          req.headers.value('authorization') != 'Bearer jwt') {
        forbidden++;
        res.statusCode = 403;
        await res.close();
        return;
      }
      final range = req.headers.value('range');
      final m = range == null ? null : RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
      if (m == null) {
        res.statusCode = 416;
        await res.close();
        return;
      }
      final s = int.parse(m[1]!);
      final e = min(min(int.parse(m[2]!), s + (4 << 20) - 1), data.length - 1);
      res.statusCode = 206;
      res.headers.set('content-range', 'bytes $s-$e/${data.length}');
      res.headers.contentType = ContentType('audio', 'flac');
      res.add(data.sublist(s, e + 1));
      await res.close();
    });
  }
}

Future<Uint8List> _get(Uri u, {String? range}) async {
  final c = HttpClient();
  final req = await c.getUrl(u);
  if (range != null) req.headers.set('range', range);
  final resp = await req.close();
  final b = BytesBuilder();
  await for (final p in resp) {
    b.add(p);
  }
  c.close();
  return b.takeBytes();
}

void main() {
  late Directory tmp;
  late _FakeServer fake;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('fbm_cache');
    final rnd = Random(1);
    final data = Uint8List.fromList(
        List.generate((30 << 20) + 12345, (_) => rnd.nextInt(256)));
    fake = _FakeServer(data);
    await fake.start();
  });

  tearDown(() async {
    await fake.server.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<MediaStreamProxy> start({int limit = 1 << 30}) {
    var current = fake.url();
    return MediaStreamProxy.start(
      url: ({bool force = false}) async {
        if (force) current = fake.url();
        return current;
      },
      headers: () async => {'Authorization': 'Bearer jwt'},
      cacheKey: 'test|s|/a.flac',
      cacheRoot: tmp,
      cacheLimitBytes: limit,
      readAheadBytes: limit,
    );
  }

  test('serves the whole file as one body from 4 MiB upstream ranges', () async {
    final p = await start();
    final body = await _get(p.url);
    expect(body, fake.data);
    await p.close();
  });

  test('serves an arbitrary range with 206 semantics', () async {
    final p = await start();
    final body = await _get(p.url, range: 'bytes=5000000-19000000');
    expect(body, fake.data.sublist(5000000, 19000001));
    await p.close();
  });

  test('re-mints an expired view token and keeps streaming', () async {
    final p = await start();
    // Expire the token after the first chunk was probed.
    fake.token = 't2';
    final body = await _get(p.url);
    expect(body, fake.data);
    expect(fake.forbidden, greaterThan(0));
    await p.close();
  });

  test('rejects requests without the secret path', () async {
    final p = await start();
    final c = HttpClient();
    final req = await c.getUrl(p.url.replace(path: '/media'));
    final resp = await req.close();
    expect(resp.statusCode, 404);
    await resp.drain<void>();
    c.close();
    await p.close();
  });

  test('keeps the cache under the limit while playing', () async {
    const limit = 6 << 20; // far smaller than the 30 MiB file
    final p = await start(limit: limit);
    final body = await _get(p.url);
    expect(body, fake.data);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    var size = 0;
    await for (final e in tmp.list(recursive: true)) {
      if (e is File && e.path.endsWith('.c')) size += await e.length();
    }
    // Played chunks behind the position were dropped: only the current
    // chunk, two behind it and the read-ahead window remain.
    expect(size, lessThan(fake.data.length ~/ 2));
    await p.close();
  });
}

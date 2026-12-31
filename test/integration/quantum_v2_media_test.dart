@Tags(['integration'])
library;

// Quantum v2-specific contracts against a REAL server (tool/serve.sh, default
// v2.1.0-stable): media streaming through /api/media/stream with a viewToken
// (range-only, 4 MiB cap) via MediaStreamProxy, the media metadata endpoint,
// and search with `scope=source:path`.

import 'dart:io';
import 'dart:typed_data';

import 'package:filebrowser_mobile/src/api/filebrowser_client.dart';
import 'package:filebrowser_mobile/src/api/media_stream_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

String get _baseUrl =>
    Platform.environment['FB_TEST_URL'] ?? 'http://localhost:8080';

const _media = '/Music/tone.flac'; // seeded by tool/serve.sh

Future<Uint8List> _get(Uri u) async {
  final c = HttpClient();
  try {
    final resp = await (await c.getUrl(u)).close();
    expect(resp.statusCode, 200);
    final b = BytesBuilder(copy: false);
    await for (final part in resp) {
      b.add(part);
    }
    return b.takeBytes();
  } finally {
    c.close();
  }
}

void main() {
  late FileBrowserClient client;
  late Directory cache;

  setUpAll(() async {
    client = FileBrowserClient(baseUrl: _baseUrl);
    await client.login('admin', 'admin12345');
    client.setSource('files');
    cache = await Directory.systemTemp.createTemp('fbm_it_cache');
  });

  tearDownAll(() async {
    if (await cache.exists()) await cache.delete(recursive: true);
  });

  test('mediaStreamUri uses /api/media/stream with a viewToken', () async {
    final u = await client.mediaStreamUri(_media);
    expect(u.path, endsWith('/api/media/stream'));
    expect(u.queryParameters['viewToken'], isNotEmpty);
    expect(u.queryParameters['file'], _media);
    expect(u.queryParameters['source'], 'files');
  });

  test('media/stream rejects a plain GET (range-only)', () async {
    final u = await client.mediaStreamUri(_media);
    final c = HttpClient();
    final req = await c.getUrl(u);
    client.authHeaders.forEach(req.headers.set);
    // v2 answers 416 for a GET without Range; it may also close the
    // connection while we read the error body.
    final resp = await req.close();
    await resp.drain<void>().catchError((_) {});
    c.close(force: true);
    expect(resp.statusCode, 416);
  });

  test('MediaStreamProxy serves the whole file identical to a download',
      () async {
    final expected = await client.downloadBytes(_media);
    expect(expected.length, greaterThan(8 << 20));
    final initial = await client.mediaStreamUri(_media);
    final proxy = await MediaStreamProxy.start(
      url: client.mediaStreamUrlProvider(_media, initial),
      headers: client.freshAuthHeaders,
      cacheKey: 'it|files|$_media',
      cacheRoot: cache,
    );
    try {
      final body = await _get(proxy.url);
      expect(body.length, expected.length);
      expect(body, expected);
    } finally {
      await proxy.close();
    }
  });

  test('forced URL refresh re-mints a usable view token', () async {
    final initial = await client.mediaStreamUri(_media);
    final provide = client.mediaStreamUrlProvider(_media, initial);
    final fresh = await provide(force: true);
    expect(fresh.path, endsWith('/api/media/stream'));
    expect(fresh.queryParameters['viewToken'], isNotEmpty);
  });

  test('media/metadata answers for a media file', () async {
    // The seeded file is random bytes, so tags may be empty; the call must
    // not throw either way.
    await client.mediaMetadata(_media, albumArt: true);
  });

  test('search with source:path scope finds a seeded file', () async {
    final hits = await client.search('/', 'alpha');
    expect(hits.map((h) => h.path).join(' '), contains('alpha.txt'));
  });
}

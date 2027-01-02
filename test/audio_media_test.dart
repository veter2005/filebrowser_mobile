import 'package:filebrowser_mobile/src/api/media_stream_proxy.dart';
import 'package:filebrowser_mobile/src/api/models.dart';
import 'package:filebrowser_mobile/src/media/audio_handler.dart';
import 'package:filebrowser_mobile/src/media/media_ids.dart';
import 'package:flutter_test/flutter_test.dart';

FbResource _r(String path, {bool dir = false}) => FbResource.fromJson({
      'path': path,
      'name': path.substring(path.lastIndexOf('/') + 1),
      'type': dir ? 'directory' : null,
      'size': 1,
    });

void main() {
  group('MediaIds', () {
    test('round-trips folder and file ids', () {
      expect(MediaIds.dirPath(MediaIds.dir('/Music/A')), '/Music/A');
      expect(MediaIds.filePath(MediaIds.file('/Music/A/1.flac')),
          '/Music/A/1.flac');
      expect(MediaIds.dirPath(MediaIds.file('/x')), isNull);
    });

    test('parent path and names', () {
      expect(MediaIds.parentPath('/Music/A/1.flac'), '/Music/A');
      expect(MediaIds.parentPath('/1.flac'), '/');
      expect(MediaIds.parentPath('/Music/A/'), '/Music');
      expect(MediaIds.name('/Music/A/'), 'A');
      expect(MediaIds.parentName('/1.flac'), isNull);
      expect(MediaIds.parentName('/Music/A/1.flac'), 'A');
    });
  });

  test('browseItems: folders first, then audio only, by name', () {
    final items = browseItems([
      _r('/M/b.mp3'),
      _r('/M/cover.jpg'),
      _r('/M/Zed', dir: true),
      _r('/M/A.flac'),
      _r('/M/alpha', dir: true),
    ]);
    expect(items.map((i) => i.title), ['alpha', 'Zed', 'A', 'b']);
    expect(items.map((i) => i.playable), [false, false, true, true]);
    expect(items[2].id, 'file:/M/A.flac');
  });

  test('searchItems: v2 paths without a slash become source-absolute', () {
    final items = searchItems([
      FbSearchResult(path: 'Music/Test/02_tone1k.mp3', isDir: false),
      FbSearchResult(path: 'Music/Test/', isDir: true),
      FbSearchResult(path: '/Music/old.flac', isDir: false),
      FbSearchResult(path: 'Music/cover.jpg', isDir: false),
    ]);
    expect(items.map((i) => i.id), [
      'file:/Music/Test/02_tone1k.mp3',
      'dir:/Music/Test/',
      'file:/Music/old.flac',
    ]);
    expect(items.first.album, 'Test');
  });

  test('trackTitleFromName strips extension and underscores', () {
    expect(trackTitleFromName('01_Intro.flac'), '01 Intro');
    expect(trackTitleFromName('noext'), 'noext');
  });

  test('isAudioName', () {
    expect(isAudioName('x.FLAC'), isTrue);
    expect(isAudioName('x.jpg'), isFalse);
    expect(isAudioName('flac'), isFalse);
  });

  test('media cache key: ignores the token, changes with the file version', () {
    FbResource file(int size) =>
        FbResource.fromJson({'path': '/a.mp4', 'name': 'a.mp4', 'size': size});
    Uri url(String token) => Uri.parse(
        'https://h/api/media/stream?source=s&file=/a.mp4&viewToken=$token');
    expect(mediaCacheKey(url('1'), file(5)), mediaCacheKey(url('2'), file(5)));
    expect(mediaCacheKey(url('1'), file(5)),
        isNot(mediaCacheKey(url('1'), file(6))));
  });

  test('pushRecent moves to the front, drops duplicates, caps the list', () {
    expect(pushRecent(['/a', '/b', '/c'], '/b', 3), ['/b', '/a', '/c']);
    expect(pushRecent(['/a', '/b', '/c'], '/d', 3), ['/d', '/a', '/b']);
  });
}

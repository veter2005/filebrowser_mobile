/// Media IDs exchanged with MediaBrowser clients (Android Auto).
///
/// `dir:<path>` is a browsable folder, `file:<path>` a playable track;
/// paths are source-relative as used by the REST API.
abstract final class MediaIds {
  static const resume = 'resume';
  static const recentTab = 'recents';
  static const locked = 'locked';

  static String dir(String path) => 'dir:$path';
  static String file(String path) => 'file:$path';

  static String? dirPath(String id) =>
      id.startsWith('dir:') ? id.substring(4) : null;
  static String? filePath(String id) =>
      id.startsWith('file:') ? id.substring(5) : null;

  static String parentPath(String path) {
    final trimmed =
        path.length > 1 && path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    final slash = trimmed.lastIndexOf('/');
    return slash <= 0 ? '/' : trimmed.substring(0, slash);
  }

  static String name(String path) {
    final trimmed =
        path.length > 1 && path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    return trimmed.substring(trimmed.lastIndexOf('/') + 1);
  }

  static String? parentName(String path) {
    final p = parentPath(path);
    return p == '/' ? null : name(p);
  }
}

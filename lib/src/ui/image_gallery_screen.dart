import 'dart:async';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/app_localizations.dart';
import '../api/filebrowser_client.dart';
import '../api/models.dart';
import '../media/orientation.dart';
import 'file_details_sheet.dart';
import 'item_actions.dart';

/// Full-screen, swipeable, pinch-to-zoom photo viewer over the images in a
/// directory. Uses the server's large preview (a transcoded JPEG) so exotic
/// formats (HEIC/RAW/etc.) still display.
class ImageGalleryScreen extends StatefulWidget {
  const ImageGalleryScreen({
    super.key,
    required this.client,
    required this.images,
    required this.initialIndex,
    this.actions,
    this.onChanged,
  });

  final FileBrowserClient client;
  final List<FbResource> images;
  final int initialIndex;

  /// The shared per-item flows; when present the app bar carries the full
  /// [ItemActionsMenu] for the image currently shown.
  final ItemActions? actions;

  /// Invoked after a rename/delete here changed the server, so the screen
  /// beneath (the browser) can refresh its listing.
  final VoidCallback? onChanged;

  @override
  State<ImageGalleryScreen> createState() => _ImageGalleryScreenState();
}

/// Fits the photo a hair inside the screen. At exactly "contained" rounding
/// can make it wider than the screen by a fraction of a pixel; photo_view then
/// takes the first swipe as panning and the page does not turn.
@visibleForTesting
final photoFit = PhotoViewComputedScale.contained * 0.9999;

/// Drops zoom and pan so the photo is fitted again on the next layout.
///
/// [PhotoViewController.reset] alone leaves the scale state at "zoomed out",
/// and photo_view then ignores every later change of the screen or photo size.
@visibleForTesting
void refitPhoto(
    PhotoViewController controller, PhotoViewScaleStateController scaleState) {
  controller.reset();
  scaleState.setInvisibly(PhotoViewScaleState.initial);
}

class _ImageGalleryScreenState extends State<ImageGalleryScreen> {
  late final PageController _pageController;
  late int _index;

  // Own mutable copy of the pages: a deleted image is dropped from the gallery
  // in place (like the OS gallery) rather than closing the whole viewer.
  late final List<FbResource> _images = [...widget.images];

  /// Manual quarter turns per image path (0..3), and their controllers.
  final Map<String, int> _turns = {};
  final Map<String, PhotoViewController> _controllers = {};
  final Map<String, PhotoViewScaleStateController> _scaleStates = {};

  /// Decoded preview size per path, for orientation by aspect ratio.
  final Map<String, Size> _sizes = {};

  /// Images the server cannot preview (HEIC without ffmpeg): the original is
  /// shown instead, Android decodes it.
  final Set<String> _noPreview = {};
  OrientationMode _mode = OrientationMode.auto;
  bool _chrome = true;

  static const _kMode = 'photo_orientation_mode';

  @override
  void initState() {
    super.initState();
    MediaViewers.enter();
    _index = widget.initialIndex;
    _pageController = PageController(initialPage: _index);
    unawaited(_loadMode());
  }

  @override
  void dispose() {
    _pageController.dispose();
    for (final c in _controllers.values) {
      c.dispose();
    }
    for (final c in _scaleStates.values) {
      c.dispose();
    }
    unawaited(MediaViewers.leave());
    super.dispose();
  }

  Future<void> _loadMode() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_kMode);
    _mode = OrientationMode.values.where((m) => m.name == name).firstOrNull ??
        OrientationMode.auto;
    if (mounted) setState(() {});
    await _applyOrientation();
  }

  /// Aspect (w/h) of the current image as displayed, i.e. after manual turns.
  double get _aspect {
    final path = _images[_index].path;
    final size = _sizes[path];
    if (size == null || size.height == 0) return 0;
    final a = size.width / size.height;
    return (_turns[path] ?? 0).isOdd ? 1 / a : a;
  }

  Future<void> _applyOrientation() async {
    if (!mounted) return;
    await SystemChrome.setPreferredOrientations(orientationsFor(_mode, _aspect));
  }

  Future<void> _cycleMode() async {
    setState(() => _mode = _mode.next);
    await _applyOrientation();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kMode, _mode.name);
  }

  static String _modeLabel(OrientationMode m) => switch (m) {
        OrientationMode.auto => 'Rotation: auto (by photo)',
        OrientationMode.landscape => 'Rotation: landscape',
        OrientationMode.portrait => 'Rotation: portrait',
        OrientationMode.sensor => 'Rotation: sensor',
      };

  static IconData _modeIcon(OrientationMode m) => switch (m) {
        OrientationMode.auto => Icons.screen_rotation,
        OrientationMode.landscape => Icons.stay_current_landscape,
        OrientationMode.portrait => Icons.stay_current_portrait,
        OrientationMode.sensor => Icons.screen_rotation_alt,
      };

  PhotoViewController _controllerFor(String path) =>
      _controllers.putIfAbsent(path, PhotoViewController.new);

  PhotoViewScaleStateController _scaleStateFor(String path) =>
      _scaleStates.putIfAbsent(path, PhotoViewScaleStateController.new);

  /// Rotates the current image by [dir] quarter turns (1 = clockwise) and
  /// fits it to the screen again.
  void _rotate(int dir) {
    final path = _images[_index].path;
    setState(() => _turns[path] = ((_turns[path] ?? 0) + dir) % 4);
    refitPhoto(_controllerFor(path), _scaleStateFor(path));
    unawaited(_applyOrientation());
  }

  /// A two-finger twist snaps to the nearest quarter turn, so a pinch zoom
  /// never leaves the photo slightly tilted.
  void _snapTwist(String path) {
    final c = _controllerFor(path);
    final quarters = (c.rotation / (math.pi / 2)).round();
    if (quarters % 4 != 0 && _images[_index].path == path) {
      _rotate(quarters);
    } else {
      c.rotation = 0;
    }
  }

  /// Resolves the preview's pixel size once, then re-evaluates orientation.
  void _measure(String path, ImageProvider provider) {
    if (_sizes.containsKey(path)) return;
    _sizes[path] = Size.zero;
    final stream = provider.resolve(ImageConfiguration.empty);
    late final ImageStreamListener l;
    l = ImageStreamListener((info, _) {
      _sizes[path] =
          Size(info.image.width.toDouble(), info.image.height.toDouble());
      stream.removeListener(l);
      // A cached image answers synchronously, i.e. during build.
      scheduleMicrotask(() {
        if (!mounted) return;
        setState(() {});
        if (_images[_index].path == path) unawaited(_applyOrientation());
      });
    }, onError: (_, __) => stream.removeListener(l));
    stream.addListener(l);
  }

  ImageProvider _providerFor(String path) {
    final original = _noPreview.contains(path);
    final client = widget.client;
    final provider = CachedNetworkImageProvider(
      (original
              ? client.rawUri(path, inline: true)
              : client.previewUri(path, size: 'large'))
          .toString(),
      headers: client.authHeaders,
    );
    // Originals have any size; cap what is decoded into memory.
    return original
        ? ResizeImage(provider,
            width: 4096, height: 4096, policy: ResizeImagePolicy.fit)
        : provider;
  }

  /// Called from the error builder, i.e. during build.
  void _useOriginal(String path) {
    if (_noPreview.contains(path)) return;
    scheduleMicrotask(() {
      if (!mounted || !_noPreview.add(path)) return;
      setState(() => _sizes.remove(path));
    });
  }

  void _toggleChrome() {
    setState(() => _chrome = !_chrome);
    unawaited(SystemChrome.setEnabledSystemUIMode(
        _chrome ? SystemUiMode.edgeToEdge : SystemUiMode.immersiveSticky));
  }

  /// The shown image was renamed: its path (and preview URL) changed, so
  /// notify the browser and close rather than display a stale page. Invoked
  /// after an async flow, hence the mounted guards here and in
  /// [_handleDeleted].
  void _handleRenamed() {
    widget.onChanged?.call();
    if (mounted) Navigator.of(context).pop();
  }

  /// The shown image was deleted: drop its page and stay on the neighbour,
  /// closing only when it was the last one.
  void _handleDeleted() {
    widget.onChanged?.call();
    if (!mounted) return;
    if (_images.length <= 1) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _images.removeAt(_index);
      if (_index >= _images.length) _index = _images.length - 1;
    });
    _pageController.jumpToPage(_index);
  }

  @override
  Widget build(BuildContext context) {
    final current = _images[_index];
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: !_chrome ? null : AppBar(
        backgroundColor: Colors.black54,
        foregroundColor: Colors.white,
        title: Text(
          AppLocalizations.of(context)
              .galleryTitle(_index + 1, _images.length, current.name),
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 15),
        ),
        actions: [
          // Portrait has no room for both next to the file name.
          if (MediaQuery.orientationOf(context) == Orientation.landscape)
            IconButton(
              icon: const Icon(Icons.rotate_left),
              tooltip: 'Rotate left',
              onPressed: () => _rotate(-1),
            ),
          IconButton(
            icon: const Icon(Icons.rotate_right),
            tooltip: 'Rotate right',
            onPressed: () => _rotate(1),
          ),
          IconButton(
            icon: Icon(_modeIcon(_mode)),
            tooltip: _modeLabel(_mode),
            onPressed: _cycleMode,
          ),
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: AppLocalizations.of(context).actionDetails,
            onPressed: () => FileDetailsSheet.show(
              context,
              resource: current,
              client: widget.client,
            ),
          ),
          if (widget.actions != null)
            ItemActionsMenu(
              actions: widget.actions!,
              resource: current,
              onRenamed: _handleRenamed,
              onDeleted: _handleDeleted,
            ),
        ],
      ),
      body: Padding(
        // With the bars shown, keep the photo clear of the car's side bar.
        padding: _chrome
            ? MediaQuery.paddingOf(context).copyWith(top: 0, bottom: 0)
            : EdgeInsets.zero,
        child: PhotoViewGallery.builder(
        pageController: _pageController,
        // Two-finger twist rotates too, see [_snapTwist].
        enableRotation: true,
        itemCount: _images.length,
        onPageChanged: (i) {
          setState(() => _index = i);
          unawaited(_applyOrientation());
        },
        backgroundDecoration: const BoxDecoration(color: Colors.black),
        loadingBuilder: (_, __) =>
            const Center(child: CircularProgressIndicator()),
        builder: (context, i) {
          final item = _images[i];
          final provider = _providerFor(item.path);
          _measure(item.path, provider);
          final turns = _turns[item.path] ?? 0;
          final size = _sizes[item.path] ?? Size.zero;
          return PhotoViewGalleryPageOptions.customChild(
            // The turned size, so that "contained" fits the turned photo.
            childSize: size.isEmpty
                ? null
                : turns.isOdd
                    ? size.flipped
                    : size,
            controller: _controllerFor(item.path),
            scaleStateController: _scaleStateFor(item.path),
            onScaleEnd: (_, __, ___) => _snapTwist(item.path),
            onTapUp: (_, __, ___) => _toggleChrome(),
            initialScale: photoFit,
            minScale: photoFit,
            maxScale: PhotoViewComputedScale.covered * 4,
            heroAttributes: PhotoViewHeroAttributes(tag: item.path),
            child: RotatedBox(
              quarterTurns: turns,
              child: Image(
                image: provider,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                frameBuilder: (_, child, frame, sync) => frame == null && !sync
                    ? const Center(child: CircularProgressIndicator())
                    : child,
                errorBuilder: (_, __, ___) {
                  final failed = _noPreview.contains(item.path);
                  _useOriginal(item.path);
                  return Center(
                    child: failed
                        ? const Icon(Icons.broken_image,
                            color: Colors.white54, size: 64)
                        : const CircularProgressIndicator(),
                  );
                },
              ),
            ),
          );
        },
      )),
    );
  }
}

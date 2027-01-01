import 'dart:async';

import 'package:chewie/chewie.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

import '../../l10n/app_localizations.dart';
import '../api/filebrowser_client.dart';
import '../api/media_stream_proxy.dart';
import '../api/models.dart';
import '../media/orientation.dart';
import 'error_display.dart';
import 'file_details_sheet.dart';
import 'item_actions.dart';

/// Streams a video from the server (Range-enabled download endpoint) with native
/// controls. Auth is passed via the `Authorization: Bearer` HTTP header.
class VideoPlayerScreen extends StatefulWidget {
  const VideoPlayerScreen({
    super.key,
    required this.url,
    required this.headers,
    required this.title,
    this.resource,
    this.client,
    this.actions,
    this.onChanged,
    this.siblings = const [],
    this.onOpenSibling,
  });

  /// Videos of the same folder (in browser order) for previous/next.
  final List<FbResource> siblings;

  /// Replaces this screen with [FbResource] from [siblings].
  final void Function(FbResource next)? onOpenSibling;

  final Uri url;
  final Map<String, String> headers;
  final String title;

  /// The file behind this stream; when supplied (together with [client]) an
  /// "Info" action exposes its [FileDetailsSheet].
  final FbResource? resource;
  final FileBrowserClient? client;

  /// The shared per-item flows; when supplied (together with [resource]) the
  /// app bar carries the full [ItemActionsMenu].
  final ItemActions? actions;

  /// Invoked after a rename/delete here changed the server, so the screen
  /// beneath (the browser) can refresh its listing.
  final VoidCallback? onChanged;

  @override
  State<VideoPlayerScreen> createState() => _VideoPlayerScreenState();
}

class _VideoPlayerScreenState extends State<VideoPlayerScreen> {
  VideoPlayerController? _video;
  ChewieController? _chewie;
  String? _error;
  MediaStreamProxy? _proxy;
  Timer? _cacheTick;
  OrientationMode _mode = OrientationMode.auto;
  String? _hint;
  Timer? _hintTimer;
  double _volume = 1;
  double? _brightness;
  bool _autoNextDone = false;
  bool? _wasLandscape;

  /// Back / rotate / next buttons of the full-screen landscape view, which
  /// has no app bar. Shown for a few seconds after a touch, like the
  /// player's own controls.
  bool _overlay = true;
  Timer? _overlayTimer;

  static final _overlayStyle =
      IconButton.styleFrom(backgroundColor: Colors.black45);

  void _showOverlay() {
    _overlayTimer?.cancel();
    if (!_overlay) setState(() => _overlay = true);
    _overlayTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _overlay = false);
    });
  }

  static const _kMode = 'video_orientation_mode';

  @override
  void initState() {
    super.initState();
    MediaViewers.enter();
    unawaited(_loadMode());
    _init();
  }

  Future<void> _loadMode() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_kMode);
    _mode = OrientationMode.values
            .where((m) => m.name == name)
            .firstOrNull ??
        OrientationMode.auto;
    await _applyOrientation();
  }

  double get _aspect {
    final v = _video?.value;
    return v != null && v.isInitialized ? v.aspectRatio : 0;
  }

  Future<void> _applyOrientation() async {
    if (!mounted) return;
    await SystemChrome.setPreferredOrientations(orientationsFor(_mode, _aspect));
  }

  Future<void> _cycleMode() async {
    setState(() => _mode = _mode.next);
    _showHint(_modeLabel(_mode));
    await _applyOrientation();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kMode, _mode.name);
  }

  static String _modeLabel(OrientationMode m) => switch (m) {
        OrientationMode.auto => 'Rotation: auto (by video)',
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

  void _showHint(String text) {
    _hintTimer?.cancel();
    setState(() => _hint = text);
    _hintTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _hint = null);
    });
  }

  int get _siblingIndex =>
      widget.siblings.indexWhere((r) => r.path == widget.resource?.path);

  FbResource? _sibling(int delta) {
    final i = _siblingIndex;
    if (i < 0) return null;
    final j = i + delta;
    return j >= 0 && j < widget.siblings.length ? widget.siblings[j] : null;
  }

  void _openSibling(int delta) {
    final r = _sibling(delta);
    if (r != null) widget.onOpenSibling?.call(r);
  }

  Future<void> _seekBy(int seconds) async {
    final v = _video;
    if (v == null) return;
    final target = v.value.position + Duration(seconds: seconds);
    await v.seekTo(target < Duration.zero ? Duration.zero : target);
    _showHint(seconds > 0 ? '+${seconds}s' : '${seconds}s');
  }

  Future<void> _dragAdjust(DragUpdateDetails d, Size size) async {
    final delta = -d.primaryDelta! / (size.height * 0.8);
    if (d.localPosition.dx > size.width / 2) {
      _volume = (_volume + delta).clamp(0.0, 1.0);
      await _video?.setVolume(_volume);
      _showHint('Volume ${(_volume * 100).round()}%');
    } else {
      try {
        _brightness ??= await ScreenBrightness.instance.application;
        _brightness = (_brightness! + delta).clamp(0.02, 1.0);
        await ScreenBrightness.instance
            .setApplicationScreenBrightness(_brightness!);
        _showHint('Brightness ${(_brightness! * 100).round()}%');
      } catch (_) {}
    }
  }

  void _onVideoTick() {
    final v = _video?.value;
    if (v == null || _autoNextDone || !v.isInitialized) return;
    if (v.duration > Duration.zero &&
        !v.isPlaying &&
        v.position >= v.duration - const Duration(milliseconds: 300) &&
        _sibling(1) != null) {
      _autoNextDone = true;
      _openSibling(1);
    }
  }

  Future<void> _init() async {
    try {
      // Quantum v2 media/stream serves only capped byte ranges; bridge it
      // through a loopback proxy that presents one continuous resource.
      final VideoPlayerController video;
      if (widget.url.path.endsWith('/media/stream')) {
        final client = widget.client;
        final path = widget.resource?.path;
        final proxy = await MediaStreamProxy.start(
          url: client != null && path != null
              ? client.mediaStreamUrlProvider(path, widget.url)
              : ({bool force = false}) async => widget.url,
          headers: client != null
              ? client.freshAuthHeaders
              : () async => widget.headers,
          cacheKey: mediaCacheKey(widget.url, widget.resource),
        );
        _proxy = proxy;
        _cacheTick = Timer.periodic(const Duration(seconds: 2), (_) {
          if (mounted) setState(() {});
        });
        video = VideoPlayerController.networkUrl(proxy.url,
            videoPlayerOptions:
                VideoPlayerOptions(allowBackgroundPlayback: _isAudio));
      } else {
        video = VideoPlayerController.networkUrl(widget.url,
            httpHeaders: widget.headers);
      }
      await video.initialize();
      if (!mounted) {
        await video.dispose();
        return;
      }
      video.addListener(_onVideoTick);
      setState(() {
        _video = video;
        _chewie = ChewieController(
          videoPlayerController: video,
          autoPlay: true,
          looping: false,
          aspectRatio: _isAudio ? 1 : video.value.aspectRatio,
          // Orientation is ours (auto by aspect / manual lock); chewie's
          // own full-screen route would fight it.
          allowFullScreen: false,
          additionalOptions: (_) => [
            OptionItem(
              onTap: (ctx) {
                Navigator.of(ctx).pop();
                unawaited(_cycleMode());
              },
              iconData: _modeIcon(_mode.next),
              title: _modeLabel(_mode.next),
            ),
            if (_sibling(1) != null)
              OptionItem(
                onTap: (ctx) {
                  Navigator.of(ctx).pop();
                  _openSibling(1);
                },
                iconData: Icons.skip_next,
                title: 'Next video',
              ),
          ],
          // Audio has no picture: show a cover glyph and keep the controls
          // on screen instead of auto-hiding them over an empty frame.
          overlay: _isAudio
              ? const Center(child: Icon(Icons.music_note, size: 140))
              : null,
          hideControlsTimer:
              _isAudio ? const Duration(days: 1) : const Duration(seconds: 3),
        );
      });
      _showOverlay();
      await _applyOrientation();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  bool get _isAudio => widget.resource?.isAudio ?? false;

  static String _gb(int b) => (b / (1 << 30)).toStringAsFixed(1);

  @override
  void dispose() {
    _hintTimer?.cancel();
    _video?.removeListener(_onVideoTick);
    _overlayTimer?.cancel();
    unawaited(MediaViewers.leave());
    if (_brightness != null) {
      unawaited(ScreenBrightness.instance
          .resetApplicationScreenBrightness()
          .catchError((_) {}));
    }
    _chewie?.dispose();
    _video?.dispose();
    _cacheTick?.cancel();
    _proxy?.close();
    super.dispose();
  }

  /// The playing file was renamed or deleted: the stream URL is now stale, so
  /// notify the browser and close. Invoked after an async flow, hence the
  /// mounted guard.
  void _closeAfterChange() {
    widget.onChanged?.call();
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context);
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    if (landscape != _wasLandscape) {
      _wasLandscape = landscape;
      unawaited(SystemChrome.setEnabledSystemUIMode(
          landscape ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge));
    }
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: landscape ? null : AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.title, overflow: TextOverflow.ellipsis),
            if (_proxy != null && _proxy!.totalBytes > 0)
              Text(
                'Cache ${_gb(_proxy!.cachedBytes)} / ${_gb(_proxy!.totalBytes)} GB',
                style: Theme.of(context)
                    .textTheme
                    .labelSmall
                    ?.copyWith(color: Colors.white70),
              ),
          ],
        ),
        actions: [
          IconButton(
            icon: Icon(_modeIcon(_mode)),
            tooltip: _modeLabel(_mode),
            onPressed: _cycleMode,
          ),
          if (_sibling(1) != null)
            IconButton(
              icon: const Icon(Icons.skip_next),
              tooltip: 'Next video',
              onPressed: () => _openSibling(1),
            ),
          if (widget.resource != null && widget.client != null)
            IconButton(
              icon: const Icon(Icons.info_outline),
              tooltip: loc.actionDetails,
              onPressed: () => FileDetailsSheet.show(
                context,
                resource: widget.resource!,
                client: widget.client!,
              ),
            ),
          if (widget.resource != null && widget.actions != null)
            ItemActionsMenu(
              actions: widget.actions!,
              resource: widget.resource!,
              onRenamed: _closeAfterChange,
              onDeleted: _closeAfterChange,
            ),
        ],
      ),
      body: Center(
        child: _error != null
            ? Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(loc.videoCouldNotPlay(_error!),
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white70)),
                    const SizedBox(height: 16),
                    OutlinedButton.icon(
                      onPressed: () => copyErrorToClipboard(
                        loc.videoCouldNotPlay(_error!),
                        ScaffoldMessenger.of(context),
                      ),
                      icon: const Icon(Icons.copy, size: 18, color: Colors.white70),
                      label: Text(loc.actionCopy,
                          style: const TextStyle(color: Colors.white70)),
                    ),
                  ],
                ),
              )
            : _chewie != null
                ? _gestures(Chewie(controller: _chewie!), landscape)
                : const CircularProgressIndicator(),
      ),
    );
  }

  /// Double-tap left/right half: seek ∓10 s. Vertical drag: brightness on
  /// the left, volume on the right. Single taps still reach chewie.
  Widget _gestures(Widget child, bool landscape) {
    return LayoutBuilder(builder: (context, box) {
      final size = box.biggest;
      return Stack(
        fit: StackFit.expand,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.translucent,
            onDoubleTapDown: (d) =>
                unawaited(_seekBy(d.localPosition.dx < size.width / 2 ? -10 : 10)),
            onDoubleTap: () {},
            onVerticalDragUpdate: (d) => unawaited(_dragAdjust(d, size)),
            child: Listener(
              onPointerDown: (_) => _showOverlay(),
              child: child,
            ),
          ),
          if (landscape && _overlay)
            Align(
              alignment: Alignment.topLeft,
              child: SafeArea(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    IconButton(
                      icon: const BackButtonIcon(),
                      color: Colors.white,
                      style: _overlayStyle,
                      tooltip:
                          MaterialLocalizations.of(context).backButtonTooltip,
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    IconButton(
                      icon: Icon(_modeIcon(_mode)),
                      color: Colors.white,
                      style: _overlayStyle,
                      tooltip: _modeLabel(_mode),
                      onPressed: () {
                        _showOverlay();
                        unawaited(_cycleMode());
                      },
                    ),
                    if (_sibling(1) != null)
                      IconButton(
                        icon: const Icon(Icons.skip_next),
                        color: Colors.white,
                      style: _overlayStyle,
                        tooltip: 'Next video',
                        onPressed: () => _openSibling(1),
                      ),
                  ],
                ),
              ),
            ),
          if (_hint != null)
            IgnorePointer(
              child: Align(
                // Above the player's centre buttons.
                alignment: const Alignment(0, -0.6),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 10),
                    child: Text(_hint!,
                        style: const TextStyle(
                            color: Colors.white, fontSize: 18)),
                  ),
                ),
              ),
            ),
        ],
      );
    });
  }
}

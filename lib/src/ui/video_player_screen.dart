import 'dart:async';

import 'package:chewie/chewie.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../../l10n/app_localizations.dart';
import '../api/filebrowser_client.dart';
import '../api/media_stream_proxy.dart';
import '../api/models.dart';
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
  });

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

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      // Quantum v2 media/stream serves only capped byte ranges; bridge it
      // through a loopback proxy that presents one continuous resource.
      final VideoPlayerController video;
      if (widget.url.path.endsWith('/media/stream')) {
        final q = widget.url.queryParameters;
        final client = widget.client;
        final path = widget.resource?.path;
        final proxy = await MediaStreamProxy.start(
          url: client != null && path != null
              ? client.mediaStreamUrlProvider(path, widget.url)
              : ({bool force = false}) async => widget.url,
          headers: client != null
              ? client.freshAuthHeaders
              : () async => widget.headers,
          // Stable per file; excludes the per-session viewToken.
          cacheKey: '${widget.url.host}|${q['source']}|${q['file']}',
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
      setState(() {
        _video = video;
        _chewie = ChewieController(
          videoPlayerController: video,
          autoPlay: true,
          looping: false,
          aspectRatio: _isAudio ? 1 : video.value.aspectRatio,
          allowFullScreen: !_isAudio,
          // Audio has no picture: show a cover glyph and keep the controls
          // on screen instead of auto-hiding them over an empty frame.
          overlay: _isAudio
              ? const Center(child: Icon(Icons.music_note, size: 140))
              : null,
          hideControlsTimer:
              _isAudio ? const Duration(days: 1) : const Duration(seconds: 3),
        );
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  bool get _isAudio => widget.resource?.isAudio ?? false;

  static String _gb(int b) => (b / (1 << 30)).toStringAsFixed(1);

  @override
  void dispose() {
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
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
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
                style: Theme.of(context).textTheme.labelSmall,
              ),
          ],
        ),
        actions: [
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
                ? Chewie(controller: _chewie!)
                : const CircularProgressIndicator(),
      ),
    );
  }
}

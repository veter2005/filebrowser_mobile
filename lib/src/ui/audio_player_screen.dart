import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../api/models.dart';
import '../media/audio_handler.dart';
import 'spectrum_view.dart';

/// In-app view of the background audio player ([FbAudioHandler]): cover,
/// tags, spectrum, transport and the queue. Playback keeps going after this
/// screen is closed (notification, lock screen, Android Auto).
class AudioPlayerScreen extends StatefulWidget {
  const AudioPlayerScreen({super.key});

  /// Starts [tracks] at [initial] and opens the player.
  static Future<void> open(
      BuildContext context, List<FbResource> tracks, int initial) {
    final audio = context.read<FbAudioHandler>();
    unawaited(audio.playTracks(tracks, initial));
    return Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const AudioPlayerScreen()));
  }

  @override
  State<AudioPlayerScreen> createState() => _AudioPlayerScreenState();
}

class _AudioPlayerScreenState extends State<AudioPlayerScreen> {
  final _listController = ScrollController();
  // Keeps the visualizer running when rotation moves it in the tree.
  final _spectrumKey = GlobalKey();
  late final FbAudioHandler _audio = context.read<FbAudioHandler>();
  final _subs = <StreamSubscription<dynamic>>[];
  int _lastIndex = -1;

  @override
  void initState() {
    super.initState();
    _subs.add(_audio.playbackState.listen((s) {
      final i = s.queueIndex ?? 0;
      if (i != _lastIndex) {
        _lastIndex = i;
        _scrollToCurrent(i);
      }
    }));
  }

  @override
  void dispose() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _listController.dispose();
    super.dispose();
  }

  void _scrollToCurrent(int i) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_listController.hasClients) return;
      final target = (i * 56.0 - 56)
          .clamp(0.0, _listController.position.maxScrollExtent);
      unawaited(_listController.animateTo(target,
          duration: const Duration(milliseconds: 250), curve: Curves.easeOut));
    });
  }

  /// Portrait: controls above the track list; landscape: side by side.
  static Widget _layout({
    required bool landscape,
    required List<Widget> controls,
    required Widget tracks,
  }) {
    if (!landscape) {
      return Column(children: [
        ...controls,
        const Divider(height: 16),
        Expanded(child: tracks),
      ]);
    }
    return SafeArea(
      child: Row(children: [
        Expanded(child: Column(children: controls)),
        const VerticalDivider(width: 16),
        Expanded(child: tracks),
      ]),
    );
  }

  static String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return StreamBuilder<List<MediaItem>>(
      stream: _audio.queue,
      builder: (context, qSnap) {
        final queue = qSnap.data ?? const <MediaItem>[];
        return StreamBuilder<PlaybackState>(
          stream: _audio.playbackState,
          builder: (context, sSnap) {
            final state = sSnap.data ?? PlaybackState();
            final index = math.min(
                math.max(0, state.queueIndex ?? 0), math.max(0, queue.length - 1));
            final item = queue.isEmpty ? null : queue[index];
            final loading = state.processingState ==
                    AudioProcessingState.loading ||
                state.processingState == AudioProcessingState.buffering;
            final landscape =
                MediaQuery.orientationOf(context) == Orientation.landscape;
            final spectrum = Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: SpectrumView(key: _spectrumKey, audio: _audio),
            );
            return Scaffold(
              appBar: AppBar(
                title: Text(queue.isEmpty ? '' : '${index + 1} / ${queue.length}'),
              ),
              body: _layout(
                landscape: landscape,
                controls: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: SizedBox(
                            width: 112,
                            height: 112,
                            child: item?.artUri?.scheme == 'file'
                                ? Image.file(File.fromUri(item!.artUri!),
                                    fit: BoxFit.cover, gaplessPlayback: true)
                                : ColoredBox(
                                    color: scheme.surfaceContainerHighest,
                                    child: Icon(Icons.album,
                                        size: 64,
                                        color: scheme.onSurfaceVariant)),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(item?.title ?? '',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: text.titleLarge),
                              if (item?.artist != null)
                                Text(item!.artist!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: text.titleSmall),
                              if (item?.album != null)
                                Text(item!.album!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: text.bodySmall?.copyWith(
                                        color: scheme.onSurfaceVariant)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (landscape)
                    Expanded(child: spectrum)
                  else
                    SizedBox(
                      height: (MediaQuery.sizeOf(context).height * 0.22)
                          .clamp(70.0, 200.0),
                      child: spectrum,
                    ),
                  if (state.processingState == AudioProcessingState.error)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text(state.errorMessage ?? 'Playback error',
                          style: TextStyle(color: scheme.error), maxLines: 3),
                    ),
                  StreamBuilder<Duration>(
                    stream: _audio.player.positionStream,
                    builder: (context, pSnap) {
                      final pos = pSnap.data ?? Duration.zero;
                      final dur = item?.duration ?? Duration.zero;
                      return Column(children: [
                        Slider(
                          value: dur.inMilliseconds == 0
                              ? 0
                              : pos.inMilliseconds
                                  .clamp(0, dur.inMilliseconds)
                                  .toDouble(),
                          max: math.max(1, dur.inMilliseconds).toDouble(),
                          onChanged: dur == Duration.zero
                              ? null
                              : (x) => _audio
                                  .seek(Duration(milliseconds: x.toInt())),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [Text(_fmt(pos)), Text(_fmt(dur))],
                          ),
                        ),
                      ]);
                    },
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      IconButton(
                        tooltip: 'Shuffle',
                        isSelected:
                            state.shuffleMode != AudioServiceShuffleMode.none,
                        icon: const Icon(Icons.shuffle),
                        onPressed: () => _audio.setShuffleMode(
                            state.shuffleMode == AudioServiceShuffleMode.none
                                ? AudioServiceShuffleMode.all
                                : AudioServiceShuffleMode.none),
                      ),
                      IconButton(
                        iconSize: 40,
                        tooltip: 'Previous',
                        icon: const Icon(Icons.skip_previous),
                        onPressed: queue.isEmpty ? null : _audio.skipToPrevious,
                      ),
                      const SizedBox(width: 12),
                      loading
                          ? const SizedBox(
                              width: 64,
                              height: 64,
                              child: Padding(
                                padding: EdgeInsets.all(14),
                                child: CircularProgressIndicator(),
                              ))
                          : IconButton.filled(
                              iconSize: 44,
                              tooltip: state.playing ? 'Pause' : 'Play',
                              icon: Icon(state.playing
                                  ? Icons.pause
                                  : Icons.play_arrow),
                              onPressed: queue.isEmpty
                                  ? null
                                  : state.playing
                                      ? _audio.pause
                                      : _audio.play,
                            ),
                      const SizedBox(width: 12),
                      IconButton(
                        iconSize: 40,
                        tooltip: 'Next',
                        icon: const Icon(Icons.skip_next),
                        onPressed: _audio.hasNext ? _audio.skipToNext : null,
                      ),
                      IconButton(
                        tooltip: 'Repeat: ${state.repeatMode.name}',
                        isSelected:
                            state.repeatMode != AudioServiceRepeatMode.none,
                        icon: Icon(
                            state.repeatMode == AudioServiceRepeatMode.one
                                ? Icons.repeat_one
                                : Icons.repeat),
                        onPressed: () => _audio.setRepeatMode(
                            switch (state.repeatMode) {
                          AudioServiceRepeatMode.none =>
                            AudioServiceRepeatMode.all,
                          AudioServiceRepeatMode.all =>
                            AudioServiceRepeatMode.one,
                          _ => AudioServiceRepeatMode.none,
                        }),
                      ),
                    ],
                  ),
                ],
                tracks: ListView.builder(
                      controller: _listController,
                      itemCount: queue.length,
                      itemExtent: 56,
                      itemBuilder: (_, i) {
                        final q = queue[i];
                        final current = i == index;
                        final size = i < _audio.tracks.length
                            ? _audio.tracks[i].size
                            : 0;
                        return ListTile(
                          dense: true,
                          selected: current,
                          leading: current
                              ? const Icon(Icons.graphic_eq)
                              : Text('${i + 1}'.padLeft(2, '0'),
                                  style: text.labelLarge),
                          title: Text(q.title,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: q.artist == null
                              ? null
                              : Text(q.artist!,
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                          trailing: Text(formatBytes(size),
                              style: text.labelSmall),
                          onTap: current
                              ? null
                              : () => _audio.skipToQueueItem(i),
                        );
                      },
                    ),
              ),
            );
          },
        );
      },
    );
  }
}

/// Compact “now playing” bar for the browser while background audio plays.
class MiniPlayerBar extends StatelessWidget {
  const MiniPlayerBar({super.key});

  @override
  Widget build(BuildContext context) {
    final FbAudioHandler audio;
    try {
      audio = context.read<FbAudioHandler>();
    } on ProviderNotFoundException {
      return const SizedBox.shrink(); // widget tests without audio
    }
    return StreamBuilder<MediaItem?>(
      stream: audio.mediaItem,
      builder: (context, itemSnap) {
        final item = itemSnap.data;
        return StreamBuilder<PlaybackState>(
          stream: audio.playbackState,
          builder: (context, stateSnap) {
            final state = stateSnap.data;
            if (item == null ||
                state == null ||
                state.processingState == AudioProcessingState.idle) {
              return const SizedBox.shrink();
            }
            return Material(
              color: Theme.of(context).colorScheme.surfaceContainerHigh,
              child: SafeArea(
                top: false,
                child: ListTile(
                  leading: const Icon(Icons.music_note),
                  title: Text(item.title,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: item.artist == null
                      ? null
                      : Text(item.artist!,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const AudioPlayerScreen())),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(
                      tooltip: state.playing ? 'Pause' : 'Play',
                      icon: Icon(state.playing ? Icons.pause : Icons.play_arrow),
                      onPressed: state.playing ? audio.pause : audio.play,
                    ),
                    IconButton(
                      tooltip: 'Stop',
                      icon: const Icon(Icons.close),
                      onPressed: audio.stop,
                    ),
                  ]),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

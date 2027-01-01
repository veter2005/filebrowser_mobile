import 'dart:async';

import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:provider/provider.dart';

import '../media/audio_handler.dart';

/// System equalizer (android.media.audiofx.Equalizer) on the player's audio
/// session, plus a loudness boost. Settings persist and are re-applied to
/// every track.
class EqualizerScreen extends StatefulWidget {
  const EqualizerScreen({super.key});

  @override
  State<EqualizerScreen> createState() => _EqualizerScreenState();
}

class _EqualizerScreenState extends State<EqualizerScreen> {
  late final FbAudioHandler _audio = context.read<FbAudioHandler>();
  late bool _enabled = _audio.equalizerEnabled;
  late double _loudness = _audio.loudnessGain;
  AndroidEqualizerParameters? _params;
  String? _error;

  static const _presetNames = {
    'flat': 'Flat',
    'bass': 'Bass boost',
    'rock': 'Rock',
    'pop': 'Pop',
    'vocal': 'Vocal',
    'classical': 'Classical',
    'treble': 'Treble boost',
  };

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (_audio.player.audioSource == null) {
      setState(() => _error = 'Start playing a track to adjust the equalizer.');
      return;
    }
    try {
      final p = await _audio.equalizerParameters
          .timeout(const Duration(seconds: 5));
      if (mounted) setState(() => _params = p);
    } catch (e) {
      if (mounted) setState(() => _error = 'Equalizer unavailable: $e');
    }
  }

  static String _hz(double f) =>
      f >= 1000 ? '${(f / 1000).toStringAsFixed(f >= 10000 ? 0 : 1)}k' : '${f.round()}';

  @override
  Widget build(BuildContext context) {
    final p = _params;
    return Scaffold(
      appBar: AppBar(title: const Text('Equalizer')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Enable equalizer'),
            value: _enabled,
            onChanged: (v) async {
              setState(() => _enabled = v);
              await _audio.setEqualizerEnabled(v);
            },
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 24),
              child: Text(_error!, textAlign: TextAlign.center),
            ),
          if (p != null) ...[
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final preset in EqPreset.all)
                  ActionChip(
                    label: Text(_presetNames[preset.id] ?? preset.id),
                    onPressed: _enabled
                        ? () async {
                            await _audio.applyPreset(preset);
                            if (mounted) setState(() {});
                          }
                        : null,
                  ),
              ],
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 260,
              child: Row(
                children: [
                  for (var i = 0; i < p.bands.length; i++)
                    Expanded(
                      child: StreamBuilder<double>(
                        stream: p.bands[i].gainStream,
                        builder: (context, snap) {
                          final g = snap.data ?? p.bands[i].gain;
                          return Column(
                            children: [
                              Text('${g >= 0 ? '+' : ''}${g.toStringAsFixed(1)}',
                                  style: Theme.of(context).textTheme.labelSmall),
                              Expanded(
                                child: RotatedBox(
                                  quarterTurns: 3,
                                  child: Slider(
                                    min: p.minDecibels,
                                    max: p.maxDecibels,
                                    value: g.clamp(p.minDecibels, p.maxDecibels),
                                    onChanged: _enabled
                                        ? (v) => _audio.setBandGain(i, v)
                                        : null,
                                  ),
                                ),
                              ),
                              Text(_hz(p.bands[i].centerFrequency),
                                  style: Theme.of(context).textTheme.labelSmall),
                            ],
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Text('Loudness boost: +${_loudness.toStringAsFixed(1)} dB'),
            Slider(
              min: 0,
              max: 10,
              divisions: 20,
              value: _loudness,
              onChanged: _enabled
                  ? (v) {
                      setState(() => _loudness = v);
                      unawaited(_audio.setLoudness(v));
                    }
                  : null,
            ),
          ],
        ],
      ),
    );
  }
}

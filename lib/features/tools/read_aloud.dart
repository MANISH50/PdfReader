import 'dart:async';

import 'package:flutter_tts/flutter_tts.dart';
import 'package:material_ui/material_ui.dart';

import '../../ui/design_system/design_system.dart';

/// Splits [text] into chunks of at most [max] characters at sentence or
/// word boundaries (TTS engines limit one utterance, ~4000 on Android).
List<String> speechChunks(String text, {int max = 1500}) {
  final t = text.replaceAll(RegExp(r'[ \t]+'), ' ').replaceAll(RegExp(r'-\n(?=\w)'), '').replaceAll('\n', ' ').trim();
  final out = <String>[];
  var rest = t;
  while (rest.length > max) {
    var cut = rest.lastIndexOf(RegExp(r'[.!?;:]\s'), max);
    if (cut < max ~/ 3) cut = rest.lastIndexOf(' ', max);
    if (cut <= 0) cut = max;
    out.add(rest.substring(0, cut + 1).trim());
    rest = rest.substring(cut + 1).trim();
  }
  if (rest.isNotEmpty) out.add(rest);
  return out;
}

/// Speaks a document part by part ("pages") with the device's offline
/// text-to-speech voice. Nothing leaves the device.
class ReadAloudController extends ChangeNotifier {
  ReadAloudController({required this.partCount, required this.loadPart, int startPart = 1, FlutterTts? tts})
    : _part = startPart.clamp(1, partCount < 1 ? 1 : partCount),
      _tts = tts ?? FlutterTts();

  final int partCount;
  final Future<String> Function(int part) loadPart;
  final FlutterTts _tts;
  int _part;
  int _chunk = 0;
  bool _playing = false;
  double _rate = 0.5;
  int _session = 0;
  String? error;

  int get part => _part;
  bool get playing => _playing;
  double get rate => _rate;

  Future<void> setRate(double r) async {
    _rate = r.clamp(0.2, 1.0);
    notifyListeners();
    if (_playing) {
      await _stopEngine();
      unawaited(_run());
    }
  }

  Future<void> play() async {
    if (_playing) return;
    _playing = true;
    error = null;
    notifyListeners();
    unawaited(_run());
  }

  Future<void> pause() async {
    _playing = false;
    _session++;
    notifyListeners();
    await _stopEngine();
  }

  Future<void> goTo(int part) async {
    final was = _playing;
    await pause();
    _part = part.clamp(1, partCount);
    _chunk = 0;
    notifyListeners();
    if (was) await play();
  }

  Future<void> _stopEngine() async {
    try {
      await _tts.stop();
    } catch (_) {}
  }

  Future<void> _run() async {
    final session = ++_session;
    try {
      await _tts.awaitSpeakCompletion(true);
      await _tts.setSpeechRate(_rate);
      while (_playing && session == _session && _part <= partCount) {
        final chunks = speechChunks(await loadPart(_part));
        while (_playing && session == _session && _chunk < chunks.length) {
          await _tts.speak(chunks[_chunk]);
          if (session != _session) return;
          _chunk++;
        }
        if (!_playing || session != _session) return;
        if (_part >= partCount) break;
        _part++;
        _chunk = 0;
        notifyListeners();
      }
      if (session == _session) {
        _playing = false;
        _chunk = 0;
        notifyListeners();
      }
    } catch (_) {
      if (session != _session) return;
      _playing = false;
      error = 'Read aloud isn’t available. Check that a text-to-speech voice is installed.';
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _session++;
    _playing = false;
    unawaited(_stopEngine());
    super.dispose();
  }
}

/// Bottom sheet with play / pause, previous / next and speed.
Future<void> showReadAloud(
  BuildContext context, {
  required int partCount,
  required Future<String> Function(int part) loadPart,
  int startPart = 1,
  String partName = 'Page',
  ValueChanged<int>? onPart,
}) async {
  final c = ReadAloudController(partCount: partCount, loadPart: loadPart, startPart: startPart);
  if (onPart != null) c.addListener(() => onPart(c.part));
  unawaited(c.play());
  await showAppBottomSheet<void>(
    context,
    title: 'Read aloud',
    builder: (ctx) => ListenableBuilder(
      listenable: c,
      builder: (ctx, _) => Padding(
        padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.md),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('$partName ${c.part} of $partCount', style: Theme.of(ctx).textTheme.titleMedium),
            if (c.error != null)
              Padding(
                padding: const EdgeInsets.only(top: Space.sm),
                child: Text(c.error!, style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
              ),
            const SizedBox(height: Space.sm),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: 'Previous',
                  icon: const Icon(Icons.skip_previous_rounded),
                  onPressed: c.part > 1 ? () => c.goTo(c.part - 1) : null,
                ),
                const SizedBox(width: Space.md),
                IconButton.filled(
                  key: const Key('readAloud.play'),
                  iconSize: 36,
                  tooltip: c.playing ? 'Pause' : 'Play',
                  icon: Icon(c.playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
                  onPressed: c.playing ? c.pause : c.play,
                ),
                const SizedBox(width: Space.md),
                IconButton(
                  tooltip: 'Next',
                  icon: const Icon(Icons.skip_next_rounded),
                  onPressed: c.part < partCount ? () => c.goTo(c.part + 1) : null,
                ),
              ],
            ),
            Row(
              children: [
                const Icon(Icons.speed_rounded),
                Expanded(
                  child: Slider(
                    min: 0.2,
                    max: 1.0,
                    divisions: 8,
                    value: c.rate,
                    label: 'Speed',
                    semanticFormatterCallback: (v) => 'Speed ${(v * 2).toStringAsFixed(1)}×',
                    onChanged: (v) => unawaited(c.setRate(v)),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
  c.dispose();
}

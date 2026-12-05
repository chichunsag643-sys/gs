import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';

/// Plays the voice memos of the open note, one at a time.
///
/// Shared by the recording list (play/pause buttons) and the handwriting
/// page, which highlights the strokes written at the current [position] and
/// can [seek] to a stroke when it is tapped.
class VoicePlayback extends ChangeNotifier {
  // Created on first play, so opening a note doesn't start the audio engine.
  AudioPlayer? _audio;
  final _subs = <StreamSubscription<Object?>>[];
  bool _disposed = false;

  /// Recording being played or paused, or null.
  String? activeId;
  bool playing = false;
  Duration position = Duration.zero;

  AudioPlayer get _player => _audio ??= _createPlayer();

  AudioPlayer _createPlayer() {
    final player = AudioPlayer();
    _subs
      ..add(
        player.onPositionChanged.listen((d) {
          position = d;
          _notify();
        }),
      )
      ..add(
        player.onPlayerStateChanged.listen((s) {
          playing = s == PlayerState.playing;
          _notify();
        }),
      )
      ..add(
        player.onPlayerComplete.listen((_) {
          playing = false;
          position = Duration.zero;
          activeId = null;
          _notify();
        }),
      );
    return player;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Play/pause [id], or switch to it from another recording.
  Future<void> toggle(String id, String path, String mime) async {
    if (activeId == id) {
      playing ? await _player.pause() : await _player.resume();
      return;
    }
    await _player.stop();
    activeId = id;
    position = Duration.zero;
    _notify();
    await _player.play(DeviceFileSource(path, mimeType: mime));
  }

  /// Plays [id] from [at] (e.g. a tapped stroke), starting it if needed.
  Future<void> seek(String id, String path, String mime, Duration at) async {
    if (at < Duration.zero) at = Duration.zero;
    if (activeId != id) {
      await _player.stop();
      activeId = id;
      position = at;
      _notify();
      await _player.play(DeviceFileSource(path, mimeType: mime), position: at);
      return;
    }
    position = at;
    _notify();
    await _player.seek(at);
    if (!playing) await _player.resume();
  }

  Future<void> stop() async {
    await _audio?.stop();
    activeId = null;
    playing = false;
    position = Duration.zero;
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final s in _subs) {
      s.cancel();
    }
    _audio?.dispose();
    super.dispose();
  }
}

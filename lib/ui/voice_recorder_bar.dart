import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:record/record.dart';
import 'package:uuid/uuid.dart';

import '../audio/transcriber.dart';

/// A finished recording, not yet attached to a note.
class RecordedAudio {
  const RecordedAudio(this.id, this.path, this.duration);

  /// Id the attachment must get, so strokes drawn while recording (which
  /// already carry this id) point at it.
  final String id;
  final String path;
  final Duration duration;
}

/// AAC-LC, mono, 64 kbps: about 0.5 MB per minute, plays everywhere
/// (Android, iPhone, Mac).
const voiceMemoConfig = RecordConfig(
  encoder: AudioEncoder.aacLc,
  bitRate: 64000,
  sampleRate: 44100,
  numChannels: 1,
);

String formatDuration(Duration d) {
  String two(int v) => v.toString().padLeft(2, '0');
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  final s = d.inSeconds.remainder(60);
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '$m:${two(s)}';
}

/// A recording in progress. Unlike a dialog, it leaves the note usable, so
/// the S Pen can write while the microphone runs; each stroke is stamped
/// with [id] and [elapsed] so playback can follow the writing later.
class VoiceRecording extends ChangeNotifier {
  VoiceRecording._(this._recorder, this._voice, this.id, this._path);

  static const _uuid = Uuid();

  final AudioRecorder _recorder;
  final Transcriber _voice;

  /// Becomes the attachment id.
  final String id;
  final String _path;
  final _clock = Stopwatch();
  Timer? _tick;
  StreamSubscription<Amplitude>? _amp;
  bool _done = false;

  bool paused = false;

  /// Microphone level 0..1, for the meter.
  double level = 0;

  /// Time recorded so far (pauses excluded): the position in the audio file.
  Duration get elapsed => _clock.elapsed;

  /// Starts recording into [dir]. Returns null if the microphone is not
  /// allowed or could not start ([onError] gets the reason to show).
  static Future<VoiceRecording?> start({
    required Directory dir,
    required Transcriber voice,
    required void Function(String) onError,
  }) async {
    final recorder = AudioRecorder();
    if (!await recorder.hasPermission()) {
      await recorder.dispose();
      onError('음성 메모를 녹음하려면 마이크 권한을 허용해 주세요.');
      return null;
    }
    final id = _uuid.v4();
    final path = p.join(
      dir.path,
      'recording-${DateTime.now().millisecondsSinceEpoch}.m4a',
    );
    try {
      await voice.recordingStarted();
      await recorder.start(voiceMemoConfig, path: path);
    } catch (_) {
      await voice.recordingStopped();
      await recorder.dispose();
      onError('녹음을 시작할 수 없습니다.');
      return null;
    }
    final r = VoiceRecording._(recorder, voice, id, path);
    r._clock.start();
    r._tick = Timer.periodic(
      const Duration(milliseconds: 250),
      (_) => r.notifyListeners(),
    );
    r._amp = recorder
        .onAmplitudeChanged(const Duration(milliseconds: 120))
        .listen((a) {
          // dBFS: about -45 (quiet room) .. 0 (loud).
          r.level = ((a.current + 45) / 45).clamp(0.0, 1.0);
          r.notifyListeners();
        });
    return r;
  }

  Future<void> togglePause() async {
    if (_done) return;
    if (paused) {
      await _recorder.resume();
      _clock.start();
    } else {
      await _recorder.pause();
      _clock.stop();
    }
    paused = !paused;
    level = 0;
    notifyListeners();
  }

  /// Stops. With [keep], returns the recording (null if under a second).
  Future<RecordedAudio?> finish({required bool keep}) async {
    if (_done) return null;
    _done = true;
    _clock.stop();
    _tick?.cancel();
    await _amp?.cancel();
    String? path;
    try {
      if (keep) {
        path = await _recorder.stop();
      } else {
        await _recorder.cancel();
      }
    } finally {
      await _voice.recordingStopped();
      await _recorder.dispose();
    }
    if (keep && path != null && _clock.elapsed >= const Duration(seconds: 1)) {
      return RecordedAudio(id, path, _clock.elapsed);
    }
    final leftover = File(path ?? _path);
    try {
      if (await leftover.exists()) await leftover.delete();
    } on FileSystemException {
      // Already gone.
    }
    return null;
  }

  @override
  void dispose() {
    _tick?.cancel();
    _amp?.cancel();
    super.dispose();
  }
}

/// Recording controls shown at the top of the note while recording.
class VoiceRecorderBar extends StatelessWidget {
  const VoiceRecorderBar({
    super.key,
    required this.recording,
    required this.onStop,
    required this.onCancel,
  });

  final VoiceRecording recording;
  final VoidCallback onStop;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ListenableBuilder(
      listenable: recording,
      builder: (context, _) {
        final r = recording;
        return Card(
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 6),
          color: scheme.errorContainer,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
            child: Row(
              children: [
                Icon(
                  r.paused ? Icons.pause : Icons.fiber_manual_record,
                  color: scheme.error,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Text(
                  formatDuration(r.elapsed),
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: scheme.onErrorContainer,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: LinearProgressIndicator(
                          value: r.level,
                          minHeight: 6,
                          color: scheme.error,
                          backgroundColor: scheme.surface.withAlpha(120),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        r.paused ? '일시정지됨' : '녹음 중 · S펜으로 쓰면 이 시점과 연결돼요',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onErrorContainer,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '취소',
                  icon: const Icon(Icons.close),
                  color: scheme.onErrorContainer,
                  onPressed: onCancel,
                ),
                IconButton(
                  tooltip: r.paused ? '이어서 녹음' : '일시정지',
                  icon: Icon(r.paused ? Icons.mic : Icons.pause),
                  color: scheme.onErrorContainer,
                  onPressed: r.togglePause,
                ),
                IconButton.filled(
                  tooltip: '녹음 마치기',
                  style: IconButton.styleFrom(
                    backgroundColor: scheme.error,
                    foregroundColor: scheme.onError,
                  ),
                  icon: const Icon(Icons.stop),
                  onPressed: onStop,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

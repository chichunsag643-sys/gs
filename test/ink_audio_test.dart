import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gs_note/audio/voice_playback.dart';
import 'package:gs_note/data/ink.dart';
import 'package:gs_note/ui/ink_canvas.dart';

InkStroke stroke(String id, {String? audio, int? ms, double y = 50}) =>
    InkStroke(
      id: id,
      tool: InkTool.pen,
      color: 0xFF000000,
      width: 4,
      points: [InkPoint(100, y, 0.5), InkPoint(300, y, 0.5)],
      audioId: audio,
      audioMs: ms,
    );

void main() {
  test('recording position is saved with the stroke, old data still loads', () {
    final d = InkDrawing([stroke('a', audio: 'rec1', ms: 4200), stroke('b')]);
    final back = InkDrawing.decode(d.encode());
    expect(back.strokes[0].audioId, 'rec1');
    expect(back.strokes[0].audioMs, 4200);
    expect(back.strokes[1].hasAudio, isFalse);
    // Strokes without a recording don't grow the JSON.
    expect(InkDrawing([stroke('b')]).encode(), isNot(contains('"a"')));

    // Rescaled drawings keep the link.
    const src =
        '{"v":1,"w":500,"s":[{"id":"a","t":"p","c":0,"w":2,'
        '"pts":[100,50,1],"a":"r","ms":900}]}';
    final s = InkDrawing.decode(src).strokes.single;
    expect(s.points.single.x, 200);
    expect((s.audioId, s.audioMs), ('r', 900));
  });

  test('playback state: upcoming faded, last few seconds glow', () {
    final s = stroke('a', audio: 'rec1', ms: 10000);
    expect(inkReplayState(s, null, 0), InkReplay.normal);
    expect(inkReplayState(s, 'other', 10000), InkReplay.normal);
    expect(inkReplayState(stroke('b'), 'rec1', 10000), InkReplay.normal);
    expect(inkReplayState(s, 'rec1', 9999), InkReplay.upcoming);
    expect(inkReplayState(s, 'rec1', 10000), InkReplay.current);
    expect(
      inkReplayState(s, 'rec1', 10000 + inkReplayWindowMs),
      InkReplay.current,
    );
    expect(
      inkReplayState(s, 'rec1', 10001 + inkReplayWindowMs),
      InkReplay.past,
    );
  });

  test('tap finds the latest linked stroke under the finger', () {
    final strokes = [
      stroke('plain'),
      stroke('old', audio: 'r', ms: 1000),
      stroke('new', audio: 'r', ms: 2000),
      stroke('plainOnTop'),
    ];
    expect(audioStrokeAt(strokes, 200, 52, 10)?.id, 'new');
    expect(audioStrokeAt(strokes, 200, 400, 10), isNull);
  });

  test('strokes get the recording stamp; cancelling the recording unlinks', () {
    final c = InkController(InkDrawing.empty);
    c.addStroke(
      [const InkPoint(0, 0, .5)],
      strokeWidth: 4,
      stamp: (id: 'rec', ms: 1234),
    );
    c.addStroke([const InkPoint(9, 9, .5)], strokeWidth: 4);
    expect(c.strokes[0].audioMs, 1234);
    expect(c.strokes[1].hasAudio, isFalse);
    final rev = c.revision;
    c.unlinkAudio('rec');
    expect(c.strokes.every((s) => !s.hasAudio), isTrue);
    expect(c.revision, greaterThan(rev), reason: 'so the note saves');
    c.undo();
    expect(c.strokes.single.hasAudio, isFalse);
  });

  testWidgets('pen drawn while recording is stamped; finger tap seeks', (
    tester,
  ) async {
    final c = InkController(InkDrawing.empty)
      ..audioStamp = () => (id: 'rec', ms: 7000);
    InkStroke? tapped;
    final pb = VoicePlayback();
    addTearDown(pb.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: InkCanvas(
            controller: c,
            playback: pb,
            onAudioStrokeTap: (s) => tapped = s,
          ),
        ),
      ),
    );
    final center = tester.getCenter(find.byType(InkCanvas));
    final pen = await tester.createGesture(kind: PointerDeviceKind.stylus);
    await pen.down(center);
    await pen.moveBy(const Offset(60, 0));
    await pen.up();
    await tester.pump();
    expect(c.strokes.single.audioMs, 7000);

    await tester.tapAt(center + const Offset(30, 0));
    await tester.pump();
    expect(tapped?.id, c.strokes.single.id);

    // Tapping empty paper does nothing.
    tapped = null;
    await tester.tapAt(center + const Offset(30, 200));
    await tester.pump();
    expect(tapped, isNull);

    // A finger drag scrolls; it is not a tap.
    final drag = await tester.createGesture(kind: PointerDeviceKind.touch);
    await drag.down(center + const Offset(30, 0));
    await drag.moveBy(const Offset(0, -60));
    await drag.up();
    await tester.pump();
    expect(tapped, isNull);
  });
}

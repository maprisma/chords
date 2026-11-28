// Half time / double time: the beat grid of Practice and the tempo shown, kept per song.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';
import 'package:maprisma_chords/model.dart';

import 'helpers.dart';

void main() {
  test('scaleBeats: half time keeps every second beat, double time adds the middles', () {
    expect(scaleBeats([0, 1, 2, 3, 4], .5), [0, 2, 4]);
    expect(scaleBeats([0, 1, 2], 2), [0, .5, 1, 1.5, 2]);
    expect(scaleBeats([0, 1, 2], 1), [0, 1, 2]);
  });

  testWidgets('½× on the sheet halves the tempo shown and Practice’s beats; kept for the song', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addAudioSong(w));
    final m = w.state(tester).model;
    await m.open(id);
    w.state(tester).home.currentState!.open(Section.sheet);
    await tester.pumpAndSettle();
    expect(find.textContaining('120 BPM'), findsWidgets);
    expect(find.byKey(const ValueKey('tempo-factor')), findsOneWidget);
    await tester.tap(find.text('½×'));
    await tester.pumpAndSettle();
    expect(find.textContaining('60 BPM'), findsWidgets);
    expect(w.library.readPractice(id).tempoFactor, .5);
    m.setPracticeView(PracticeView.big);
    w.state(tester).home.currentState!.open(Section.practice);
    await tester.pumpAndSettle();
    final p = m.practice!;
    expect(p.beats.length, 32, reason: '64 detected beats, every second one');
    expect(p.beatLength, 1.0);
    // a chord lasts two seconds: two beats now
    expect(find.text('in 2 beats'), findsOneWidget);
    await tester.tap(find.text('2×'));
    await tester.pumpAndSettle();
    expect(p.beats.length, 127);
    expect(find.text('in 8 beats'), findsOneWidget);
  });
}

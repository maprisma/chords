import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';

import 'helpers.dart';

void main() {
  test('buildGuitarCoachPrompt fences question and parseGuitarCoachAnswer handles JSON and plain text', () {
    final prompt = buildGuitarCoachPrompt(
      question: 'How do I play F#m easily?',
      category: 'chords',
      songTitle: 'Stand By Me',
      chords: [Chord.parse('A'), Chord.parse('F#m')],
      key: MusicalKey.parse('A'),
      capo: 2,
      tempoBpm: 119,
      language: 'de',
    );
    expect(prompt, contains('How do I play F#m easily?'));
    expect(prompt, contains('Stand By Me'));
    expect(prompt, contains('NEVER include song lyrics'));

    final parsed = parseGuitarCoachAnswer('{"answer":"Use a small 3-string F#m on fret 2.","tips":["Mute low E and A.","Keep index flat on strings 1-3."]}');
    expect(parsed.answer, contains('3-string F#m'));
    expect(parsed.tips, hasLength(2));

    final plain = parseGuitarCoachAnswer('Keep your thumb behind the neck.');
    expect(plain.answer, 'Keep your thumb behind the neck.');
    expect(plain.tips, isEmpty);
  });

  testWidgets('Ask AI page shows Maprisma categories, prompt help and clickable examples that fill without sending', (tester) async {
    final ai = FakeAnswers([
      '{"answer":"Try a partial F#m shape on the top three strings at fret 2.","tips":["Lay your index finger across strings 1 to 3.","Avoid strumming the low E string."]}',
    ]);
    late String id;
    final w = await openWindow(tester, ai: ai, before: (w) => id = addSheet(w));
    await w.state(tester).model.open(id);

    // Open Ask AI from sidebar
    await tester.tap(find.byKey(const ValueKey('nav-askAi')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ask-ai-page')), findsOneWidget);
    expect(find.byKey(const ValueKey('ask-categories')), findsOneWidget);
    expect(find.byKey(const ValueKey('ask-song-context')), findsOneWidget);

    // Switch category to Strumming & rhythm and back to Chords & fingering
    await tester.tap(find.byKey(const ValueKey('ask-category-rhythm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ask-category-card-rhythm')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('ask-category-chords')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ask-category-card-chords')), findsOneWidget);

    // Clicking an example fills the prompt field without sending yet
    await tester.tap(find.byKey(const ValueKey('ask-example-chords-0')));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byKey(const ValueKey('ask-ai-field')));
    expect(field.controller!.text, contains('F#m'));
    expect(find.byKey(const ValueKey('ask-ai-answer')), findsNothing);

    // Pressing Ask sends the prompt and displays the answer card with tips
    await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ask-ai-answer')), findsOneWidget);
    expect(find.textContaining('partial F#m'), findsOneWidget);
    expect(find.textContaining('strings 1 to 3'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Sheet guitar handling preview Ask AI button opens Ask AI pre-filled with that chord', (tester) async {
    late String id;
    final w = await openWindow(tester, before: (w) => id = addSheet(w));
    await w.state(tester).model.open(id);
    w.state(tester).home.currentState!.open(Section.sheet);
    await tester.pumpAndSettle();

    // Tap first chord in sheet listing -> preview panel opens -> tap Ask AI
    await tester.tap(find.descendant(of: find.byKey(const ValueKey('sheet-text')), matching: find.byType(InkWell)).first);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('chord-preview-ask')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('chord-preview-ask')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('ask-ai-page')), findsOneWidget);
    final field = tester.widget<TextField>(find.byKey(const ValueKey('ask-ai-field')));
    expect(field.controller!.text, contains('G'));
    expect(tester.takeException(), isNull);
  });
}

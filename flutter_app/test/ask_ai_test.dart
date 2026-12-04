import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/home.dart';

import 'helpers.dart';

/// The card's "Find videos & streams" (or Retry) button, scrolled to the middle and clicked.
Future<void> findVideos(WidgetTester tester) async {
  final button = find.byKey(const ValueKey('retry-suggested-videos'));
  await tester.pumpAndSettle();
  await Scrollable.ensureVisible(tester.element(button), alignment: .5);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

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

    // the song's chords are all open: no "without a full barre" suggestion for a chord it lacks
    expect(find.textContaining('without a full barre'), findsNothing);
    // Clicking an example fills the prompt field without sending yet
    await tester.tap(find.byKey(const ValueKey('ask-example-chords-0')));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byKey(const ValueKey('ask-ai-field')));
    expect(field.controller!.text, contains('piano voicings'));
    expect(find.byKey(const ValueKey('ask-ai-answer')), findsNothing);

    // Pressing Ask sends the prompt and displays the answer card with tips
    await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
    await tester.pumpAndSettle();
    // 1.7.9: the always-shown destination line moves the answer a little further down the list
    await tester.scrollUntilVisible(find.byKey(const ValueKey('ask-ai-answer')), 200,
        scrollable: find.descendant(of: find.byKey(const ValueKey('ask-ai-scroll')), matching: find.byType(Scrollable)).first);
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

  testWidgets('Ask AI for a song shows chords AND importable YouTube videos/streams with 1-click Import', (tester) async {
    final ai = FakeAnswers([
      '{"key":"D","capo":0,"tempo":86,"sections":[{"name":"Verse","bars":["D","G","A","D"]}]}',
    ]);
    final w = await openWindow(tester, ai: ai);
    w.engine.searchResults = const [
      YouTubeVideo(
        id: 'MMFj8uDubsE',
        title: "Bob Dylan - Blowin' in the Wind (Official Audio)",
        channel: 'Bob Dylan',
        durationText: '2:51',
        durationSeconds: 171,
        url: 'https://www.youtube.com/watch?v=MMFj8uDubsE',
      ),
      YouTubeVideo(
        id: 'vWwgrjjIMXA',
        title: 'Blowing In The Wind (Live On TV, March 1963)',
        channel: 'Bob Dylan',
        durationText: '2:36',
        durationSeconds: 156,
        url: 'https://www.youtube.com/watch?v=vWwgrjjIMXA',
      ),
    ];

    // Open Ask AI -> Songs category -> fill Blowin' in the Wind -> press Ask.
    await tester.tap(find.byKey(const ValueKey('nav-askAi')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-category-songs')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-example-songs-0')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
    await tester.pumpAndSettle();

    // Lands on Sheet showing BOTH the chord diagrams/chords AND the suggested videos card;
    // YouTube is searched only on the card's "Find videos & streams" click (1.7.3).
    expect(find.byKey(const ValueKey('sheet-text')), findsOneWidget);
    expect(find.byKey(const ValueKey('suggested-videos-card')), findsOneWidget);
    expect(w.engine.calls.where((c) => c.startsWith('youtube_search')), isEmpty);
    await findVideos(tester);
    expect(find.byKey(const ValueKey('suggested-video-MMFj8uDubsE')), findsOneWidget);
    expect(find.byKey(const ValueKey('suggested-video-vWwgrjjIMXA')), findsOneWidget);
    expect(find.textContaining('Bob Dylan · 2:51'), findsOneWidget);

    // 1-click Import triggers loading the YouTube URL into the engine and preserves artist.
    await tester.ensureVisible(find.byKey(const ValueKey('import-video-MMFj8uDubsE')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('import-video-MMFj8uDubsE')));
    await tester.pumpAndSettle();
    expect(w.engine.calls.any((c) => c.contains('MMFj8uDubsE')), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Coach questions never trigger YouTube search; offline search shows error & Retry; stale results are dropped', (tester) async {
    final ai = FakeAnswers([
      '{"answer":"Arch your fingers and press close to the fret.","tips":["Keep thumb centered"]}',
      '{"key":"Ebm","capo":0,"tempo":174,"sections":[{"name":"Verse","bars":["Ebm","Bbm","Ebm","Bbm"]}]}',
    ]);
    final w = await openWindow(tester, ai: ai);

    // 1. Free-text coach question under Chords must NOT call youtube_search or show videos card.
    await tester.tap(find.byKey(const ValueKey('nav-askAi')));
    await tester.pumpAndSettle();
    // the token hint is closed for this run (the page's room for the cards below)
    await tester.tap(find.byKey(const ValueKey('ask-ai-token-hint-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ask-ai-token-hint')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ask-category-chords')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('ask-ai-field')), 'How do I improve my vibrato?');
    await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
    await tester.pumpAndSettle();
    expect(w.engine.calls.where((c) => c.startsWith('youtube_search')), isEmpty);
    expect(find.byKey(const ValueKey('suggested-videos-card')), findsNothing);

    // 2. Offline YouTube search on AI song shows distinct error state and recovers on Retry.
    w.engine.failSearch = true;
    await tester.tap(find.byKey(const ValueKey('ask-category-songs')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-example-songs-1'))); // Take Five – Dave Brubeck
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
    await tester.pumpAndSettle();
    expect(w.engine.calls.where((c) => c.startsWith('youtube_search')), isEmpty);
    await findVideos(tester);
    expect(find.byKey(const ValueKey('suggested-videos-error')), findsOneWidget);

    w.engine.failSearch = false;
    w.engine.searchResults = const [
      YouTubeVideo(
        id: 'vmDDOFXSgAs',
        title: 'Dave Brubeck - Take Five',
        channel: 'Dave Brubeck Quartet',
        durationText: '5:30',
        durationSeconds: 330,
        url: 'https://www.youtube.com/watch?v=vmDDOFXSgAs',
      ),
    ];
    await tester.ensureVisible(find.byKey(const ValueKey('retry-suggested-videos')));
    await tester.tap(find.byKey(const ValueKey('retry-suggested-videos')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('suggested-video-vmDDOFXSgAs')), findsOneWidget);

    // 3. In-flight search from Song A does NOT overwrite Song B after open(B).
    final otherId = addSheet(w);
    final gate = Completer<List<YouTubeVideo>>();
    w.engine.searchGate = gate;
    final m = w.state(tester).model;
    unawaited(m.searchVideosForSong('Stale Song', forSongId: m.currentId, force: true));
    await tester.pump();
    await m.open(otherId);
    gate.complete(const [
      YouTubeVideo(
        id: 'StaleVid123',
        title: 'Stale Result',
        channel: 'Nobody',
        durationText: '3:00',
        durationSeconds: 180,
        url: 'https://www.youtube.com/watch?v=StaleVid123',
      ),
    ]);
    await tester.pumpAndSettle();
    expect(m.suggestedVideos, isEmpty);
    expect(find.byKey(const ValueKey('suggested-video-StaleVid123')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

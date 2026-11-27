// The diagram when the core has no voicing (shapeFor null) or left the slash bass out.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/chord_diagram.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/theme.dart';

import 'helpers.dart';

void main() {
  group('diagram without a voicing', () {
    Widget host(Widget child) => MaterialApp(theme: appTheme(Brightness.dark, darkLook['colors']! as Map, 10), home: Scaffold(body: Center(child: child)));

    testWidgets('no shape: a "?" box with a tooltip', (tester) async {
      await tester.pumpWidget(host(ChordDiagram(chord: Chord.parse('C'), shapeOf: (_) => null)));
      expect(find.byKey(const ValueKey('no-diagram')), findsOneWidget);
      expect(find.text('?'), findsOneWidget);
      expect(find.byTooltip('No diagram for this chord'), findsOneWidget);
    });

    testWidgets('bass left out: drawn with a caption', (tester) async {
      final plain = GuitarShapes.shapeFor(Chord.parse('C'))!;
      final omitted = GuitarShape(frets: plain.frets, fingers: plain.fingers, baseFret: plain.baseFret, bassOmitted: true);
      await tester.pumpWidget(host(ChordDiagram(chord: Chord.parse('C/F#'), shapeOf: (_) => omitted)));
      expect(find.byKey(const ValueKey('bass-omitted')), findsOneWidget);
      expect(find.byType(CustomPaint), findsWidgets);
      await tester.pumpWidget(host(ChordDiagram(chord: Chord.parse('C'), shapeOf: (_) => plain)));
      expect(find.byKey(const ValueKey('bass-omitted')), findsNothing);
    });
  });
}

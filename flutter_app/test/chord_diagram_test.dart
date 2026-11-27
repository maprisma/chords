import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/chord_diagram.dart';
import 'package:maprisma_chords/core_bridge.dart';
import 'package:maprisma_chords/theme.dart';

import 'helpers.dart';

const colors = ChordDiagramColors(grid: Colors.grey, dot: Colors.black, onDot: Colors.white, muted: Colors.grey, label: Colors.grey, root: Colors.blue);

void main() {
  test('layout: low E at the left, mirrored when left-handed; dots on their frets', () {
    final shape = GuitarShapes.shapeFor(Chord.parse('C'))!;
    const size = Size(100, 115);
    final right = DiagramLayout(size, shape);
    final left = DiagramLayout(size, shape, leftHanded: true);
    expect(right.stringX(0), lessThan(right.stringX(5)));
    expect(left.stringX(0), greaterThan(left.stringX(5)));
    for (var s = 0; s < 6; s++) {
      expect(left.stringX(s), closeTo(right.stringX(5 - s), 1e-9));
    }
    // C: A string 3rd fret is lower than B string 1st fret
    expect(right.dot(1).dy, greaterThan(right.dot(4).dy));
    expect(right.fretLines, hasLength(5));
  });

  test('a barre chord high up starts the window at its fret', () {
    final shape = GuitarShapes.shapeFor(Chord.parse('C#m'))!;
    expect(shape.barre, isNotNull);
    expect(shape.baseFret, greaterThan(1));
    final l = DiagramLayout(const Size(100, 115), shape);
    expect(l.fretY(shape.baseFret), greaterThan(l.top));
    expect(l.fretY(shape.baseFret), lessThan(l.top + l.fretGap));
  });

  test('finger dots pop in one after another, each reaching full size', () {
    expect(ChordDiagramPainter.dotScale(0, 3, 0), 0);
    expect(ChordDiagramPainter.dotScale(2, 3, .2), 0, reason: 'the last dot waits');
    expect(ChordDiagramPainter.dotScale(0, 3, .3), greaterThan(ChordDiagramPainter.dotScale(2, 3, .3)));
    for (var i = 0; i < 3; i++) {
      expect(ChordDiagramPainter.dotScale(i, 3, 1), 1);
    }
  });

  testWidgets('the painter draws the strings, frets, dots and the root ring', (tester) async {
    final shape = GuitarShapes.shapeFor(Chord.parse('G'))!;
    await tester.pumpWidget(Center(child: SizedBox(width: 100, height: 115, child: CustomPaint(painter: ChordDiagramPainter(shape: shape, colors: colors, root: 7)))));
    final box = find.byType(CustomPaint).last;
    // 6 strings + 5 fret lines; 3 finger dots (G: 320003) and one ring on the low-E root
    expect(box, paintsExactlyCountTimes(#drawLine, 11));
    // three open strings (o), three dots, one ring on the root
    expect(box, paintsExactlyCountTimes(#drawCircle, 7));
  });

  testWidgets('a barre is drawn as a bar, and pop 0 draws no dots', (tester) async {
    final shape = GuitarShapes.shapeFor(Chord.parse('F#'))!;
    expect(shape.barre, isNotNull);
    await tester.pumpWidget(Center(child: SizedBox(width: 100, height: 115, child: CustomPaint(painter: ChordDiagramPainter(shape: shape, colors: colors, root: 6)))));
    expect(find.byType(CustomPaint).last, paints..rrect(color: Colors.black));
    await tester.pumpWidget(Center(child: SizedBox(width: 100, height: 115, child: CustomPaint(painter: ChordDiagramPainter(shape: shape, colors: colors, pop: 0)))));
    // pop 0: no dots yet (the F# barre has no open strings either)
    expect(find.byType(CustomPaint).last, paintsExactlyCountTimes(#drawCircle, 0));
  });

  testWidgets('ChordDiagram in the app theme, left-handed too, without exceptions', (tester) async {
    for (final left in [false, true]) {
      await tester.pumpWidget(MaterialApp(
        theme: appTheme(Brightness.dark, darkLook['colors']! as Map, 10),
        home: Scaffold(body: Wrap(children: [for (final c in ['C', 'Am', 'F', 'Bm', 'G7', 'Dsus4', 'Cadd9', 'Ebdim7', 'Abaug', 'C9']) ChordDiagram(chord: Chord.parse(c), leftHanded: left)])),
      ));
      expect(tester.takeException(), isNull);
      expect(find.text('Bm'), findsOneWidget);
    }
  });
}

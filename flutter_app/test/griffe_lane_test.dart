import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maprisma_chords/chord_diagram.dart';
import 'package:maprisma_chords/griffe_lane.dart';
import 'package:maprisma_chords/settings_store.dart';
import 'package:maprisma_chords_core/maprisma_chords_core.dart';

void main() {
  test('GuitarShapes.voicingsFor returns distinct Open and Barre voicings', () {
    final g = GuitarShapes.voicingsFor(Chord.parse('G'));
    expect(g.length, greaterThanOrEqualTo(2));
    expect(g.first.shape.isOpen, isTrue);
    expect(g.any((v) => !v.shape.isOpen), isTrue);
  });

  test('ChordDiagramColors supports value equality and ChordDiagramPainter repaints on showFingers/capo', () {
    const a = ChordDiagramColors(
      grid: Colors.grey,
      dot: Colors.blue,
      onDot: Colors.white,
      muted: Colors.grey,
      label: Colors.grey,
      root: Colors.blue,
    );
    const b = ChordDiagramColors(
      grid: Colors.grey,
      dot: Colors.blue,
      onDot: Colors.white,
      muted: Colors.grey,
      label: Colors.grey,
      root: Colors.blue,
    );
    expect(a, equals(b));
    expect(a.hashCode, equals(b.hashCode));

    final shape = GuitarShapes.shapeFor(Chord.parse('G'))!;
    final p1 = ChordDiagramPainter(shape: shape, colors: a, showFingers: true, capo: 0);
    final p2 = ChordDiagramPainter(shape: shape, colors: b, showFingers: false, capo: 0);
    final p3 = ChordDiagramPainter(shape: shape, colors: b, showFingers: true, capo: 2);
    expect(p1.shouldRepaint(p2), isTrue);
    expect(p1.shouldRepaint(p3), isTrue);
    expect(p1.shouldRepaint(ChordDiagramPainter(shape: shape, colors: b, showFingers: true, capo: 0)), isFalse);
  });

  test('SettingsStore validates timeline_griffe boolean setting', () {
    expect(settingDefaults['timeline_griffe'], isTrue);
    expect(SettingsStore.valid('timeline_griffe', true), isTrue);
    expect(SettingsStore.valid('timeline_griffe', false), isTrue);
    expect(SettingsStore.valid('timeline_griffe', 'yes'), isFalse);
  });

  testWidgets('GriffeLaneHeaderTrailing toggles voicing, capo badge, and left-handed state', (tester) async {
    var open = true;
    var lefty = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => GriffeLaneHeaderTrailing(
              preferOpen: open,
              capo: 2,
              leftHanded: lefty,
              onToggleVoicing: () => setState(() => open = !open),
              onToggleLeftHanded: () => setState(() => lefty = !lefty),
            ),
          ),
        ),
      ),
    );
    expect(find.text('Capo 2'), findsOneWidget);
    expect(find.text('Open'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('griffe-voicing-toggle')));
    await tester.pump();
    expect(find.text('Barre'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('griffe-lefty-toggle')));
    await tester.pump();
    expect(lefty, isTrue);
  });
}

// 1.7.2 agy round 1: every tuner path (preset strings, Chromatic, the engine's events) keeps
// readings and concert pitch within 1 Hz–100 kHz, and the cents/MIDI maths never overflows.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
// ignore: implementation_imports
import 'package:maprisma_chords_core/src/ai/ask_ai.dart' show unchunk;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  final guitar = presetById('guitar_standard');

  test('matchPresetString refuses readings and A4 outside 1 Hz-100 kHz', () {
    for (final hz in [5e-324, 0.5, 100000.5, 1e308, double.infinity, double.nan]) {
      expect(matchPresetString(hz: hz, preset: guitar), isNull, reason: '$hz');
    }
    expect(matchPresetString(hz: 110.0, preset: guitar, a4Hz: 1e308), isNull);
    expect(matchPresetString(hz: 110.0, preset: guitar, a4Hz: 5e-324), isNull);
    expect(matchPresetString(hz: 110.0, preset: guitar)!.detectedMidi, 45);
    expect(matchPresetString(hz: minTunerHz, preset: guitar), isNotNull);
    expect(matchPresetString(hz: maxTunerHz, preset: guitar), isNotNull);
  });

  test('hzToMidiFloat and centsBetween stay finite for extreme finite ratios', () {
    expect(hzToMidiFloat(1e308, a4Hz: 1e-300).isFinite, isTrue);
    expect(hzToMidiFloat(5e-324, a4Hz: 1e308).isFinite, isTrue);
    expect(centsBetween(1e308, 1e-300).isFinite, isTrue);
    expect(centsBetween(5e-324, 1e308).isFinite, isTrue);
    expect(hzToMidiFloat(440.0), closeTo(69.0, 1e-9));
    expect(centsBetween(880.0, 440.0), closeTo(1200.0, 1e-9));
  });

  test('EngineClient drops tuner events whose hz is outside 1 Hz-100 kHz', () async {
    final tmp = Directory.systemTemp.createTempSync('chords-172-r1-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final script = p.join(tmp.path, 'engine.dart');
    File(script).writeAsStringSync('''
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  await for (final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    final req = jsonDecode(line) as Map<String, dynamic>;
    if (req['cmd'] == 'hello') {
      for (final hz in [5e-324, 0.5, 1e308, 440.0]) {
        stdout.writeln(jsonEncode({'event': 'tuner', 'hz': hz, 'midi': 69, 'cents': 0.0, 'clarity': 0.9, 'rms': 0.2}));
      }
      stdout.writeln(jsonEncode({'id': req['id'], 'ok': true, 'version': 'v', 'formats': [], 'youtube': false}));
    }
  }
}
''');
    final c = EngineClient(executable: Platform.resolvedExecutable, arguments: [script]);
    addTearDown(c.dispose);
    final seen = <TunerEvent>[];
    final sub = c.events.listen((e) {
      if (e is TunerEvent) seen.add(e);
    });
    addTearDown(sub.cancel);
    await c.hello();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(seen.map((e) => e.hz), [440.0]);
  }, timeout: const Timeout(Duration(seconds: 20)));

  // agy round 2
  test('notes below C-1 get floored octaves (MIDI -1 is B-2, not B-1)', () {
    expect(formatMidiNote(-1), 'B-2');
    expect(formatMidiNote(-12), 'C-2');
    expect(formatMidiNote(0), 'C-1');
    expect(formatMidiNote(60), 'C4');
    expect(matchChromatic(hz: 7.72)!.detectedMidi, -1);
  });

  test('unchunk refuses a chunk size that would wrap the bounds check', () {
    Uint8List body(String s) => Uint8List.fromList(latin1.encode(s));
    expect(unchunk(body('7fffffffffffffff\r\nabc\r\n0\r\n\r\n')), isNull);
    expect(unchunk(body('fffffffffffffff0\r\nabc\r\n0\r\n\r\n')), isNull);
    expect(utf8.decode(unchunk(body('3\r\nabc\r\n0\r\n\r\n'))!), 'abc');
  });
}

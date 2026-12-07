// 1.7.14 (Omarchy Chords marketplace review #16363, ported from the plugin's 1.4.16):
// - `tuner_stop` has its own short deadline, and the engine process can be ended at once
//   (EngineClient.killProcess) when a stop is not confirmed;
// - engine lines are handed on per stdout chunk with rhythm ticks coalesced (latest wins, order
//   kept);
// - rhythm download DNS lookups are bounded for the whole app (2 at once), a timed-out lookup keeps
//   its place until it has really ended, and no free place fails at once with 'busy'.
import 'dart:async';
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _engineScript = r'''
import json, sys

def out(text):
    sys.stdout.write(text)
    sys.stdout.flush()

def tick(bar):
    return json.dumps({"event": "rhythm_tick", "playing": True, "counting_in": False, "bar": bar,
                       "beat": 1, "step": 0, "step_progress": 0.5, "bpm": 120.0}) + "\n"

for line in sys.stdin:
    req = json.loads(line)
    rid, cmd = req.get("id"), req.get("cmd")
    if cmd == "hello":
        # one burst: 150 ticks, another event, 50 more ticks, then the reply
        burst = "".join(tick(b) for b in range(1, 151))
        burst += json.dumps({"event": "rhythm_stopped", "reason": "audio_error"}) + "\n"
        burst += "".join(tick(b) for b in range(151, 201))
        burst += json.dumps({"id": rid, "ok": True, "version": "v", "formats": [], "youtube": False}) + "\n"
        out(burst)
    elif cmd == "tuner_stop":
        pass  # never confirmed: the microphone "stays open"
    elif cmd == "quit":
        out(json.dumps({"id": rid, "ok": True}) + "\n")
        break
''';

void main() {
  late Directory tmp;
  late String script;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('chords-1714-');
    script = p.join(tmp.path, 'engine.py');
    File(script).writeAsStringSync(_engineScript);
  });
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  EngineClient client() {
    final c = EngineClient(
      executable: '/usr/bin/python3',
      arguments: ['-I', script],
      defaultTimeout: const Duration(seconds: 20),
      tunerStopTimeout: const Duration(milliseconds: 300),
    );
    addTearDown(c.dispose);
    return c;
  }

  test('tuner_stop has its own deadline (5 s by default), shorter than the other commands', () async {
    expect(defaultTunerStopTimeout, const Duration(seconds: 5));
    expect(EngineClient().tunerStopTimeout, defaultTunerStopTimeout);
    final c = client();
    final watch = Stopwatch()..start();
    await expectLater(c.tunerStop(), throwsA(isA<EngineError>().having((e) => e.code, 'code', 'timeout')));
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('killProcess ends the engine at once: pending requests fail, EngineExitedEvent follows', () async {
    final c = client();
    final exited = c.events.where((e) => e is EngineExitedEvent).first;
    await c.start();
    expect(c.isRunning, isTrue);
    final pending = c.tunerStop();
    final pendingResult = expectLater(pending, throwsA(isA<EngineError>().having((e) => e.code, 'code', 'process_exited')));
    expect(await c.killProcess(), isTrue);
    await pendingResult;
    expect(await exited.timeout(const Duration(seconds: 5)), isA<EngineExitedEvent>());
    expect(c.isRunning, isFalse);
    expect(await c.killProcess(), isTrue, reason: 'nothing running is nothing to end');
  });

  test('a burst of rhythm ticks is coalesced: latest wins, order and replies kept', () async {
    final c = client();
    final seen = <EngineEvent>[];
    final sub = c.events.listen(seen.add);
    addTearDown(sub.cancel);
    await c.hello();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final ticks = seen.whereType<RhythmTickEvent>().toList();
    expect(ticks.length, lessThan(20), reason: '200 ticks were sent in one burst');
    expect(ticks.last.bar, 200);
    final stopAt = seen.indexWhere((e) => e is RhythmStoppedEvent);
    expect(stopAt, greaterThan(0));
    // the other event stays between the ticks before it and the ticks after it
    for (final (i, e) in seen.indexed) {
      if (e is RhythmTickEvent) expect(e.bar <= 150, i < stopAt, reason: 'tick ${e.bar} at $i');
    }
    // within the burst's chunks every run of ticks gave one event: the 150th before, the 200th after
    expect(ticks.map((t) => t.bar), containsAll([150, 200]));
  });

  group('rhythm download DNS lookups', () {
    tearDown(() => debugRhythmDnsLookup = null);

    test('at most 2 at once; a timed-out one keeps its place until it ends; none free fails at once', () async {
      expect(maxRhythmDnsLookups, 2);
      var lookups = 0;
      final gate = Completer<List<InternetAddress>>();
      debugRhythmDnsLookup = (host) {
        lookups++;
        return gate.future;
      };
      final url = Uri.parse('https://rhythms.example/pack.json');
      const short = Duration(milliseconds: 200);
      for (var i = 0; i < 2; i++) {
        await expectLater(fetchRhythmPresetsFromUrl(url, timeout: short), throwsA(anything));
      }
      expect(lookups, 2);
      // both lookups are still running (timed out, not ended): no third one starts
      await expectLater(
        fetchRhythmPresetsFromUrl(url, timeout: short),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'busy')),
      );
      expect(lookups, 2);
      // once they really end, their places are free again
      gate.complete([InternetAddress.loopbackIPv4]);
      await Future<void>.delayed(Duration.zero);
      await expectLater(
        fetchRhythmPresetsFromUrl(url, timeout: short),
        throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'blocked_host')),
      );
      expect(lookups, 3);
    });

    test('a lookup that fails at once gives its place back', () async {
      debugRhythmDnsLookup = (host) => Future.error(const SocketException('no such host'));
      final url = Uri.parse('https://rhythms.example/pack.json');
      for (var i = 0; i < 4; i++) {
        await expectLater(
          fetchRhythmPresetsFromUrl(url),
          throwsA(isA<RhythmError>().having((e) => e.code, 'code', 'network')),
        );
      }
    });
  });
}

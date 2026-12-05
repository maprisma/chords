// 1.7.15 (Omarchy Chords marketplace review #16363 on 9937d34, ported from the plugin's 1.4.17):
// EngineClient.killProcess answers true only for a process that has exited (or none ever started),
// never after dispose(), which drops the process before it may have ended.
import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:test/test.dart';

void main() {
  test('killProcess confirms nothing after dispose', () async {
    final c = EngineClient(executable: '/nonexistent-maprisma-chords-engine');
    expect(await c.killProcess(), isTrue, reason: 'no engine was ever started');
    await c.dispose();
    expect(await c.killProcess(), isFalse);
  });
}

// 1.7.13 (#16741 review of the shared plugin library, ported): a model server is reached only at
// 127.0.0.1:<port> over IPv4, the address the send notice names; never 'localhost' or [::1], where a
// separate listener on the same port would be a recipient the user was not shown.
import 'dart:io';

import 'package:maprisma_chords_core/maprisma_chords_core.dart';
import 'package:maprisma_chords_core/src/ai/ask_ai.dart' show localHost, localHosts, localJson;
import 'package:test/test.dart';

void main() {
  test('one host: 127.0.0.1', () {
    expect(localHost, '127.0.0.1');
    expect(localHosts, {'127.0.0.1'});
    for (final id in ['llama:gemma', 'lmstudio:qwen', 'ollama:llama3.2']) {
      expect(modelServerAddress(id), startsWith('127.0.0.1:'), reason: id);
    }
  });

  test('an IPv6-only listener on the port never receives a request', () async {
    ServerSocket v6;
    try {
      v6 = await ServerSocket.bind(InternetAddress.loopbackIPv6, 0, v6Only: true);
    } on SocketException {
      markTestSkipped('no IPv6 loopback');
      return;
    }
    addTearDown(v6.close);
    var connections = 0;
    v6.listen((s) {
      connections++;
      s.destroy();
    });
    for (final host in ['::1', 'localhost', '[::1]']) {
      expect(await localJson('GET', host, v6.port, '/v1/models', null, (_) => true), isNull, reason: host);
    }
    // the IPv4 address: nothing listens there, so the request fails instead of trying [::1]
    expect(await localJson('GET', '127.0.0.1', v6.port, '/v1/models', null, (_) => true), isNull);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(connections, 0);
  });
}

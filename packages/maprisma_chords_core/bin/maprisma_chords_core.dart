import 'dart:io';

import 'package:maprisma_chords_core/src/cli.dart';

Future<void> main(List<String> args) async {
  final code = await runCli(args);
  await stdout.flush();
  exit(code);
}

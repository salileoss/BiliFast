import 'dart:io';

import 'cli.dart';

/// Compiled to an executable by `tool/codemap.dart`, which passes the repo root and the Dart SDK.
Future<void> main(List<String> args) async {
  final code = await runCodemap(
    args,
    root: Platform.environment['CODEMAP_ROOT'] ?? Directory.current.path,
    out: stdout,
    err: stderr,
  );
  await stdout.flush();
  // The analyzer can leave timers behind; nothing is left to wait for.
  exit(code);
}

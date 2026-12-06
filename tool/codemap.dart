import 'dart:io';

/// Runs codemap from an executable compiled into `.dart_tool/codemap/bin/`.
///
/// `dart run` would compile the analyzer from source on every call (about ten seconds), and the analyzer runs
/// about twice as fast compiled ahead of time, so this launcher stays small and builds the executable again only
/// when codemap's sources, the lock file or the SDK change.
Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent.path;
  final dart = Platform.resolvedExecutable;
  final sdk = File(dart).parent.parent.path;
  final sources = [
    ...Directory('$root/tool/codemap').listSync().whereType<File>().where((f) => f.path.endsWith('.dart')),
    File('$root/pubspec.lock'),
  ]..sort((a, b) => a.path.compareTo(b.path));
  var hash = _fnv(Platform.version.codeUnits, 0x811c9dc5);
  for (final source in sources) {
    hash = _fnv(source.readAsBytesSync(), _fnv(source.uri.pathSegments.last.codeUnits, hash));
  }
  final stamp = hash.toRadixString(16).padLeft(8, '0');
  final bin = Directory('$root/.dart_tool/codemap/bin')..createSync(recursive: true);
  final extension = Platform.isWindows ? '.exe' : '';
  final exe = File('${bin.path}/codemap-$stamp$extension');
  if (!exe.existsSync()) {
    stderr.writeln('codemap: compiling the tool, once after each change to it (about 30 s)');
    final temp = '${bin.path}/codemap-$stamp-$pid$extension';
    final result = await Process.run(dart, [
      'compile',
      'exe',
      '$root/tool/codemap/main.dart',
      '-o',
      temp,
    ], workingDirectory: root);
    if (result.exitCode != 0) {
      stderr
        ..write(result.stdout)
        ..write(result.stderr)
        ..writeln('codemap: the compile failed');
      exitCode = 1;
      return;
    }
    install(File(temp), exe);
    cleanBin(bin, exe);
  }
  final process = await Process.start(
    exe.path,
    args,
    mode: ProcessStartMode.inheritStdio,
    environment: {'CODEMAP_ROOT': root, 'CODEMAP_DART_SDK': sdk},
  );
  exitCode = await process.exitCode;
}

int _fnv(List<int> bytes, int hash) {
  for (final byte in bytes) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return hash;
}

/// Moves a finished build into place; another run may have installed the same stamp, or tidied the temp away.
void install(File temp, File exe) {
  try {
    if (temp.existsSync()) temp.renameSync(exe.path);
  } on FileSystemException {
    try {
      if (temp.existsSync()) temp.deleteSync();
    } on FileSystemException {
      // Left for a later cleanup.
    }
  }
}

final _temp = RegExp(r'^codemap-[0-9a-f]{8}-\d+(\.exe)?$');

/// Deletes builds other than [keep]. Another run's temp file is still being written, so a temp file goes only once
/// it is old enough to be abandoned.
void cleanBin(Directory bin, File keep, {DateTime? now}) {
  final abandoned = (now ?? DateTime.now()).subtract(const Duration(hours: 1));
  for (final old in bin.listSync().whereType<File>()) {
    final name = old.uri.pathSegments.last;
    if (name == keep.uri.pathSegments.last) continue;
    try {
      if (_temp.hasMatch(name) && old.statSync().modified.isAfter(abandoned)) continue;
      old.deleteSync();
    } on FileSystemException {
      // Still running in another shell, or gone already; the next build tries again.
    }
  }
}

import 'dart:io';

import '../../../../tool/codemap/cli.dart';

/// A throwaway repo for codemap: [files] by repo-relative path, plus a pubspec and a package config so the
/// analyzer resolves `package:fixture_app/...`.
Directory writeWorkspace(Map<String, String> files) {
  final root = Directory.systemTemp.createTempSync('codemap_');
  final all = {
    'pubspec.yaml': 'name: fixture_app\nenvironment:\n  sdk: ^3.9.0\n',
    '.dart_tool/package_config.json':
        '{"configVersion": 2, "packages": [{"name": "fixture_app", "rootUri": "../", "packageUri": "lib/", '
        '"languageVersion": "3.9"}]}',
    ...files,
  };
  for (final MapEntry(key: path, value: content) in all.entries) {
    File('${root.path}/$path')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(content);
  }
  return root;
}

typedef Run = ({int code, List<String> out, String err});

Future<Run> codemap(Directory root, List<String> args, {String? cwd}) async {
  final out = StringBuffer();
  final err = StringBuffer();
  final code = await runCodemap(args, root: root.path, out: out, err: err, cwd: cwd ?? root.path);
  final lines = out.toString().split('\n')..removeLast();
  return (code: code, out: lines, err: err.toString());
}

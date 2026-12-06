import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/codemap.dart' show cleanBin, install;

void main() {
  late Directory bin;

  setUp(() => bin = Directory.systemTemp.createTempSync('codemap_bin_'));
  tearDown(() => bin.deleteSync(recursive: true));

  File file(String name) => File('${bin.path}/$name')..writeAsStringSync(name);

  test('cleanup keeps the new build and the temp files other runs are still writing', () {
    final now = DateTime.now();
    final keep = file('codemap-aaaaaaaa.exe');
    file('codemap-bbbbbbbb.exe');
    file('codemap-cccccccc-123.exe');
    file('codemap-dddddddd-456.exe').setLastModifiedSync(now.subtract(const Duration(hours: 2)));
    cleanBin(bin, keep, now: now);
    final left = bin.listSync().map((f) => f.uri.pathSegments.last).toList()..sort();
    expect(left, ['codemap-aaaaaaaa.exe', 'codemap-cccccccc-123.exe']);
  });

  test('installing moves the build into place, and a temp already tidied away is no error', () {
    final exe = File('${bin.path}/codemap-aaaaaaaa.exe');
    install(file('codemap-aaaaaaaa-1.exe'), exe);
    expect(exe.readAsStringSync(), 'codemap-aaaaaaaa-1.exe');
    expect(() => install(File('${bin.path}/codemap-aaaaaaaa-2.exe'), exe), returnsNormally);
    expect(exe.existsSync(), isTrue);
  });
}

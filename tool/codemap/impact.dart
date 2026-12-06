import 'dart:collection';

import 'index.dart';
import 'output.dart';

/// What depends on [targets]: each file that reaches one of them, with the number of import hops it takes.
///
/// An export or a part costs no hop: a file that imports a barrel sees what the barrel exports, and a part is
/// its library.
Map<String, ({int hops, String via})> dependents(CodeIndex index, Iterable<String> targets) {
  final reverse = <String, List<({String kind, String source})>>{};
  for (final MapEntry(key: source, value: links) in index.links().entries) {
    for (final link in links) {
      reverse.putIfAbsent(link.target, () => []).add((kind: link.kind, source: source));
    }
  }
  final best = <String, ({int hops, String via})>{for (final t in targets) t: (hops: 0, via: '')};
  final queue = Queue<String>.of(targets);
  while (queue.isNotEmpty) {
    final file = queue.removeFirst();
    final hops = best[file]!.hops;
    for (final edge in reverse[file] ?? const <({String kind, String source})>[]) {
      final cost = edge.kind == 'i' ? 1 : 0;
      final next = hops + cost;
      final known = best[edge.source];
      if (known != null && known.hops <= next) continue;
      best[edge.source] = (hops: next, via: edge.kind);
      if (cost == 0) {
        queue.addFirst(edge.source);
      } else {
        queue.addLast(edge.source);
      }
    }
  }
  for (final t in targets) {
    best.remove(t);
  }
  return best;
}

bool isTestFile(Workspace workspace, String rel) => workspace.isTest(rel) && rel.endsWith('_test.dart');

/// `test/<path under lib>_test.dart` for a file under a package's `lib/`.
List<String> conventionalTests(Workspace workspace, String rel) {
  final parts = rel.split('/');
  final libAt = parts.indexOf('lib');
  if (libAt < 0 || !rel.endsWith('.dart')) return const [];
  final base = parts.sublist(0, libAt).join('/');
  final under = parts.sublist(libAt + 1);
  String test(List<String> path) {
    final file = '${path.join('/').replaceFirst(RegExp(r'\.dart$'), '')}_test.dart';
    return base.isEmpty ? 'test/$file' : '$base/test/$file';
  }

  return {test(under), if (under.length > 1 && under.first == 'src') test(under.sublist(1))}.toList();
}

List<String> impactLines(CodeIndex index, List<String> targets, {required int max, int hops = 2}) {
  final workspace = index.workspace;
  final found = dependents(index, targets);
  final lines = <String>[];

  final direct = [
    for (final MapEntry(key: path, value: d) in found.entries)
      if (d.hops <= 1)
        switch (d.via) {
          'e' => '  $path  exports',
          'p' || 'o' => '  $path  part',
          _ => '  $path',
        },
  ]..sort((a, b) => workspace.compare(a.trim(), b.trim()));
  lines.add('direct importers (${direct.length}):');
  if (direct.isEmpty) lines.add('  none');
  addCapped(lines, direct, max);

  final tests = found.keys.where(workspace.isTest).length;
  lines.add('transitive: ${plural(found.length, 'file')} (${found.length - tests} lib, $tests in tests)');

  final toRun = <String>{
    for (final MapEntry(key: path, value: d) in found.entries)
      if (d.hops <= hops && isTestFile(workspace, path)) path,
    for (final t in targets)
      for (final c in conventionalTests(workspace, t))
        if (index.files.containsKey(c)) c,
    for (final t in targets)
      if (isTestFile(workspace, t)) t,
  }.toList()..sort(workspace.compare);
  lines.add('tests to run (${toRun.length}):');
  final farther = found.keys.where((f) => isTestFile(workspace, f) && !toRun.contains(f)).length;
  lines.add(
    '  (within ${plural(hops, 'import')}'
    '${farther == 0 ? '' : '; ${farther == 1 ? '1 more test reaches it' : '$farther more tests reach it'}'})',
  );
  if (toRun.isEmpty) lines.add('  none');
  addCapped(lines, [for (final t in toRun) '  $t'], max);

  final app = toRun.where((t) => t.startsWith('test/')).toList();
  final integration = toRun.where((t) => t.startsWith('integration_test/')).toList();
  if (app.isNotEmpty) {
    lines.add(['fvm flutter test', ..._folded(index.files.keys, app)].join(' '));
  }
  final packages = <String, List<String>>{};
  for (final t in toRun.where((t) => t.startsWith('packages/'))) {
    final parts = t.split('/');
    packages.putIfAbsent('${parts[0]}/${parts[1]}', () => []).add(parts.skip(2).join('/'));
  }
  for (final MapEntry(key: package, value: paths) in packages.entries) {
    final files = [
      for (final f in index.files.keys)
        if (f.startsWith('$package/')) f.substring(package.length + 1),
    ];
    lines.add(['in $package: fvm dart test', ..._folded(files, paths)].join(' '));
  }
  if (integration.isNotEmpty) {
    lines.add('integration_test, on the Windows app: fvm flutter test ${integration.join(' ')}');
  }
  return lines;
}

/// [tests] (all under `test/`) with each folder whose tests are all in the list named once; none for all of them.
List<String> _folded(Iterable<String> files, List<String> tests) {
  final all = files.where((f) => f.startsWith('test/') && f.endsWith('_test.dart')).toSet();
  final chosen = tests.toSet();
  if (chosen.containsAll(all)) return const [];
  final folded = <String>{};
  for (final test in tests) {
    var pick = test;
    final parts = test.split('/');
    for (var depth = 2; depth < parts.length; depth++) {
      final dir = parts.take(depth).join('/');
      if (all.where((f) => f.startsWith('$dir/')).every(chosen.contains)) {
        pick = dir;
        break;
      }
    }
    folded.add(pick);
  }
  return folded.toList()..sort();
}

import 'dart:io';

import 'package:glob/glob.dart';
import 'package:path/path.dart' as p;

import 'index.dart';
import 'output.dart';

final _globChars = RegExp(r'[*?\[{]');

bool isGlob(String pattern) => pattern.contains(_globChars);

/// The indexed files an area names: a folder, a single file or a glob.
List<String> areaFiles(CodeIndex index, String area) {
  if (isGlob(area)) {
    final glob = Glob(area, context: p.posix);
    return index.files.keys.where(glob.matches).toList();
  }
  final rel = index.workspace.rel(area);
  return index.files.keys.where((f) => f == rel || f.startsWith('$rel/')).toList();
}

/// The test folder that mirrors an area under a `lib/`: `lib/a/b` to `test/a/b`.
String? testFolder(String area) {
  var dir = isGlob(area) ? p.posix.dirname('${area.substring(0, area.indexOf(_globChars))}x') : area;
  if (dir.endsWith('.dart')) dir = p.posix.dirname(dir);
  final parts = dir.split('/');
  final libAt = parts.indexOf('lib');
  if (libAt < 0) return null;
  return [...parts.take(libAt), 'test', ...parts.skip(libAt + 1)].join('/');
}

List<String> featureLines(CodeIndex index, String area, {required int max}) {
  final shownArea = isGlob(area) ? area : index.workspace.rel(area);
  final files = areaFiles(index, area)..sort();
  final total = files.fold<int>(0, (sum, f) => sum + index.files[f]!.lines);
  final lines = ['$shownArea: ${plural(files.length, 'file')}, ${plural(total, 'line')}'];
  addCapped(lines, [for (final f in files) ...wrap(_fileRow(index, f))], max);

  final tests = testFolder(shownArea);
  final testArea = tests == null ? const <String>[] : index.files.keys.where((f) => f.startsWith('$tests/')).toList();
  final testFiles = testArea.where((f) => f.endsWith('_test.dart')).toList();
  final fakes = {
    for (final f in [...files, ...testArea])
      if (p.posix.basename(f).startsWith('fake_')) f,
  }.toList()..sort();
  lines.add(fakes.isEmpty ? 'fakes: none' : 'fakes:');
  addCapped(lines, [for (final f in fakes) '  $f'], max);
  lines.add(switch (tests) {
    null => 'tests: no mirrored test folder',
    _ when testFiles.isEmpty => 'tests: $tests (none)',
    _ => 'tests: $tests (${plural(testFiles.length, 'file')})',
  });

  final rules = matchingRules(index.workspace.root, [...files, ...testFiles]);
  lines.add(rules.isEmpty ? 'rules: none' : 'rules:');
  addCapped(lines, [for (final r in rules) '  $r'], max);
  return lines;
}

String _fileRow(CodeIndex index, String path) {
  final entry = index.files[path]!;
  final types = [
    for (final d in entry.decls)
      if (d.isType && !d.isPrivate) d.name,
  ];
  return '  $path (${entry.lines})${types.isEmpty ? '' : ': ${types.join(', ')}'}';
}

/// `.claude/rules/*.md` files whose `paths:` front matter matches any of [files].
List<String> matchingRules(String root, List<String> files) {
  final dir = Directory(p.join(root, '.claude', 'rules'));
  if (!dir.existsSync()) return const [];
  final rules = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.md')).toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  return [
    for (final rule in rules)
      if (rulePaths(rule.readAsStringSync()).map((g) => Glob(g, context: p.posix)).any((g) => files.any(g.matches)))
        '.claude/rules/${p.basename(rule.path)}',
  ];
}

/// The globs a rule's front matter lists under `paths:`, inline or one per line.
List<String> rulePaths(String markdown) {
  final lines = markdown.replaceAll('\r\n', '\n').split('\n');
  if (lines.first.trim() != '---') return const [];
  final end = lines.indexWhere((l) => l.trim() == '---', 1);
  if (end < 0) return const [];
  final front = lines.sublist(1, end);
  final at = front.indexWhere((l) => l.startsWith('paths:'));
  if (at < 0) return const [];
  String unquote(String s) => s.trim().replaceAll(RegExp(r'''^["']|["']$'''), '');
  final inline = front[at].substring('paths:'.length).trim();
  final items = inline.isNotEmpty
      ? inline.replaceAll(RegExp(r'^\[|\]$'), '').split(',')
      : [
          for (final line in front.skip(at + 1).takeWhile((l) => l.trim().isEmpty || l.trimLeft().startsWith('-')))
            if (line.trim().isNotEmpty) line.trimLeft().substring(1),
        ];
  return [
    for (final item in items)
      if (unquote(item).isNotEmpty) unquote(item),
  ];
}

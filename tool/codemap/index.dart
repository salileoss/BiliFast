import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'summary.dart';

/// The repo as codemap sees it: its root, the folders it maps and the packages its imports name.
class Workspace {
  Workspace(String root, {String? cwd})
    : root = p.normalize(p.absolute(root)),
      cwd = p.normalize(p.absolute(cwd ?? Directory.current.path)),
      packages = _packages(p.normalize(p.absolute(root)));

  final String root;

  /// The folder the user runs codemap from; a relative path is looked for here first.
  final String cwd;

  /// Package name to its `lib` folder, repo-relative.
  final Map<String, String> packages;

  static final _name = RegExp(r'^name:\s*([A-Za-z_][\w]*)', multiLine: true);

  static Map<String, String> _packages(String root) {
    final packages = <String, String>{};
    void read(String dir) {
      final pubspec = File(p.join(root, dir, 'pubspec.yaml'));
      if (!pubspec.existsSync()) return;
      final name = _name.firstMatch(pubspec.readAsStringSync())?[1];
      if (name != null) packages[name] = dir.isEmpty ? 'lib' : '$dir/lib';
    }

    read('');
    for (final dir in packageDirs(root)) {
      read(dir);
    }
    return packages;
  }

  static List<String> packageDirs(String root) {
    final packages = Directory(p.join(root, 'packages'));
    if (!packages.existsSync()) return const [];
    return [
      for (final entity in packages.listSync())
        if (entity is Directory && File(p.join(entity.path, 'pubspec.yaml')).existsSync())
          'packages/${p.basename(entity.path)}',
    ]..sort();
  }

  List<String> get scopeDirs => [
    'lib',
    'test',
    'integration_test',
    'tool',
    for (final dir in packageDirs(root)) ...['$dir/lib', '$dir/test', '$dir/bin'],
  ];

  String abs(String rel) => p.join(root, p.joinAll(p.posix.split(rel)));

  /// A path as the user typed it (absolute, or relative to the current folder or else the root), made repo-relative.
  String rel(String path) {
    final here = p.join(cwd, path);
    final absolute = p.isAbsolute(path)
        ? path
        : FileSystemEntity.typeSync(here) != FileSystemEntityType.notFound
        ? here
        : p.join(root, path);
    return p.relative(p.normalize(absolute), from: root).replaceAll(r'\', '/');
  }

  /// The repo-relative file a directive's URI names, or null when it is outside the repo.
  String? resolve(String fromRel, String uri) {
    if (uri.startsWith('package:')) {
      final slash = uri.indexOf('/');
      if (slash < 0) return null;
      final lib = packages[uri.substring('package:'.length, slash)];
      return lib == null ? null : '$lib/${uri.substring(slash + 1)}';
    }
    if (uri.contains(':')) return null;
    return p.posix.normalize(p.posix.join(p.posix.dirname(fromRel), uri));
  }

  bool isTest(String rel) =>
      rel.startsWith('test/') ||
      rel.startsWith('integration_test/') ||
      (rel.startsWith('packages/') && rel.split('/')[2] == 'test');

  /// Library code first, then tests; alphabetical within each.
  int compare(String a, String b) {
    final byTest = (isTest(a) ? 1 : 0) - (isTest(b) ? 1 : 0);
    return byTest != 0 ? byTest : a.compareTo(b);
  }
}

class IndexedFile {
  IndexedFile(this.size, this.modified, this.lines, this.decls, this.links, this.identifiers);

  factory IndexedFile.fromSummary(int size, int modified, FileSummary summary) => IndexedFile(
    size,
    modified,
    summary.lines,
    summary.decls,
    summary.links,
    (summary.identifiers.toList()..sort()).join(' '),
  );

  factory IndexedFile.fromJson(List<dynamic> json) => IndexedFile(
    json[0] as int,
    json[1] as int,
    json[2] as int,
    [for (final d in json[3] as List<dynamic>) Decl.fromJson(d as List<dynamic>)],
    [for (final l in json[4] as List<dynamic>) Link((l as List<dynamic>)[0] as String, l[1] as String)],
    json[5] as String,
  );

  final int size;
  final int modified;
  final int lines;
  final List<Decl> decls;
  final List<Link> links;

  /// Space-separated, sorted identifiers.
  final String identifiers;

  Set<String>? _identifierSet;

  bool mentions(String identifier) => (_identifierSet ??= identifiers.split(' ').toSet()).contains(identifier);

  List<Object> toJson() => [
    size,
    modified,
    lines,
    [for (final d in decls) d.toJson()],
    [
      for (final l in links) [l.kind, l.uri],
    ],
    identifiers,
  ];
}

/// The parse-only index, kept in `.dart_tool/codemap/` and refreshed for changed files on every open.
class CodeIndex {
  CodeIndex._(this.workspace, this.files, this.parsed);

  /// Bump when the stored shape or what is stored changes.
  static const version = 1;

  final Workspace workspace;

  /// Repo-relative path to its entry, in path order.
  final Map<String, IndexedFile> files;

  /// How many files this open parsed again.
  final int parsed;

  static File indexFile(String root) => File(p.join(root, '.dart_tool', 'codemap', 'index.json'));

  static CodeIndex open(Workspace workspace) {
    final file = indexFile(workspace.root);
    var old = <String, IndexedFile>{};
    if (file.existsSync()) {
      try {
        final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
        if (json['version'] == version) {
          old = {
            for (final MapEntry(:key, :value) in (json['files'] as Map<String, dynamic>).entries)
              key: IndexedFile.fromJson(value as List<dynamic>),
          };
        }
      } on FormatException {
        // A torn write is rebuilt below.
      }
    }
    final files = <String, IndexedFile>{};
    var parsed = 0;
    for (final MapEntry(key: rel, value: stat) in _scan(workspace).entries) {
      final previous = old[rel];
      if (previous != null && previous.size == stat.size && previous.modified == stat.modified) {
        files[rel] = previous;
        continue;
      }
      final content = File(workspace.abs(rel)).readAsStringSync();
      files[rel] = IndexedFile.fromSummary(stat.size, stat.modified, summarize(content, path: workspace.abs(rel)));
      parsed++;
    }
    if (parsed > 0 || files.length != old.length) {
      _save(file, files);
    }
    return CodeIndex._(workspace, files, parsed);
  }

  static void _save(File file, Map<String, IndexedFile> files) {
    file.parent.createSync(recursive: true);
    final temp = File('${file.path}.$pid.tmp');
    temp.writeAsStringSync(
      jsonEncode({
        'version': version,
        'files': {for (final MapEntry(:key, :value) in files.entries) key: value.toJson()},
      }),
    );
    temp.renameSync(file.path);
  }

  static Map<String, ({int size, int modified})> _scan(Workspace workspace) {
    final found = <String, ({int size, int modified})>{};
    for (final dir in workspace.scopeDirs) {
      final directory = Directory(workspace.abs(dir));
      if (!directory.existsSync()) continue;
      for (final entity in directory.listSync(recursive: true, followLinks: false)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final rel = workspace.rel(entity.path);
        if (rel.split('/').any((part) => part.startsWith('.'))) continue;
        final stat = entity.statSync();
        found[rel] = (size: stat.size, modified: stat.modified.millisecondsSinceEpoch);
      }
    }
    return Map.fromEntries(found.entries.toList()..sort((a, b) => a.key.compareTo(b.key)));
  }

  /// The files each file links to, resolved and limited to files in the index.
  Map<String, List<({String kind, String target})>> links() => {
    for (final MapEntry(:key, :value) in files.entries)
      key: [
        for (final link in value.links)
          if (workspace.resolve(key, link.uri) case final target? when files.containsKey(target))
            (kind: link.kind, target: target),
      ],
  };
}

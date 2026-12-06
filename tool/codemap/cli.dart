import 'dart:io';

import 'package:args/args.dart';

import 'feature.dart';
import 'find.dart';
import 'impact.dart';
import 'index.dart';
import 'outline.dart';
import 'output.dart';
import 'summary.dart';
import 'uses.dart';

const usage = '''
codemap: a map of this repo's Dart code, for agents.

  outline <file>...        each declaration with its line range; --public hides _names,
                             --match <text> keeps the names that contain it
  find <name>              where a name is declared (Type.member too); --like for substrings
  uses <Name>              every reference to a declaration, resolved by the analyzer
  uses <Type>.<member>       --at path:line picks one of several; --no-tests, --tests-only
  impact <file>...         who depends on the files, and the tests within --hops imports (2)
  feature <dir or glob>    an area's files, public types, fakes, tests and rules

Every list but outline's stops at --max lines (60) with a "+N more" line. Paths are taken from the
current folder first, then from the repo root.''';

ArgParser _parser() {
  final parser = ArgParser()..addFlag('help', abbr: 'h', negatable: false);
  ArgParser command(String name) => parser.addCommand(name)
    ..addOption('max', help: 'Longest list to print: 60, or the whole outline.')
    ..addFlag('help', abbr: 'h', negatable: false);
  command('outline')
    ..addFlag('public', negatable: false, help: 'Hide names that start with _.')
    ..addOption('match', help: 'Keep only names that contain this, ignoring case.');
  command('find').addFlag('like', negatable: false, help: 'Match substrings, ignoring case.');
  command('uses')
    ..addOption('at', help: 'path:line of the declaration, when the name has several.')
    ..addFlag('tests', defaultsTo: true, help: 'Include references in tests.')
    ..addFlag('tests-only', negatable: false, help: 'Only references in tests.');
  command('impact').addOption('hops', defaultsTo: '2', help: 'Import hops a test may be from the files.');
  command('feature');
  return parser;
}

Future<int> runCodemap(
  List<String> arguments, {
  required String root,
  required StringSink out,
  required StringSink err,
  String? cwd,
}) async {
  final watch = Stopwatch()..start();
  final ArgResults args;
  try {
    args = _parser().parse(arguments);
  } on ArgParserException catch (e) {
    err.writeln('codemap: ${e.message}');
    return 2;
  }
  final command = args.command;
  if (command == null || command.flag('help') || args.flag('help')) {
    out.writeln(usage);
    if (command != null || args.flag('help')) return 0;
    err.writeln('codemap: name a command: outline, find, uses, impact or feature');
    return 2;
  }
  final name = command.name!;
  try {
    final given = command.option('max');
    final max = given == null ? (name == 'outline' ? 1 << 30 : 60) : int.tryParse(given) ?? 0;
    if (max < 1) throw CodemapError('--max takes a whole number above 0');
    final workspace = Workspace(root, cwd: cwd);
    final lines = switch (name) {
      'outline' => _outline(command, workspace, max),
      'find' => _find(command, workspace, max),
      'uses' => await _uses(command, workspace, max, err),
      'impact' => _impact(command, workspace, max),
      _ => _feature(command, workspace, max),
    };
    lines.forEach(out.writeln);
    err.writeln('codemap $name: ${(watch.elapsedMilliseconds / 1000).toStringAsFixed(2)} s');
    return 0;
  } on CodemapError catch (e) {
    e.lines.forEach(out.writeln);
    err.writeln('codemap $name: ${e.message}');
    return e.exitCode;
  }
}

String _single(ArgResults command, String what) {
  if (command.rest.length != 1) throw CodemapError('takes one argument: $what');
  return command.rest.single;
}

List<String> _files(ArgResults command, Workspace workspace) {
  if (command.rest.isEmpty) throw CodemapError('takes one or more files');
  return [
    for (final arg in command.rest)
      if (!arg.endsWith('.dart'))
        throw CodemapError('not a Dart file: $arg')
      else if (File(workspace.abs(workspace.rel(arg))).existsSync())
        workspace.rel(arg)
      else
        throw CodemapError('no such file: $arg'),
  ];
}

List<String> _outline(ArgResults command, Workspace workspace, int max) => [
  for (final rel in _files(command, workspace))
    ...outlineLines(
      rel,
      summarize(File(workspace.abs(rel)).readAsStringSync(), path: workspace.abs(rel)),
      publicOnly: command.flag('public'),
      match: command.option('match'),
      max: max,
    ),
];

List<String> _find(ArgResults command, Workspace workspace, int max) {
  final query = _single(command, '<name>');
  final found = findDecls(CodeIndex.open(workspace), query, like: command.flag('like'));
  if (found.isEmpty) return ['no declaration named $query'];
  final lines = <String>[];
  addCapped(lines, found.map(foundLine).toList(), max);
  return lines;
}

Future<List<String>> _uses(ArgResults command, Workspace workspace, int max, StringSink err) {
  final query = _single(command, '<Name> or <Type>.<member>');
  return usesLines(
    CodeIndex.open(workspace),
    query,
    at: command.option('at'),
    withTests: command.flag('tests'),
    testsOnly: command.flag('tests-only'),
    max: max,
    err: err,
  );
}

List<String> _impact(ArgResults command, Workspace workspace, int max) {
  final files = _files(command, workspace);
  final index = CodeIndex.open(workspace);
  for (final f in files) {
    if (!index.files.containsKey(f)) throw CodemapError('not a Dart file codemap maps: $f');
  }
  final hops = int.tryParse(command.option('hops')!) ?? -1;
  if (hops < 0) throw CodemapError('--hops takes a whole number');
  return impactLines(index, files, max: max, hops: hops);
}

List<String> _feature(ArgResults command, Workspace workspace, int max) {
  final area = _single(command, '<dir or glob>');
  final index = CodeIndex.open(workspace);
  if (areaFiles(index, area).isEmpty) throw CodemapError('no Dart files in $area');
  return featureLines(index, area, max: max);
}

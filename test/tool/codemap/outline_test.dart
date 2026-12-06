import 'package:flutter_test/flutter_test.dart';

import '../../../tool/codemap/outline.dart';
import '../../../tool/codemap/summary.dart';
import 'fixtures/fixture_workspace.dart';

const _source = '''
import 'dart:async';

/// A player of one video. It plays [Clip]s, see [Player.play].
abstract class Player<T extends Object> extends Base with Logging implements Disposable {
  Player(this.name, {required int volume});

  const Player.silent() : name = '';

  factory Player.of(String name) => throw UnimplementedError();

  final double width, height;
  final double depth;
  static int count = 0;
  String name;
  int _secret = 0;

  bool get isPlaying => false;

  set volume(int value) {}

  Future<void> play(Duration at, [bool loud = false]) async {}

  static T pick<T>(List<T> from) => from.first;

  bool operator ==(Object other) => false;

  void _hidden() {}
}

mixin Logging on Base {
  void log(String line) {}
}

enum Mode with Logging {
  small,
  large;

  bool get isLarge => this == large;
}

extension Seconds on Duration {
  double get seconds => inMilliseconds / 1000;
}

extension on String {
  String get shout => toUpperCase();
}

extension type Cid(int value) implements Object {}

typedef Opener = void Function(String bvid, {int? cid});

/// Whether a link is ours. Only https links count.
bool isOurs(String link) => true;

int get version => 2;

const kGap = 1, kWide = 2;

class _Private {}
''';

List<String> _outline({bool publicOnly = false, int max = 60}) =>
    outlineLines('lib/player.dart', summarize(_source), publicOnly: publicOnly, max: max);

void main() {
  test('a class shows its type parameters, clauses, range and the first sentence of its doc', () {
    expect(
      _outline(),
      contains(
        'abstract class Player<T extends Object> extends Base with Logging implements Disposable  3-28'
        '  // A player of one video.',
      ),
    );
  });

  test('constructors, factories, getters, setters, operators and static members each get a line', () {
    final lines = _outline();
    expect(
      lines,
      containsAll([
        '  Player(this.name, {required int volume})  5',
        '  const Player.silent()  7',
        '  factory Player.of(String name)  9',
        '  bool get isPlaying  17',
        '  set volume(int value)  19',
        '  Future<void> play(Duration at, [bool loud])  21',
        '  static T pick<T>(List<T> from)  23',
        '  bool operator ==(Object other)  25',
      ]),
    );
  });

  test('fields of one type share a line, a different type starts a new one', () {
    final lines = _outline();
    expect(lines, contains('  final double width, height, depth  11-12'));
    expect(lines, contains('  static int count  13'));
    expect(lines, contains('  String name  14'));
  });

  test('mixins, enums, extensions, extension types and typedefs', () {
    final lines = _outline();
    expect(
      lines,
      containsAll([
        'mixin Logging on Base  30-32',
        '  void log(String line)  31',
        'enum Mode with Logging  34-39',
        '  values small, large  35-36',
        '  bool get isLarge  38',
        'extension Seconds on Duration  41-43',
        '  double get seconds  42',
        'extension on String  45-47',
        '  String get shout  46',
        'extension type Cid(int value) implements Object  49',
        'typedef Opener = void Function(String bvid, {int? cid})  51',
      ]),
    );
  });

  test('top-level functions, getters and variables name their kind', () {
    final lines = _outline();
    expect(lines, contains('function bool isOurs(String link)  53-54  // Whether a link is ours.'));
    expect(lines, contains('getter int version  56'));
    expect(lines, contains('variable const kGap, kWide  58'));
  });

  test('--public hides names that start with an underscore', () {
    final all = _outline();
    final public = _outline(publicOnly: true);
    expect(all, contains('  int _secret  15'));
    expect(all.any((l) => l.contains('_hidden')), isTrue);
    expect(all.any((l) => l.startsWith('class _Private')), isTrue);
    expect(public.any((l) => l.contains('_secret') || l.contains('_hidden') || l.contains('_Private')), isFalse);
  });

  test('the header gives the path and the line count', () {
    expect(_outline().first, 'lib/player.dart (60 lines)');
  });

  test('a long list stops at --max with a +N more line', () {
    final lines = _outline(max: 3);
    expect(lines, hasLength(5));
    expect(lines.last, startsWith('+'));
    expect(lines.last, endsWith(' more'));
  });

  test('a doc sentence is cut at 80 characters and loses its link brackets', () {
    final summary = summarize('''
/// This sentence about [Thing] goes on and on, well past the eighty characters an outline line allows it.
class Thing {}
''');
    final doc = summary.outline.single.doc!;
    expect(doc, hasLength(80));
    expect(doc, startsWith('This sentence about Thing goes'));
    expect(doc, endsWith('…'));
  });

  test('a signature too long for one line wraps after a comma', () {
    final summary = summarize('''
class Wide {
  Wide({required int first, required int second, required int third, required int fourth, required int fifth, required int sixth});
}
''');
    final lines = outlineLines('lib/wide.dart', summary, publicOnly: false, max: 60);
    expect(lines.every((l) => l.length <= 120), isTrue);
    expect(lines[2], startsWith('  Wide({required int first'));
    expect(lines[3], startsWith('      required int'));
    expect(lines.last, endsWith('  2'));
  });

  test('outline through the command line reads the file and parses only', () async {
    final root = writeWorkspace({'lib/a.dart': 'class A {\n  void go() {}\n}\n'});
    addTearDown(() => root.deleteSync(recursive: true));
    final run = await codemap(root, ['outline', 'lib/a.dart']);
    expect(run.code, 0);
    expect(run.out, ['lib/a.dart (3 lines)', 'class A  1-3', '  void go()  2']);
  });

  test('--match keeps the names that contain the text, each member under its type', () {
    final lines = outlineLines('lib/player.dart', summarize(_source), publicOnly: false, match: 'LOG', max: 60);
    expect(lines, ['lib/player.dart (60 lines)', 'mixin Logging on Base  30-32', '  void log(String line)  31']);
    final member = outlineLines('lib/player.dart', summarize(_source), publicOnly: false, match: 'shout', max: 60);
    expect(member, ['lib/player.dart (60 lines)', 'extension on String  45-47', '  String get shout  46']);
  });

  test('a file the parser had to recover says its outline may be wrong', () {
    final lines = outlineLines('lib/broken.dart', summarize('class A {\n  void go( {}\n'), publicOnly: false, max: 60);
    expect(lines[1], matches(RegExp(r'^parse errors: \d+ \(outline may be wrong\)$')));
    expect(outlineLines('lib/a.dart', summarize('class A {}\n'), publicOnly: false, max: 60), hasLength(2));
  });

  test('outline is whole by default and refuses a file that is not Dart', () async {
    final methods = [for (var i = 0; i < 70; i++) '  void m$i() {}'].join('\n');
    final root = writeWorkspace({'lib/big.dart': 'class Big {\n$methods\n}\n', 'README.md': '# Read me\n'});
    addTearDown(() => root.deleteSync(recursive: true));
    final whole = await codemap(root, ['outline', 'lib/big.dart']);
    expect(whole.out, hasLength(72));
    expect(whole.out.last, '  void m69()  71');
    expect((await codemap(root, ['outline', 'lib/big.dart', '--max', '5'])).out.last, '+66 more');
    final readme = await codemap(root, ['outline', 'README.md']);
    expect(readme.code, 2);
    expect(readme.out, isEmpty);
    expect(readme.err.trim(), 'codemap outline: not a Dart file: README.md');
  });

  test('a path is looked for in the current folder first, then from the repo root', () async {
    final root = writeWorkspace({'lib/sub/a.dart': 'class A {}\n', 'lib/b.dart': 'class B {}\n'});
    addTearDown(() => root.deleteSync(recursive: true));
    final here = await codemap(root, ['outline', 'a.dart'], cwd: '${root.path}/lib/sub');
    expect(here.out.first, 'lib/sub/a.dart (1 line)');
    final fromRoot = await codemap(root, ['outline', 'lib/b.dart'], cwd: '${root.path}/lib/sub');
    expect(fromRoot.out.first, 'lib/b.dart (1 line)');
  });
}

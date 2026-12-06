import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'fixtures/fixture_workspace.dart';

void main() {
  late Directory root;

  setUpAll(() {
    root = writeWorkspace({
      'lib/player.dart': '''
class Player {
  Player();

  Player.named();

  void play() {}

  int get speed => 1;
}

void play() {}
''',
      'lib/other/player.dart': '''
class Player {}

mixin PlayerMixin {}
''',
      'test/player_test.dart': '''
class FakePlayer {
  void play() {}
}

void main() {}
''',
    });
  });

  tearDownAll(() => root.deleteSync(recursive: true));

  test('a name declared in several places lists each, library code before tests', () async {
    final run = await codemap(root, ['find', 'play']);
    expect(run.code, 0);
    expect(run.out, [
      'lib/player.dart:6 method Player.play',
      'lib/player.dart:11 function play',
      'test/player_test.dart:2 method FakePlayer.play',
    ]);
  });

  test('the same class name in two files is listed twice', () async {
    final run = await codemap(root, ['find', 'Player']);
    expect(run.out, ['lib/other/player.dart:1 class Player', 'lib/player.dart:1 class Player']);
  });

  test('Type.member narrows to one type, constructors included', () async {
    expect((await codemap(root, ['find', 'Player.named'])).out, ['lib/player.dart:4 constructor Player.named']);
    expect((await codemap(root, ['find', 'Player.new'])).out, ['lib/player.dart:2 constructor Player.new']);
    expect((await codemap(root, ['find', 'FakePlayer.play'])).out, ['test/player_test.dart:2 method FakePlayer.play']);
  });

  test('--like matches substrings whatever their case', () async {
    final run = await codemap(root, ['find', '--like', 'playermix']);
    expect(run.out, ['lib/other/player.dart:3 mixin PlayerMixin']);
  });

  test('a list longer than --max ends with +N more', () async {
    final run = await codemap(root, ['find', '--like', 'play', '--max', '2']);
    expect(run.out, hasLength(3));
    expect(run.out.last, matches(RegExp(r'^\+\d+ more$')));
  });

  test('a name declared nowhere says so', () async {
    final run = await codemap(root, ['find', 'Nothing']);
    expect(run.code, 0);
    expect(run.out, ['no declaration named Nothing']);
  });

  test('usage errors exit with 2 and one line', () async {
    for (final args in [
      <String>[],
      ['nope'],
      ['find'],
      ['find', 'a', 'b'],
      ['find', 'a', '--max', '0'],
      ['outline'],
      ['outline', 'lib/missing.dart'],
      ['uses', 'Player', '--no-tests', '--tests-only'],
      ['feature', 'lib/nowhere'],
    ]) {
      final run = await codemap(root, args);
      expect(run.code, 2, reason: '$args');
      expect(run.err.trim().split('\n'), hasLength(1), reason: '$args');
    }
  });
}

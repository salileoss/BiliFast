import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/codemap/uses.dart';
import 'fixtures/fixture_workspace.dart';

const _runner = '''
/// Every [Runner] runs.
abstract class Runner {
  void run();

  int get count => 0;
}

class FastRunner extends Runner {
  @override
  void run() {}
}

class Logged implements Runner {
  @override
  void run() {}

  @override
  int get count => 1;
}

mixin Tracing on Runner {}

class Job {
  void run() {}
}
''';

const _use = '''
import 'runner.dart';

// Runner in a comment, and Runner.run too.
void start(Runner runner, Job job) {
  runner.run();
  job.run();
  print('Runner and run in a string');
  final all = <Runner>[runner];
  all.first.run();
  runner.run(); runner.run();
}
''';

const _test = '''
import 'package:fixture_app/runner.dart';

void main() {
  Runner runner = FastRunner();
  runner.run();
  FastRunner().run();
}
''';

const _clock = '''
class Clock {
  Clock();

  Clock.frozen() : this();
}

class Wall extends Clock {
  Wall() : super.frozen();
}

final clocks = [Clock(), Clock.frozen(), Clock.new];
''';

const _counter = '''
class Counter {
  Counter(this.value);

  int value;

  void bump() {
    value++;
    value += 2;
    this.value = value * 2;
  }
}

int read(Counter c) => c.value;
''';

// Resolving starts by linking the SDK's own libraries, which takes a while on a cold cache.
const _slow = Timeout(Duration(minutes: 3));

void main() {
  late Directory root;

  setUpAll(() {
    root = writeWorkspace({
      'lib/runner.dart': _runner,
      'lib/use.dart': _use,
      'lib/clock.dart': _clock,
      'lib/counter.dart': _counter,
      'test/use_test.dart': _test,
    });
  });

  tearDownAll(() => root.deleteSync(recursive: true));

  test('a Dart SDK is found for the analyzer', () {
    expect(findDartSdk(), isNotNull);
  });

  test('a type counts its subclasses, implementers and mixins, and skips comments and strings', () async {
    final run = await codemap(root, ['uses', 'Runner']);
    expect(run.code, 0, reason: run.err);
    expect(run.out, [
      'class Runner  lib/runner.dart:2',
      '6 references in 3 files, 1 in tests',
      'lib/runner.dart (3)',
      '  lib/runner.dart:8  in FastRunner  extends',
      '  lib/runner.dart:13  in Logged  implements',
      '  lib/runner.dart:21  in Tracing  on',
      'lib/use.dart (2)',
      '  lib/use.dart:4  in start',
      '  lib/use.dart:8  in start',
      'test/use_test.dart (1)',
      '  test/use_test.dart:4  in main',
    ]);
  }, timeout: _slow);

  test('a member is told apart from a same-named one, and lists its overrides and the calls through them', () async {
    final runner = await codemap(root, ['uses', 'Runner.run']);
    expect(runner.out, [
      'method Runner.run  lib/runner.dart:3',
      '5 references in 2 files, 1 in tests; 2 overrides, 1 call through overrides',
      'lib/use.dart (4)',
      '  lib/use.dart:5  in start',
      '  lib/use.dart:9  in start',
      '  lib/use.dart:10  in start  (x2)',
      'test/use_test.dart (1)',
      '  test/use_test.dart:5  in main',
      'overridden in 2:',
      '  lib/runner.dart:10 FastRunner.run',
      '  lib/runner.dart:15 Logged.run',
      'calls through overrides (1):',
      'test/use_test.dart (1)',
      '  test/use_test.dart:6  in main',
    ]);
    final job = await codemap(root, ['uses', 'Job.run']);
    expect(job.out, [
      'method Job.run  lib/runner.dart:24',
      '1 reference in 1 file, 0 in tests; 0 overrides, 0 calls through overrides',
      'lib/use.dart (1)',
      '  lib/use.dart:6  in start',
      'overridden in 0',
      'calls through overrides (0)',
    ]);
  }, timeout: _slow);

  test('a name with several declarations lists them and asks for --at', () async {
    final run = await codemap(root, ['uses', 'run']);
    expect(run.code, 2);
    expect(run.out, [
      'lib/runner.dart:3 method Runner.run',
      'lib/runner.dart:10 method FastRunner.run',
      'lib/runner.dart:15 method Logged.run',
      'lib/runner.dart:24 method Job.run',
    ]);
    expect(run.err, contains('--at path:line'));

    final picked = await codemap(root, ['uses', 'run', '--at', 'lib/runner.dart:24']);
    expect(picked.code, 0);
    expect(picked.out.first, 'method Job.run  lib/runner.dart:24');
  }, timeout: _slow);

  test('--no-tests and --tests-only filter where references are looked for', () async {
    final noTests = await codemap(root, ['uses', 'Runner', '--no-tests']);
    expect(noTests.out[1], '5 references in 2 files');
    expect(noTests.out.any((l) => l.contains('test/')), isFalse);
    final testsOnly = await codemap(root, ['uses', 'Runner', '--tests-only']);
    expect(testsOnly.out.skip(1), [
      '1 reference in 1 file',
      'test/use_test.dart (1)',
      '  test/use_test.dart:4  in main',
    ]);
  }, timeout: _slow);

  test('a constructor is found in calls, redirects, super calls and tear-offs', () async {
    final unnamed = await codemap(root, ['uses', 'Clock.new']);
    expect(unnamed.out, [
      'constructor Clock.new  lib/clock.dart:2',
      '3 references in 1 file, 0 in tests',
      'lib/clock.dart (3)',
      '  lib/clock.dart:4  in Clock.frozen',
      '  lib/clock.dart:11  in clocks  (x2)',
    ]);
    final named = await codemap(root, ['uses', 'Clock.frozen']);
    expect(named.out.skip(1), [
      '2 references in 1 file, 0 in tests',
      'lib/clock.dart (2)',
      '  lib/clock.dart:8  in Wall.new',
      '  lib/clock.dart:11  in clocks',
    ]);
  }, timeout: _slow);

  test('a field counts its reads, its writes and the initializing formal', () async {
    final run = await codemap(root, ['uses', 'Counter.value']);
    expect(run.out, [
      'field Counter.value  lib/counter.dart:4',
      '6 references in 1 file, 0 in tests; 0 overrides, 0 calls through overrides',
      'lib/counter.dart (6)',
      '  lib/counter.dart:2  in Counter.new',
      '  lib/counter.dart:7  in Counter.bump',
      '  lib/counter.dart:8  in Counter.bump',
      '  lib/counter.dart:9  in Counter.bump  (x2)',
      '  lib/counter.dart:13  in read',
      'overridden in 0',
      'calls through overrides (0)',
    ]);
  }, timeout: _slow);

  test('an override names what it overrides', () async {
    final run = await codemap(root, ['uses', 'FastRunner.run']);
    expect(run.out, [
      'method FastRunner.run  lib/runner.dart:10',
      'overrides Runner.run at lib/runner.dart:3',
      '1 reference in 1 file, 1 in tests; 0 overrides, 0 calls through overrides',
      'test/use_test.dart (1)',
      '  test/use_test.dart:6  in main',
      'overridden in 0',
      'calls through overrides (0)',
    ]);
  }, timeout: _slow);

  test('an unknown name is a usage error', () async {
    final run = await codemap(root, ['uses', 'Nobody']);
    expect(run.code, 2);
    expect(run.err, contains('find --like Nobody'));
  });
}

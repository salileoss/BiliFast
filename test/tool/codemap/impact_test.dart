import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'fixtures/fixture_workspace.dart';

void main() {
  late Directory root;

  setUpAll(() {
    root = writeWorkspace({
      'lib/core.dart': 'class Core {}\n',
      'lib/barrel.dart': "export 'core.dart';\n",
      'lib/feature.dart': "import 'package:fixture_app/barrel.dart';\n\nclass Feature extends Core {}\n",
      'lib/screen.dart': "import 'feature.dart';\n\nclass Screen {}\n",
      'lib/far.dart': "import 'screen.dart';\n",
      'lib/book.dart': "import 'core.dart';\n\npart 'chapter.dart';\n",
      'lib/chapter.dart': "part of 'book.dart';\n\nclass Chapter {}\n",
      'test/core_test.dart': 'void main() {}\n',
      'test/feature_test.dart': "import 'package:fixture_app/feature.dart';\n\nvoid main() {}\n",
      'test/screen_test.dart': "import 'package:fixture_app/screen.dart';\n\nvoid main() {}\n",
      'test/book_test.dart': "import 'package:fixture_app/book.dart';\n\nvoid main() {}\n",
      'lib/sub.dart': 'class Sub {}\n',
      'test/sub/a_test.dart': "import 'package:fixture_app/sub.dart';\n\nvoid main() {}\n",
      'test/sub/b_test.dart': "import 'package:fixture_app/sub.dart';\n\nvoid main() {}\n",
      'packages/kit/pubspec.yaml': 'name: kit\n',
      'packages/kit/lib/kit.dart': 'class Kit {}\n',
      'packages/kit/test/kit_test.dart': "import 'package:kit/kit.dart';\n\nvoid main() {}\n",
      'packages/kit/test/other_test.dart': 'void main() {}\n',
    });
  });

  tearDownAll(() => root.deleteSync(recursive: true));

  test('an export costs no hop, a part is its library, and tests are taken up to two hops away', () async {
    final run = await codemap(root, ['impact', 'lib/core.dart']);
    expect(run.code, 0);
    expect(run.out, [
      'direct importers (4):',
      '  lib/barrel.dart  exports',
      '  lib/book.dart',
      '  lib/chapter.dart  part',
      '  lib/feature.dart',
      'transitive: 9 files (6 lib, 3 in tests)',
      'tests to run (3):',
      '  (within 2 imports; 1 more test reaches it)',
      '  test/book_test.dart',
      '  test/core_test.dart',
      '  test/feature_test.dart',
      'fvm flutter test test/book_test.dart test/core_test.dart test/feature_test.dart',
    ]);
  });

  test('a part file reaches the importers of its library', () async {
    final run = await codemap(root, ['impact', 'lib/chapter.dart']);
    expect(run.out, [
      'direct importers (2):',
      '  lib/book.dart  part',
      '  test/book_test.dart',
      'transitive: 2 files (1 lib, 1 in tests)',
      'tests to run (1):',
      '  (within 2 imports)',
      '  test/book_test.dart',
      'fvm flutter test test/book_test.dart',
    ]);
  });

  test("a package's tests get their own command, run in the package", () async {
    final run = await codemap(root, ['impact', 'packages/kit/lib/kit.dart']);
    expect(
      run.out,
      containsAllInOrder(['  packages/kit/test/kit_test.dart', 'in packages/kit: fvm dart test test/kit_test.dart']),
    );
    expect(run.out.where((l) => l.startsWith('fvm flutter test')), isEmpty);
  });

  test('--hops widens the tests taken', () async {
    final run = await codemap(root, ['impact', 'lib/core.dart', '--hops', '3']);
    expect(run.out, containsAllInOrder(['tests to run (4):', '  (within 3 imports)', '  test/screen_test.dart']));
    expect((await codemap(root, ['impact', 'lib/core.dart', '--hops', 'x'])).code, 2);
  });

  test('a folder whose tests all run is named once', () async {
    final run = await codemap(root, ['impact', 'lib/sub.dart']);
    expect(run.out.last, 'fvm flutter test test/sub');
  });

  test('a file nothing imports has no dependents', () async {
    final run = await codemap(root, ['impact', 'lib/far.dart']);
    expect(run.out, [
      'direct importers (0):',
      '  none',
      'transitive: 0 files (0 lib, 0 in tests)',
      'tests to run (0):',
      '  (within 2 imports)',
      '  none',
    ]);
  });

  test('lists stop at --max', () async {
    final run = await codemap(root, ['impact', 'lib/core.dart', '--max', '1']);
    expect(run.out, containsAllInOrder(['direct importers (4):', '  lib/barrel.dart  exports', '+3 more']));
  });
}

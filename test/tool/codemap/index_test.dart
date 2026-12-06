import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/codemap/index.dart';
import 'fixtures/fixture_workspace.dart';

void main() {
  late Directory root;

  setUp(() {
    root = writeWorkspace({
      'lib/a.dart': 'class A {}\n',
      'lib/b.dart': "import 'a.dart';\n\nclass B extends A {}\n",
      'test/a_test.dart': 'void main() {}\n',
      'build/generated.dart': 'class Built {}\n',
    });
  });

  tearDown(() => root.deleteSync(recursive: true));

  CodeIndex open() => CodeIndex.open(Workspace(root.path));

  test('the first open parses every file in scope and stores the index', () {
    final index = open();
    expect(index.parsed, 3);
    expect(index.files.keys, ['lib/a.dart', 'lib/b.dart', 'test/a_test.dart']);
    expect(File('${root.path}/.dart_tool/codemap/index.json').existsSync(), isTrue);
  });

  test('an unchanged repo parses nothing again', () {
    open();
    expect(open().parsed, 0);
  });

  test('a changed file is parsed again and its new declarations show', () {
    open();
    File('${root.path}/lib/a.dart').writeAsStringSync('class A {}\n\nclass Added {}\n');
    final index = open();
    expect(index.parsed, 1);
    expect(index.files['lib/a.dart']!.decls.map((d) => d.name), ['A', 'Added']);
    expect(index.files['lib/a.dart']!.lines, 3);
  });

  test('a new file is added and a deleted one dropped', () {
    open();
    File('${root.path}/lib/b.dart').deleteSync();
    File('${root.path}/lib/c.dart').writeAsStringSync('class C {}\n');
    final index = open();
    expect(index.parsed, 1);
    expect(index.files.keys, ['lib/a.dart', 'lib/c.dart', 'test/a_test.dart']);
  });

  test('identifiers come from code only, not comments or string text', () {
    File('${root.path}/lib/a.dart').writeAsStringSync('''
// Hidden in a comment.
class A {
  final s = 'Quoted inside a string \$shown';
}
''');
    final file = open().files['lib/a.dart']!;
    expect(file.mentions('A'), isTrue);
    expect(file.mentions('shown'), isTrue);
    expect(file.mentions('Hidden'), isFalse);
    expect(file.mentions('Quoted'), isFalse);
  });

  test('directives resolve relative and package URIs to repo paths', () {
    File('${root.path}/test/a_test.dart').writeAsStringSync("import 'package:fixture_app/b.dart';\n");
    final links = open().links();
    expect(links['lib/b.dart'], [(kind: 'i', target: 'lib/a.dart')]);
    expect(links['test/a_test.dart'], [(kind: 'i', target: 'lib/b.dart')]);
  });
}

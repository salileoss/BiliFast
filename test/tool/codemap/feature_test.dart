import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/codemap/feature.dart';
import 'fixtures/fixture_workspace.dart';

void main() {
  late Directory root;

  setUpAll(() {
    root = writeWorkspace({
      'lib/video/story/story_feed.dart': 'class StoryFeed {}\n\nclass _Hidden {}\n\nmixin StoryMixin {}\n',
      'lib/video/story/fake_story.dart': 'class FakeStory {}\n',
      'lib/video/other.dart': 'class Other {}\n',
      'test/video/story/story_feed_test.dart': 'void main() {}\n',
      'test/video/story/fake_helper.dart': 'class FakeHelper {}\n',
      '.claude/rules/video.md': '---\npaths:\n  - "lib/video/**"\n---\nRead me first.\n',
      '.claude/rules/home.md': '---\npaths: ["lib/home/**", "test/home/**"]\n---\n',
      '.claude/rules/tests.md': '---\npaths: test/video/**\n---\n',
    });
  });

  tearDownAll(() => root.deleteSync(recursive: true));

  test('an area lists its files with public types, its fakes, its tests and the rules that cover it', () async {
    final run = await codemap(root, ['feature', 'lib/video/story']);
    expect(run.code, 0);
    expect(run.out, [
      'lib/video/story: 2 files, 6 lines',
      '  lib/video/story/fake_story.dart (1): FakeStory',
      '  lib/video/story/story_feed.dart (5): StoryFeed, StoryMixin',
      'fakes:',
      '  lib/video/story/fake_story.dart',
      '  test/video/story/fake_helper.dart',
      'tests: test/video/story (1 file)',
      'rules:',
      '  .claude/rules/tests.md',
      '  .claude/rules/video.md',
    ]);
  });

  test('a glob names an area too', () async {
    final run = await codemap(root, ['feature', 'lib/video/**']);
    expect(run.out.first, 'lib/video/**: 3 files, 7 lines');
    expect(run.out, contains('tests: test/video (1 file)'));
  });

  test('rule front matter lists paths inline or one per line', () {
    expect(rulePaths('---\npaths:\n  - "lib/a/**"\n  - lib/b/*.dart\n---\n'), ['lib/a/**', 'lib/b/*.dart']);
    expect(rulePaths("---\npaths: ['lib/a/**', \"test/a/**\"]\n---\n"), ['lib/a/**', 'test/a/**']);
    expect(rulePaths('---\npaths: lib/**\n---\n'), ['lib/**']);
    expect(rulePaths('No front matter.\n'), isEmpty);
  });

  test('without a rules folder there are no rules', () {
    expect(matchingRules('${root.path}/nowhere', ['lib/video/other.dart']), isEmpty);
  });
}

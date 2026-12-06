import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/sideload/github_release_feed.dart';
import 'package:bilifast/sideload/sideload_links.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

String answer({
  Object? tag = 'v1.3.0-8',
  Object? page = 'https://github.com/KaiC5504/BiliFast/releases/tag/v1.3.0-8',
}) => jsonEncode({'tag_name': tag, 'html_url': page, 'name': 'BiliFast 1.3.0 (8)', 'draft': false});

void main() {
  late MemorySink logs;
  late Logger logger;
  late List<http.Request> sent;

  setUp(() {
    logs = MemorySink();
    logger = Logger(session: 'test')..add(logs);
    sent = [];
  });

  GitHubReleaseFeed feed(Future<http.Response> Function(http.Request request) handler, {Duration? timeout}) =>
      GitHubReleaseFeed(
        MockClient((request) {
          sent.add(request);
          return handler(request);
        }),
        logger: logger,
        timeout: timeout ?? const Duration(seconds: 10),
      );

  List<String> reasons() => [for (final event in logs.events) '${event.f['reason']?.toJson()}'];

  test('one GET of the latest release, as GitHub asks for it, read into version, build and page', () async {
    final release = await feed((_) async => http.Response(answer(), 200)).latest();
    expect(release?.version, '1.3.0');
    expect(release?.build, 8);
    expect(release?.page, Uri.parse('https://github.com/KaiC5504/BiliFast/releases/tag/v1.3.0-8'));
    final request = sent.single;
    expect(request.method, 'GET');
    expect(request.url, Uri.parse(latestReleaseApi));
    expect(request.headers['Accept'], 'application/vnd.github+json');
    expect(request.headers['User-Agent'], 'BiliFast');
    expect(logs.events, isEmpty);
  });

  test('a status other than 200 is nothing, logged by its code', () async {
    expect(await feed((_) async => http.Response('{"message": "API rate limit exceeded"}', 403)).latest(), isNull);
    expect(reasons(), ['status 403']);
  });

  test('an answer that is not JSON, or not shaped as a release of ours, is nothing', () async {
    expect(await feed((_) async => http.Response('<html>', 200)).latest(), isNull);
    expect(await feed((_) async => http.Response('[]', 200)).latest(), isNull);
    expect(await feed((_) async => http.Response(answer(tag: 'nightly'), 200)).latest(), isNull);
    expect(await feed((_) async => http.Response(answer(tag: 'v1.3.0'), 200)).latest(), isNull);
    expect(await feed((_) async => http.Response(answer(tag: 8), 200)).latest(), isNull);
    expect(await feed((_) async => http.Response(answer(page: null), 200)).latest(), isNull);
    expect(await feed((_) async => http.Response(answer(page: 'https://example.com/v1.3.0-8'), 200)).latest(), isNull);
    expect(await feed((_) async => http.Response(answer(page: 'http://github.com/x'), 200)).latest(), isNull);
    expect(reasons(), ['not json', for (var i = 0; i < 7; i++) 'unexpected shape']);
  });

  test('no answer in time is nothing', () async {
    final never = Completer<http.Response>();
    final release = await feed((_) => never.future, timeout: const Duration(milliseconds: 10)).latest();
    expect(release, isNull);
    expect(reasons(), ['timeout']);
  });

  test("a failed connection is nothing, logged by its type and never its text, which carries the address", () async {
    final release = await feed((request) => throw const SocketException('failed', osError: OSError('refused')))
        .latest();
    expect(release, isNull);
    expect(reasons(), ['SocketException']);
    expect(logs.events.single.encode(), isNot(contains('refused')));
  });

  test('parseRelease takes a longer version and keeps it as written', () {
    final release = GitHubReleaseFeed.parseRelease({
      'tag_name': 'v1.10.0.2-12',
      'html_url': 'https://github.com/KaiC5504/BiliFast/releases/tag/v1.10.0.2-12',
    });
    expect((release?.version, release?.build), ('1.10.0.2', 12));
  });

  group('the notes', () {
    List<String>? notes(Object? body) => GitHubReleaseFeed.parseRelease({
      'tag_name': 'v1.5.0-5',
      'html_url': 'https://github.com/KaiC5504/BiliFast/releases/tag/v1.5.0-5',
      'body': body,
    })?.notes;

    test("today's page: the - lines alone, without the 感谢 line or the README's", () {
      const body =
          '## 更新内容\n'
          '\n'
          '- 收藏夹、稍后再看可以连续播放：正序、倒序、随机\n'
          '- 点一下进度条就能跳转\n'
          '\n'
          '感谢 @someone 的反馈（#5 #7）和 @other 的贡献（#15）\n'
          '\n'
          '安装方法见 [README](https://github.com/KaiC5504/BiliFast#-%E5%AE%89%E8%A3%85)\n';
      expect(notes(body), ['收藏夹、稍后再看可以连续播放：正序、倒序、随机', '点一下进度条就能跳转']);
    });

    test('an older page: the - lines, not 安装 or its paragraphs', () {
      const body =
          '## 更新内容\n'
          '\n'
          '- 新增 深色模式\n'
          '- 关注 显示新动态数量\n'
          '\n'
          '## 安装\n'
          '\n'
          '在 SideStore、AltStore 或 Feather 里添加源。\n'
          '\n'
          '也可以下载 IPA 自己签名安装。\n';
      expect(notes(body), ['新增 深色模式', '关注 显示新动态数量']);
    });

    test('a page without - lines has none, and the release still counts', () {
      final release = GitHubReleaseFeed.parseRelease({
        'tag_name': 'v1.5.0-5',
        'html_url': 'https://github.com/KaiC5504/BiliFast/releases/tag/v1.5.0-5',
        'body': '## 更新内容\n\n* 星号不算\n-没有空格\n-\n- \n1. 编号不算\n',
      });
      expect(release?.build, 5);
      expect(release?.notes, isEmpty);
    });

    test('Windows line ends and stray spaces are stripped', () {
      expect(notes('## 更新内容\r\n\r\n  -   点一下进度条就能跳转  \r\n- 修复误触\r\n'), ['点一下进度条就能跳转', '修复误触']);
    });

    test('at most six, the first six in order', () {
      expect(notes([for (var i = 1; i <= 9; i++) '- 第$i条'].join('\n')), [for (var i = 1; i <= 6; i++) '第$i条']);
    });

    test('a line past 60 characters is cut to 60 with …, and never through a surrogate pair', () {
      final long = '长' * 70;
      expect(notes('- $long\n- ${'长' * 60}'), ['${'长' * 59}…', '长' * 60]);
      final cut = notes('- ${'😀' * 61}')!.single;
      expect(cut.runes.length, 60);
      expect(cut, '${'😀' * 59}…');
    });

    test('a body absent or not a string has none, and the release still counts', () {
      for (final body in [
        null,
        42,
        ['- 不是字符串'],
        {'- a': 1},
      ]) {
        final release = GitHubReleaseFeed.parseRelease({
          'tag_name': 'v1.5.0-5',
          'html_url': 'https://github.com/KaiC5504/BiliFast/releases/tag/v1.5.0-5',
          'body': ?body,
        });
        expect(release?.build, 5, reason: '$body');
        expect(release?.notes, isEmpty, reason: '$body');
      }
    });

    test('read from the one call the check already makes', () async {
      final release = await feed(
        (_) async => http.Response(
          jsonEncode({
            'tag_name': 'v1.5.0-5',
            'html_url': 'https://github.com/KaiC5504/BiliFast/releases/tag/v1.5.0-5',
            'body': '## 更新内容\n\n- 点一下进度条就能跳转\n',
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      ).latest();
      expect(release?.notes, ['点一下进度条就能跳转']);
      expect(sent, hasLength(1));
    });
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:bili_core/api.dart';
import 'package:test/test.dart';

import 'fake_http.dart';
import 'fixtures.dart';

const navPath = '/x/web-interface/nav';
const reactionPath = '/x/polymer/web-dynamic/v1/detail/reaction';

/// A made-up answer in the live answer's shape.
String fixture() => File('test/fixtures/dynamic/reactions.json').readAsStringSync();

DynamicReactionPage decodedFixture() =>
    DynamicDecode.reactions((jsonDecode(fixture()) as Map<String, Object?>)['data']);

const lastPage =
    '{"code":0,"message":"0","ttl":1,"data":{"has_more":false,"items":[{"action":"转发了","attend":0,'
    '"desc":"","face":"","mid":20001104,"name":"测试最后一位"}],"offset":"","total":41}}';

void main() {
  group('the decoder', () {
    test('reads a mid sent as a string of digits or as a number', () {
      final [first, second, ...] = decodedFixture().items;
      expect(first.mid, 20001101);
      expect(first.name, '测试点赞一');
      expect(first.face, 'https://i0.hdslb.com/bfs/face/fake-reaction-20001101.jpg');
      expect(second.mid, 20001102);
    });

    test('reads 赞了 as a like and 转发了 as a forward, with attend and desc', () {
      final items = decodedFixture().items;
      expect(
        [for (final row in items) (row.mid, row.kind, row.attend, row.desc)],
        [
          (20001101, DynamicReactionKind.like, 2, ''),
          (20001102, DynamicReactionKind.forward, 1, '测试描述'),
          (20001102, DynamicReactionKind.like, 0, ''),
        ],
      );
    });

    test('skips a row with another action and a row without a mid, and counts them', () {
      final page = decodedFixture();
      final names = [for (final row in page.items) row.name];
      expect(names, isNot(contains('测试其他动作')));
      expect(names, isNot(contains('测试没有编号')));
      expect(page.skipped, 2);
    });

    test('a page whose rows all decode skips none', () {
      final page = DynamicDecode.reactions((jsonDecode(lastPage) as Map<String, Object?>)['data']);
      expect(page.skipped, 0);
    });

    test('one person who liked and forwarded keeps two rows with different keys', () {
      final rows = decodedFixture().items.where((row) => row.mid == 20001102).toList();
      expect(rows, hasLength(2));
      expect(rows.map((row) => row.key).toSet(), hasLength(2));
    });

    test('keeps the offset as the string it came as, has_more and the total', () {
      final page = decodedFixture();
      expect(page.offset, '{"page":2,"like":20001102,"repost":-1}');
      expect(page.hasMore, isTrue);
      expect(page.total, 41);
    });

    test('the last page has an empty offset and no more', () {
      final page = DynamicDecode.reactions((jsonDecode(lastPage) as Map<String, Object?>)['data']);
      expect(page.offset, isEmpty);
      expect(page.hasMore, isFalse);
      expect(page.items.single.kind, DynamicReactionKind.forward);
    });

    test('an answer without rows, as a logged-out ask gets, is an empty last page', () {
      final page = DynamicDecode.reactions({'has_more': false, 'items': null, 'offset': '', 'total': 0});
      expect(page.items, isEmpty);
      expect(page.hasMore, isFalse);
    });
  });

  group('the call', () {
    late FakeHTTP http;
    late BiliClient client;

    setUp(() {
      http = FakeHTTP();
      http.routes[navPath] = (200, Fixtures.navLoggedIn);
      client = makeTestClient(http, cookies: {'SESSDATA': 'MADE-UP-SESSION', 'buvid3': 'b3', 'buvid4': 'b4'});
    });

    test('asks detail/reaction unsigned with the web login, the offset only after the first page', () async {
      http.routes[reactionPath] = (200, fixture());
      final first = await client.dynamicReactions('1100000000000000301');
      expect(first.items, hasLength(3));
      http.routes[reactionPath] = (200, lastPage);
      final last = await client.dynamicReactions('1100000000000000301', offset: first.offset);
      expect(last.hasMore, isFalse);

      final [firstAsk, nextAsk] = http.requestsTo(reactionPath);
      expect(firstAsk.method, 'GET');
      expect(firstAsk.url.host, 'api.bilibili.com');
      expect(http.query(firstAsk), {'id': '1100000000000000301', 'web_location': '333.1369'});
      expect(firstAsk.headers['Cookie'], contains('SESSDATA=MADE-UP-SESSION'));
      expect(http.query(nextAsk), {
        'id': '1100000000000000301',
        'offset': '{"page":2,"like":20001102,"repost":-1}',
        'web_location': '333.1369',
      });
    });

    test('an empty offset is left out like none', () async {
      http.routes[reactionPath] = (200, lastPage);
      await client.dynamicReactions('1100000000000000301', offset: '');
      expect(http.query(http.requestsTo(reactionPath).single).containsKey('offset'), isFalse);
    });

    test('a refusal throws its code', () async {
      http.routes[reactionPath] = (200, '{"code":4101131,"message":"内容不存在","ttl":1}');
      await expectLater(
        client.dynamicReactions('1100000000000000301'),
        throwsA(const BiliError.api(code: 4101131, message: '内容不存在')),
      );
    });
  });
}

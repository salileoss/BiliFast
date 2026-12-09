import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bilifast/dynamic/fake_dynamic_api.dart';
import 'package:flutter_test/flutter_test.dart';

List<DynamicReaction> rows(int count) => [
  for (var i = 0; i < count; i++)
    DynamicReaction(
      mid: 500 + i,
      name: '演示网友$i',
      face: '',
      kind: i.isOdd ? DynamicReactionKind.forward : DynamicReactionKind.like,
    ),
];

List<int> mids(DynamicReactionPage page) => [for (final row in page.items) row.mid];

void main() {
  test('pages a post by pageSize with an offset in Bilibili form, sent back as given', () async {
    final api = FakeDynamicApi(postReactions: {'9001': rows(5)}, pageSize: 2);
    final first = await api.reactions('9001');
    expect(mids(first), [500, 501]);
    expect(first.offset, '{"page":2}');
    expect(first.hasMore, isTrue);
    expect(first.total, 5);
    final second = await api.reactions('9001', offset: first.offset);
    expect(mids(second), [502, 503]);
    final last = await api.reactions('9001', offset: second.offset);
    expect(mids(last), [504]);
    expect(last.offset, isEmpty);
    expect(last.hasMore, isFalse);
    expect(api.calls, [
      'reactions 9001 offset=',
      'reactions 9001 offset={"page":2}',
      'reactions 9001 offset={"page":3}',
    ]);
  });

  test('a post without reactions answers an empty last page', () async {
    final page = await FakeDynamicApi(postReactions: {'9001': rows(5)}).reactions('9005');
    expect(page.items, isEmpty);
    expect(page.hasMore, isFalse);
    expect(page.total, 0);
  });

  test('logged out, a post with reactions answers an empty last page, as Bilibili does', () async {
    final api = FakeDynamicApi(postReactions: {'9001': rows(5)}, pageSize: 2)..loggedIn = false;
    final page = await api.reactions('9001');
    expect(page.items, isEmpty);
    expect(page.hasMore, isFalse);
    expect(page.offset, isEmpty);
    expect(api.calls, ['reactions 9001 offset=']);
  });

  test('skippedReactions is reported on every page', () async {
    final api = FakeDynamicApi(postReactions: {'9001': rows(5)}, pageSize: 2)..skippedReactions = 2;
    final first = await api.reactions('9001');
    expect(first.skipped, 2);
    expect((await api.reactions('9001', offset: first.offset)).skipped, 2);
  });

  test('a failure throws, and the ask is still counted', () async {
    final api = FakeDynamicApi(postReactions: {'9001': rows(5)})
      ..failures['reactions'] = const BiliError.api(code: -352, message: '风控校验失败');
    await expectLater(api.reactions('9001'), throwsA(isA<BiliError>()));
    expect(api.calls, ['reactions 9001 offset=']);
  });

  test('a hold keeps the page back until it is let go', () async {
    final hold = Completer<void>();
    final api = FakeDynamicApi(postReactions: {'9001': rows(5)})..holds['reactions'] = hold;
    DynamicReactionPage? page;
    unawaited(api.reactions('9001').then((answer) => page = answer));
    await pumpEventQueue();
    expect(page, isNull);
    hold.complete();
    await pumpEventQueue();
    expect(page?.items, hasLength(5));
  });

  test('repeatedReactions starts a later page on rows already given, and the list still ends', () async {
    final api = FakeDynamicApi(postReactions: {'9001': rows(5)}, pageSize: 2)..repeatedReactions = 1;
    final first = await api.reactions('9001');
    expect(mids(first), [500, 501]);
    final second = await api.reactions('9001', offset: first.offset);
    expect(mids(second), [501, 502, 503]);
    final last = await api.reactions('9001', offset: second.offset);
    expect(mids(last), [503, 504]);
    expect(last.hasMore, isFalse);
  });

  group('the demo', () {
    test('the first post has both kinds over more than one page, one person in two rows', () async {
      final api = FakeDynamicApi.demo();
      final all = <DynamicReaction>[];
      String? offset;
      var pages = 0;
      do {
        final page = await api.reactions('9001', offset: offset);
        all.addAll(page.items);
        offset = page.offset;
        pages++;
      } while (offset.isNotEmpty);
      expect(pages, greaterThan(1));
      expect(all.map((row) => row.kind).toSet(), DynamicReactionKind.values.toSet());
      expect(all.map((row) => row.key).toSet(), hasLength(all.length));
      expect(all.map((row) => row.mid).toSet().length, lessThan(all.length));
      expect(all.every((row) => row.face.isEmpty), isTrue);
    });

    test('the text-only post has none', () async {
      expect((await FakeDynamicApi.demo().reactions('9005')).items, isEmpty);
    });
  });
}

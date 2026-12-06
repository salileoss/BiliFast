import 'package:bili_core/api.dart';
import 'package:bilifast/watch_later/fake_watch_later_api.dart';
import 'package:bilifast/watch_later/watch_later_model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test("the demo's first three rows are real videos with no part named, so 播放全部 plays on the PC", () {
    final rows = FakeWatchLaterApi.demo().items;
    expect(
      [for (final item in rows.take(4)) (item.bvid, item.cid)],
      [('BV17x411w7KC', 0), ('BV13as367Ebh', 0), ('BV1bXsh6vE1m', 0), ('BV1later0004', 140000004)],
    );
    for (final item in rows.take(3)) {
      expect(bvidOf(item.aid), item.bvid, reason: 'aid and BV id name the same video');
      expect(WatchLaterModel.route(item).cid, isNull, reason: 'the page plays the part Bilibili picks');
    }
    expect(rows[1].title, '稍后再看演示视频 2', reason: 'titles stay made up');
  });

  test('the made-up gone video is still the last one', () {
    final api = FakeWatchLaterApi.demo();
    expect(api.items, hasLength(23));
    expect(api.invalid, {api.items.last.aid});
    expect(api.items.last.bvid, 'BV1later0023');
  });
}

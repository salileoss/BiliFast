import 'package:bili_core/api.dart';
import 'package:bilifast/favourites/fake_favourites_api.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test("the demo folder's first five rows are real videos, so a queue started there plays on the PC", () async {
    final api = FakeFavouritesApi.demo();
    final page = await api.folderVideos(folderId: 102, page: 1);
    expect(
      [for (final video in page.videos.take(6)) video.bvid],
      ['BV17x411w7KC', 'BV13as367Ebh', 'BV1bXsh6vE1m', 'BV1bmpt6WEom', 'BV1jt421t7XH', bvidOf(9005)],
    );
    for (final video in page.videos.take(6)) {
      expect(bvidOf(video.aid), video.bvid, reason: 'aid and BV id name the same video');
      expect(video.title, startsWith('演示收藏'), reason: 'titles stay made up');
      expect(video.cover, isEmpty, reason: 'nothing is fetched');
    }
  });

  test('the other demo folders keep made-up videos', () {
    final api = FakeFavouritesApi.demo();
    final real = {for (final open in FakeFavouritesApi.demoOpens) open.bvid};
    expect(api.videosIn(102).skip(5).where((video) => real.contains(video.bvid)), isEmpty);
    expect([for (final video in api.videosIn(104)) video.aid], [9060, 9061, 9062]);
    expect(api.videosIn(103).last.bvid, 'BV13as367Ebh', reason: 'it shares the private folder\'s second row');
  });
}

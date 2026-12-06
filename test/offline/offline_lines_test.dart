import 'package:bilifast/offline/fake_offline_library.dart';
import 'package:bilifast/offline/offline_models.dart';
import 'package:bilifast/offline/page/offline_playback.dart';
import 'package:bilifast/offline/pages/offline_shelf.dart';
import 'package:flutter_test/flutter_test.dart';

const _folder = OfflineFavFolder(id: 7, title: '默认收藏夹');

OfflineCollection _episode(int? index) => OfflineCollection(id: 7, title: '测试合集', index: index);

OfflineItem _part(
  int cid, {
  OfflineState state = OfflineState.done,
  String bvid = '',
  int page = 1,
  String? partTitle,
  OfflineCollection? collection,
  OfflineFavFolder? favFolder,
  int minute = 0,
}) => OfflineItem(
  request: OfflineRequest(
    bvid: bvid.isEmpty ? 'BV1part$cid' : bvid,
    aid: cid,
    cid: cid,
    title: '视频$cid',
    duration: 120,
    cover: '',
    ownerMid: cid,
    ownerName: '测试UP',
    page: page,
    partTitle: partTitle,
    collection: collection,
    favFolder: favFolder,
  ),
  state: state,
  addedAt: DateTime(2026, 10, 30, 17, minute),
);

List<int> _cids(List<OfflineItem> items) => [for (final item in items) item.cid];

/// 离线缓存's lines (155): a 收藏夹's auto-cached parts, a 合集's, a video's, and what an offline page plays on within
/// one.
void main() {
  group('the shelf', () {
    test("a 收藏夹's parts are one line in the order they were queued, those in a 合集 too; its key isn't the 合集's", () {
      final library = FakeOfflineLibrary(
        items: [
          _part(1, favFolder: _folder, collection: _episode(5), minute: 2),
          _part(2, favFolder: _folder, minute: 1),
          _part(3, collection: _episode(0), minute: 3),
          _part(4, favFolder: const OfflineFavFolder(id: 8, title: '稍后看'), minute: 4),
          _part(5, favFolder: _folder, state: OfflineState.downloading, minute: 5),
        ],
      );
      final shelf = OfflineShelf.of(library);
      expect(shelf.done.map((entry) => entry.key), ['f8', 'c7', 'f7']);
      final folder = shelf.done[2] as GroupEntry;
      expect(folder.group, const ShelfGroup.favourite(7));
      expect(folder.title, '默认收藏夹');
      expect(folder.cids, [2, 1]);
      final season = shelf.done[1] as GroupEntry;
      expect(season.cids, [3], reason: 'the folder holds its part that is also in the 合集');
      final lone = shelf.done[0] as GroupEntry;
      expect(lone.cids, [4], reason: 'a folder is a line even with one part, as a 合集 is');
      expect(const ShelfGroup.favourite(7), isNot(const ShelfGroup.collection(7)));
      expect(const ShelfGroup.favourite(7).key, isNot(const ShelfGroup.collection(7).key));
    });

    test('a 合集 lists its parts by episode when each kept its place, else as they were cached', () {
      final placed = [
        _part(4, collection: _episode(3), minute: 0),
        _part(3, collection: _episode(2), minute: 1),
        _part(1, collection: _episode(0), minute: 2),
      ];
      expect(_cids(groupParts(placed, const ShelfGroup.collection(7))), [1, 3, 4]);

      final mixed = [...placed, _part(2, collection: _episode(null), minute: 3)];
      expect(_cids(groupParts(mixed, const ShelfGroup.collection(7))), [4, 3, 1, 2]);
    });

    test("a multi-part video in a 合集 keeps its parts together at the episode's place, by part", () {
      final parts = [
        _part(5, bvid: 'BV1multi', page: 2, collection: _episode(1), minute: 0),
        _part(6, collection: _episode(2), minute: 1),
        _part(4, bvid: 'BV1multi', page: 1, collection: _episode(1), minute: 2),
        _part(3, collection: _episode(0), minute: 3),
      ];
      expect(_cids(groupParts(parts, const ShelfGroup.collection(7))), [3, 4, 5, 6]);
    });

    test('shelfGroupOf names the line every finished part shows under, null for one on its own', () {
      final library = FakeOfflineLibrary(
        items: [
          _part(1, favFolder: _folder, collection: _episode(1)),
          _part(2, collection: _episode(0), minute: 1),
          _part(3, bvid: 'BV1multi', page: 1, minute: 2),
          _part(4, bvid: 'BV1multi', page: 2, minute: 3),
          _part(5, bvid: 'BV1half', page: 1, minute: 4),
          _part(6, bvid: 'BV1half', page: 2, state: OfflineState.waiting, minute: 5),
          _part(7, minute: 6),
        ],
      );
      for (final entry in OfflineShelf.of(library).done) {
        for (final cid in entry.cids) {
          expect(shelfGroupOf(library, cid), entry is GroupEntry ? entry.group : null, reason: 'part $cid');
        }
      }
      expect(shelfGroupOf(library, 1), const ShelfGroup.favourite(7));
      expect(shelfGroupOf(library, 3), const ShelfGroup.video('BV1multi'));
      expect(shelfGroupOf(library, 5), isNull, reason: 'its other part is unfinished');
      expect(shelfGroupOf(library, 6), isNull);
      expect(shelfGroupOf(library, 7), isNull);
      expect(shelfGroupOf(library, 99), isNull);
    });
  });

  group("an offline page's playlist", () {
    test('a part on its own lists only itself', () {
      final library = FakeOfflineLibrary(
        items: [
          _part(1),
          _part(2, collection: _episode(0), minute: 1),
        ],
      );
      final playlist = OfflinePlaylist(library, cid: 1);
      addTearDown(playlist.dispose);
      expect(playlist.episodes.map((episode) => episode.cid), [1]);
    });

    test('follows its line as parts of it finish or go, keeping it when the opened part is deleted', () async {
      final library = FakeOfflineLibrary(
        items: [
          _part(3, collection: _episode(2)),
          _part(1, collection: _episode(0), minute: 1),
          _part(2, collection: _episode(1), state: OfflineState.downloading, minute: 2),
          _part(9, minute: 3),
        ],
      );
      final playlist = OfflinePlaylist(library, cid: 3);
      addTearDown(playlist.dispose);
      var told = 0;
      playlist.addListener(() => told++);
      expect(playlist.episodes.map((episode) => episode.cid), [1, 3]);

      library.put(library.item(2)!.copyWith(bytes: 100));
      expect(told, 0, reason: "a download's progress changes nothing");

      library.put(library.item(2)!.copyWith(state: OfflineState.done));
      expect(playlist.episodes.map((episode) => episode.cid), [1, 2, 3]);
      expect(told, 1);

      await library.delete([3]);
      expect(playlist.episodes.map((episode) => episode.cid), [1, 2], reason: 'the line stays');
      library.put(_part(4, collection: _episode(3), minute: 4));
      expect(playlist.episodes.map((episode) => episode.cid), [1, 2, 4]);
    });

    test("a video's lone part becomes its parts' line once another part finishes", () {
      final library = FakeOfflineLibrary(
        items: [
          _part(2, bvid: 'BV1multi', page: 2),
          _part(1, bvid: 'BV1multi', page: 1, state: OfflineState.downloading, minute: 1),
        ],
      );
      final playlist = OfflinePlaylist(library, cid: 2);
      addTearDown(playlist.dispose);
      expect(playlist.episodes.map((episode) => episode.cid), [2]);
      library.put(library.item(1)!.copyWith(state: OfflineState.done));
      expect(playlist.episodes.map((episode) => episode.cid), [1, 2]);
    });

    test("the demo's lines: its 合集 by episode, its 收藏夹 as queued, its single video alone", () {
      final library = FakeOfflineLibrary.demo();
      List<int> line(int cid) {
        final playlist = OfflinePlaylist(library, cid: cid);
        addTearDown(playlist.dispose);
        return [for (final episode in playlist.episodes) episode.cid];
      }

      expect(line(7001), [7002, 7001], reason: 'cached out of order');
      expect(line(7005), [7005, 7006], reason: 'the folder wins over the 合集 7006 is in');
      expect(line(7003), [7003]);
    });

    test("names a multi-part video's parts by their own names in a 收藏夹 or a 合集, any other part by its video", () {
      final library = FakeOfflineLibrary(
        items: [
          _part(1, bvid: 'BV1multi', page: 1, partTitle: '开头', favFolder: _folder),
          _part(2, bvid: 'BV1multi', page: 2, partTitle: '', favFolder: _folder, minute: 1),
          _part(3, favFolder: _folder, minute: 2),
          _part(4, bvid: 'BV1season', page: 3, partTitle: '结尾', collection: _episode(0), minute: 3),
          _part(5, collection: _episode(1), minute: 4),
        ],
      );
      List<String> titles(int cid) {
        final playlist = OfflinePlaylist(library, cid: cid);
        addTearDown(playlist.dispose);
        return [for (final episode in playlist.episodes) episode.title];
      }

      expect(titles(3), ['开头', 'P2', '视频3'], reason: 'a part with an empty name goes by its number');
      expect(titles(5), ['结尾', '视频5']);
      expect(
        partName(_part(6, bvid: 'BV1old', page: 3).request, const ShelfGroup.video('BV1old')),
        'P3',
        reason: "a video's line names a part cached without its name by its number",
      );
    });
  });
}

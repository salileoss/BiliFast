import 'package:bili_core/api.dart' show FavVideo, WatchLaterFilter, WatchLaterItem;

import '../../favourites/favourites_api.dart';
import '../../watch_later/watch_later_api.dart';
import 'play_queue.dart';

/// A 收藏夹 as a queue (296). [loaded] is what its page already lists, pages 1 to [loadedPages] of the folder's
/// videos at [pageSize] a page (the page's own size, so the next page asked is the one after them); the rest come
/// from [api] as the sheet is scrolled, the first of them a gap from now while the
/// page's own last one is that fresh ([cooling]).
PlayQueue folderQueue({
  required FavouritesApi api,
  required int folderId,
  required String title,
  required int total,
  required List<QueueItem> loaded,
  required bool hasMore,
  required String playing,
  String? creator,
  int loadedPages = 1,
  int pageSize = 20,
  bool cooling = false,
}) => PlayQueue(
  kind: QueueKind.folder,
  cooling: cooling,
  title: title,
  creator: creator,
  total: total,
  items: loaded,
  hasMore: hasMore,
  loadedPages: loadedPages,
  playing: playing,
  loader: (page) async {
    final answer = await api.folderVideos(folderId: folderId, page: page, pageSize: pageSize);
    return (
      items: [
        for (final video in answer.videos)
          if (!video.invalid) queueItemOfFav(video),
      ],
      // A page with no videos at all ends the list, whatever has_more says.
      hasMore: answer.hasMore && answer.videos.isNotEmpty,
    );
  },
);

/// 稍后再看 as a queue (304): the rows its page shows, under its chip ([filter]) and sort, then the pages after them,
/// pages 1 to [loadedPages] being the ones already shown.
PlayQueue watchLaterQueue({
  required WatchLaterApi api,
  required WatchLaterFilter filter,
  required bool oldestFirst,
  required List<QueueItem> items,
  required int total,
  required bool hasMore,
  required int loadedPages,
  required String playing,
}) => PlayQueue(
  kind: QueueKind.watchLater,
  title: '稍后再看',
  total: total,
  items: items,
  hasMore: hasMore,
  loadedPages: loadedPages,
  playing: playing,
  loader: (page) async {
    final answer = await api.list(filter: filter, oldestFirst: oldestFirst, page: page);
    return (items: [for (final item in answer.items) queueItemOfWatchLater(item)], hasMore: answer.hasMore);
  },
);

QueueItem queueItemOfFav(FavVideo video) => QueueItem(
  bvid: video.bvid,
  title: video.title,
  cover: video.cover,
  ownerName: video.ownerName,
  duration: video.duration > 0 ? video.duration : null,
  views: video.play,
  danmaku: video.danmaku,
);

QueueItem queueItemOfWatchLater(WatchLaterItem item) => QueueItem(
  bvid: item.bvid,
  title: item.title,
  cid: item.cid > 0 ? item.cid : null,
  cover: item.cover,
  ownerName: item.ownerName,
  duration: item.duration > 0 ? item.duration : null,
  views: item.play,
  danmaku: item.danmaku,
  progress: item.progress,
);

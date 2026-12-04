import 'package:bili_core/api.dart' show VideoDetail;

import '../offline_models.dart';
import '../sheet/download_entries.dart';

/// Every part of [detail] as 离线缓存 queues it, under [folder] when there is one, each built as the 缓存 sheet builds a
/// part, with the 合集 the video sits in and its place there. Empty for a page the video page can't show (a 番剧's
/// redirect).
List<OfflineRequest> favouriteParts(VideoDetail detail, OfflineFavFolder? folder) {
  if (detail.redirectURL != null) return const [];
  final season = detail.season;
  OfflineCollection? collection;
  if (season != null) {
    final index = seasonPlace(season, detail.bvid);
    collection = OfflineCollection(id: season.id, title: season.title, index: index < 0 ? null : index);
  }
  final inParts = detail.pages.length > 1;
  return [
    for (final page in detail.pages)
      if (page.cid != 0)
        partRequest(
          bvid: detail.bvid,
          aid: detail.aid,
          title: detail.title,
          cover: detail.cover,
          owner: detail.owner,
          page: page,
          inParts: inParts,
          collection: collection,
          favFolder: folder,
          autoCached: true,
        ),
  ];
}

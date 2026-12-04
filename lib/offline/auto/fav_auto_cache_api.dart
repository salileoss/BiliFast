import 'package:bili_core/api.dart';

import '../../favourites/favourites_api.dart';
import '../../video/page_api.dart';

/// The calls 收藏后自动缓存 makes, all with the web login: 视频's tab and first page, the folders holding a video and
/// the video's parts.
abstract interface class FavAutoCacheApi {
  /// 视频's tab id; null when the answer has none.
  Future<int?> videosTab();

  /// 视频's first page, the latest favourite first.
  Future<FavTabPage> latest({required int tabId});

  /// The account's folders, `contains` set on those holding [aid] (the favourites sheet's list).
  Future<List<FavFolder>> folders({required int mid, required int aid});

  /// The view: the video's parts and the 合集 it sits in.
  Future<VideoDetail> video({required int aid});
}

/// Over the app's own APIs, so a `--fake-account` run reads the fakes' favourites and folders; the view still goes
/// out, logged out.
class AppFavAutoCacheApi implements FavAutoCacheApi {
  AppFavAutoCacheApi({required this.favourites, required this.page, required this.detail});

  final FavouritesApi favourites;
  final PageApi page;
  final Future<VideoDetail> Function(int aid) detail;

  @override
  Future<int?> videosTab() => favourites.videosTab();

  @override
  Future<FavTabPage> latest({required int tabId}) => favourites.allVideos(tabId: tabId);

  @override
  Future<List<FavFolder>> folders({required int mid, required int aid}) => page.favouriteFolders(mid: mid, aid: aid);

  @override
  Future<VideoDetail> video({required int aid}) => detail(aid);
}

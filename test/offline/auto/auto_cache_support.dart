import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/offline/auto/fav_auto_cache_api.dart';
import 'package:flutter/foundation.dart';

const loggedIn = LoggedIn(name: '测试账号', vip: false);

/// The account half [FavAutoCache] follows: the test sets the account and its mid, and counts the logins.
class TestEnvironment extends ChangeNotifier implements AppEnvironment {
  TestEnvironment({this._account = loggedIn, this._mid = 1});

  Account _account;
  int? _mid;

  @override
  Account get account => _account;

  @override
  int? get mid => _mid;

  void set(Account account, {int? mid}) {
    _account = account;
    _mid = account is LoggedIn ? mid ?? _mid : null;
    notifyListeners();
  }

  @override
  final ValueNotifier<int> logins = ValueNotifier(0);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The account's folders in every test: the default one and 二乃.
const defaultFolder = FavFolder(id: 31, title: '默认收藏夹', count: 0, isPrivate: false, contains: false, isDefault: true);
const otherFolder = FavFolder(id: 32, title: '二乃', count: 4, isPrivate: true, contains: false, isDefault: false);

/// 视频 and the folders and views behind it, from memory. [favourite] puts a video at 视频's top, held by its folders,
/// with a view of [parts] parts. [calls] lists what was asked; [failures] makes a call throw, by its name (`videosTab`,
/// `latest`, `folders`, `video`) or by name and aid (`video 1001`); [holds] keeps a call waiting.
class FakeAutoCacheApi implements FavAutoCacheApi {
  int? tabId = 12;

  /// Latest favourite first.
  final listed = <FavTabVideo>[];
  final holding = <int, List<int>>{};
  final details = <int, VideoDetail>{};
  final calls = <String>[];
  final failures = <String, Object>{};
  final holds = <String, Completer<void>>{};

  /// The account's folders, the default first.
  List<FavFolder> accountFolders = const [defaultFolder, otherFolder];

  void favourite(int aid, {List<int> folders = const [32], int parts = 1, bool invalid = false, UgcSeason? season}) {
    listed.removeWhere((item) => item.aid == aid);
    listed.insert(0, FavTabVideo(aid: aid, bvid: bvidOf(aid), title: '收藏标题$aid', invalid: invalid));
    holding[aid] = folders;
    details[aid] = videoDetail(aid, parts: parts, season: season);
  }

  void unfavourite(int aid) {
    listed.removeWhere((item) => item.aid == aid);
    holding.remove(aid);
  }

  Future<T> _answer<T>(String name, String call, T Function() value, {int? aid}) async {
    calls.add(call);
    if (holds[name] case final hold?) await hold.future;
    if (failures[aid == null ? name : '$name $aid'] ?? failures[name] case final failure?) throw failure;
    return value();
  }

  @override
  Future<int?> videosTab() => _answer('videosTab', 'videosTab', () => tabId);

  @override
  Future<FavTabPage> latest({required int tabId}) => _answer('latest', 'latest', () {
    final items = listed.take(pageSize).toList();
    return FavTabPage(
      items: items,
      hasMore: listed.length > pageSize,
      listed: items.length + nonVideos,
      total: listed.length + nonVideos,
    );
  });

  /// 视频's first page holds this many.
  int pageSize = 20;

  /// Items the page lists that aren't videos, as 收藏's tab lists its folders.
  int nonVideos = 0;

  @override
  Future<List<FavFolder>> folders({required int mid, required int aid}) => _answer(
    'folders',
    'folders $aid',
    () => [
      for (final folder in accountFolders)
        FavFolder(
          id: folder.id,
          title: folder.title,
          count: folder.count,
          isPrivate: folder.isPrivate,
          contains: holding[aid]?.contains(folder.id) ?? false,
          isDefault: folder.isDefault,
        ),
    ],
    aid: aid,
  );

  @override
  Future<VideoDetail> video({required int aid}) => _answer('video', 'video $aid', () {
    final detail = details[aid];
    if (detail == null) throw const BiliError.api(code: -404, message: '啥都木有');
    return detail;
  }, aid: aid);
}

/// A video of [parts] parts, cid `aid * 10 + part`.
VideoDetail videoDetail(int aid, {int parts = 1, UgcSeason? season}) => VideoDetail(
  bvid: bvidOf(aid),
  aid: aid,
  title: '视频标题$aid',
  cover: 'https://i0.hdslb.com/bfs/archive/$aid.jpg',
  pubdate: 0,
  duration: 100 * parts,
  desc: '',
  descParts: const [],
  copyright: 1,
  owner: const VideoOwner(mid: 42, name: '演示UP主', face: 'https://i0.hdslb.com/bfs/face/42.jpg'),
  stat: const VideoStat(view: 1, danmaku: 1, reply: 1, favorite: 1, coin: 1, share: 1, like: 1),
  pages: [
    for (var page = 1; page <= parts; page++)
      VideoPage(cid: aid * 10 + page, page: page, part: '第$page话', duration: 100),
  ],
  season: season,
  staff: const [],
  width: 1920,
  height: 1080,
  honor: null,
  redirectURL: null,
);

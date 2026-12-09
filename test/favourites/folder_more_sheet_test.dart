import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/favourites/fake_favourites_api.dart';
import 'package:bilifast/favourites/folder_page.dart';
import 'package:bilifast/offline/auto/folder_cache.dart';
import 'package:bilifast/offline/offline_models.dart';
import 'package:bilifast/video/queue/play_queue.dart';
import 'package:bilifast/video/video_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../home/fake_login_gate.dart';
import 'favourites_support.dart';

/// Records 缓存全部's runs; each answers when the test completes [next], made by the call so it lives in the test's
/// fake-async zone.
final class _FakeFolderCache implements FolderCache {
  final runs = <OfflineFavFolder>[];
  final running = <int>{};
  Completer<FolderCacheOutcome>? next;

  @override
  bool isRunning(int folderId) => running.contains(folderId);

  @override
  Future<FolderCacheOutcome> cacheAll(OfflineFavFolder folder) {
    runs.add(folder);
    return (next = Completer()).future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

FolderCacheOutcome _outcome(FolderCacheStop stop, {int queued = 0, int alreadyCached = 0}) =>
    FolderCacheOutcome(queued: queued, alreadyCached: alreadyCached, invalid: 0, stop: stop);

void main() {
  late FakeLoginGate gate;
  late _FakeFolderCache cache;
  late List<VideoRoute> opened;

  setUp(() {
    gate = FakeLoginGate();
    cache = _FakeFolderCache();
    opened = [];
  });

  FakeFavouritesApi demo() => FakeFavouritesApi(
    folders: [favFolder(1, '默认收藏夹', isDefault: true), favFolder(3, '公开的', count: 2), favFolder(5, '都失效了', count: 2)],
    contents: {
      1: const [],
      3: [favVideo(100, title: '公开视频 一'), favVideo(101, title: '公开视频 二')],
      5: [favVideo(200, invalid: true), favVideo(201, invalid: true)],
    },
  );

  Widget folderPage(FakeFavouritesApi api, FavFolder folder) =>
      FolderPage(folder: folder, api: api, loginGate: gate, open: (context, route) => opened.add(route));

  Future<AppServices> show(
    WidgetTester tester, {
    bool loggedIn = true,
    FavFolder? folder,
    bool pushed = false,
    FakeFavouritesApi? api,
  }) async {
    tester.view
      ..physicalSize = const Size(440, 956)
      ..devicePixelRatio = 1
      ..padding = const FakeViewPadding(top: 62, bottom: 34);
    addTearDown(tester.view.reset);
    api ??= demo();
    final services = await favouritesServices(loggedIn: loggedIn, api: api, gate: gate, folderCache: cache);
    final page = folderPage(api, folder ?? favFolder(3, '公开的', count: 2));
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: services.navigator,
        builder: (context, child) => AppScope(services: services, child: child!),
        home: pushed
            ? Builder(
                builder: (context) => GestureDetector(
                  key: const ValueKey('home'),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page)),
                  child: const ColoredBox(color: Colors.white),
                ),
              )
            : page,
      ),
    );
    await settle(tester);
    if (pushed) {
      await tester.tap(find.byKey(const ValueKey('home')));
      await settle(tester, 20);
    }
    return services;
  }

  Future<void> openMore(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('fav-folder-more')));
    await settle(tester);
    expect(find.byKey(const ValueKey('fav-more-sheet')), findsOneWidget);
  }

  Future<void> confirmCacheAll(WidgetTester tester) async {
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-cache')));
    await settle(tester);
    expect(find.text('缓存全部 2 个视频?'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('fav-folder-cache-all-alert-缓存')));
    await tester.pump();
  }

  testWidgets('⋮ opens 275’s rows with ours after 清除所有失效视频', (tester) async {
    await show(tester);
    await openMore(tester);
    final names = ['置顶收藏夹', '清除所有失效视频', '播放全部', '缓存全部', '编辑信息', '删除收藏夹'];
    for (final name in names) {
      expect(find.text(name), findsOneWidget);
    }
    expect(find.text('将收藏夹调整到默认收藏夹后'), findsOneWidget);
    final tops = [for (final name in names) tester.getTopLeft(find.text(name)).dy];
    expect(tops, orderedEquals([...tops]..sort()));
    expect(find.text('暂未开放'), findsNothing);
  });

  testWidgets('播放全部 closes the sheet and opens the folder’s first video with the folder as its queue', (tester) async {
    await show(tester);
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await settle(tester);
    expect(find.byKey(const ValueKey('fav-more-sheet')), findsNothing);
    final route = opened.single;
    expect(route.bvid, bvidOf(7100));
    final queue = route.queue!;
    expect(
      (queue.kind, queue.title, queue.creator, queue.total, queue.playing),
      (QueueKind.folder, '公开的', '测试账号', 2, bvidOf(7100)),
    );
    expect([for (final item in queue.items) item.bvid], [bvidOf(7100), bvidOf(7101)]);
    expect(find.text('暂未开放'), findsNothing);
  });

  testWidgets('播放全部 skips 已失效 videos to the first that plays', (tester) async {
    final api = FakeFavouritesApi(
      folders: [favFolder(6, '先失效', count: 3)],
      contents: {
        6: [favVideo(300, invalid: true), favVideo(301), favVideo(302)],
      },
    );
    await show(tester, api: api, folder: favFolder(6, '先失效', count: 3));
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await settle(tester);
    expect(opened.single.bvid, bvidOf(7301));
    expect([for (final item in opened.single.queue!.items) item.bvid], [bvidOf(7301), bvidOf(7302)]);
  });

  testWidgets('播放全部 tapped before the first page lands opens once it does', (tester) async {
    final api = demo();
    final hold = api.holds['folderVideos'] = Completer<void>();
    await show(tester, api: api);
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await settle(tester);
    expect(opened, isEmpty);
    hold.complete();
    await settle(tester);
    expect(opened.single.bvid, bvidOf(7100));
    expect(api.calls, ['folderVideos folder=3 page=1 size=20'], reason: 'the page’s own call, not another');
  });

  testWidgets('a second 播放全部 while the first waits does nothing more', (tester) async {
    final api = demo();
    final hold = api.holds['folderVideos'] = Completer<void>();
    await show(tester, api: api);
    for (var tap = 0; tap < 2; tap++) {
      await openMore(tester);
      await tester.tap(find.byKey(const ValueKey('fav-more-play')));
      await settle(tester);
    }
    hold.complete();
    await settle(tester);
    expect(opened, hasLength(1));
    expect(api.calls, ['folderVideos folder=3 page=1 size=20']);
  });

  testWidgets('播放全部 answered under another page opens nothing over it', (tester) async {
    final api = demo();
    final hold = api.holds['folderVideos'] = Completer<void>();
    final services = await show(tester, api: api, pushed: true);
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await settle(tester);
    unawaited(
      services.navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => const ColoredBox(key: ValueKey('over'), color: Colors.black),
        ),
      ),
    );
    await settle(tester, 20);
    expect(find.byKey(const ValueKey('over')), findsOneWidget);
    hold.complete();
    await settle(tester);
    expect(opened, isEmpty);
    expect(find.text('没有可播放的视频'), findsNothing);

    await tester.binding.handlePopRoute();
    await settle(tester, 20);
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await settle(tester);
    expect(opened.single.bvid, bvidOf(7100), reason: 'shown again, 播放全部 works again');
  });

  for (final folder in [favFolder(1, '默认收藏夹', isDefault: true), favFolder(5, '都失效了', count: 2)]) {
    testWidgets('${folder.title}: nothing that plays, so it says so and opens nothing', (tester) async {
      await show(tester, folder: folder);
      await openMore(tester);
      await tester.tap(find.byKey(const ValueKey('fav-more-play')));
      await tester.pump();
      await tester.pump();
      expect(find.text('没有可播放的视频'), findsOneWidget);
      expect(opened, isEmpty);
      await toastGone(tester);
    });
  }

  testWidgets('every page listed and the next one all 已失效, with more to come: it says to tap again, and that '
      'tap plays', (tester) async {
    final folder = favFolder(7, '大半失效', count: 85);
    final api = FakeFavouritesApi(
      folders: [folder],
      contents: {
        7: [for (var i = 0; i < 85; i++) favVideo(300 + i, invalid: i < 40)],
      },
    );
    await show(tester, api: api, folder: folder);
    expect(api.calls, hasLength(1), reason: 'the first page leaves the end more than a screen below');
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await settle(tester, 30);
    expect(api.calls, hasLength(2));
    expect(find.text('前面的视频已失效，再点一次继续找'), findsOneWidget);
    expect(find.text('没有可播放的视频'), findsNothing);
    expect(opened, isEmpty);
    await toastGone(tester);

    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await settle(tester, 30);
    expect(opened.single.bvid, bvidOf(7340));
  });

  testWidgets('a long run of 已失效 pages: each 播放全部 asks one page further, and the playable videos past the run '
      'are reached', (tester) async {
    final folder = favFolder(8, '大半失效', count: 85);
    final api = FakeFavouritesApi(
      folders: [folder],
      contents: {
        8: [for (var i = 0; i < 85; i++) favVideo(300 + i, invalid: i < 60)],
      },
    );
    await show(tester, api: api, folder: folder);
    expect(api.calls, hasLength(1));
    for (final asked in [2, 3]) {
      await openMore(tester);
      await tester.tap(find.byKey(const ValueKey('fav-more-play')));
      await settle(tester, 30);
      expect(api.calls, hasLength(asked));
      expect(find.text('前面的视频已失效，再点一次继续找'), findsOneWidget);
      expect(opened, isEmpty);
      await toastGone(tester);
    }

    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await settle(tester, 30);
    expect(opened.single.bvid, bvidOf(7360));
  });

  testWidgets('a first page that failed says why instead', (tester) async {
    final api = demo()..failures['folderVideos'] = const BiliError.http(500);
    await show(tester, api: api);
    final asked = api.calls.length;
    const why = '网络请求失败（HTTP 500）';
    expect(find.text(why), findsOneWidget, reason: 'the page’s own state');
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await tester.pump();
    await tester.pump();
    expect(find.text(why), findsNWidgets(2), reason: 'and the toast');
    expect(api.calls, hasLength(asked), reason: 'nothing asks again by itself');
    expect(opened, isEmpty);
    await toastGone(tester);
  });

  testWidgets('logged out, 播放全部 asks for the login and opens nothing', (tester) async {
    await show(tester, loggedIn: false);
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-play')));
    await settle(tester);
    expect(gate.requests, 1);
    expect(opened, isEmpty);
    expect(find.text('没有可播放的视频'), findsNothing);
  });

  testWidgets('every row but 缓存全部 closes the sheet and says 暂未开放', (tester) async {
    await show(tester);
    for (final key in ['fav-more-top', 'fav-more-clear', 'fav-more-edit', 'fav-more-delete']) {
      await openMore(tester);
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pump();
      expect(find.text('暂未开放'), findsOneWidget, reason: key);
      await settle(tester);
      expect(find.byKey(const ValueKey('fav-more-sheet')), findsNothing, reason: key);
      await toastGone(tester);
    }
    expect(cache.runs, isEmpty);
  });

  testWidgets('the dim and back close the sheet, back keeping the page', (tester) async {
    await show(tester, pushed: true);
    await openMore(tester);
    await tester.tapAt(const Offset(220, 300));
    await settle(tester);
    expect(find.byKey(const ValueKey('fav-more-sheet')), findsNothing);

    await openMore(tester);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byKey(const ValueKey('fav-more-sheet')), findsNothing);
    expect(find.byType(FolderPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await settle(tester, 20);
    expect(find.byType(FolderPage), findsNothing);
  });

  testWidgets('logged out, 缓存全部 asks for the login and caches nothing', (tester) async {
    await show(tester, loggedIn: false);
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-cache')));
    await settle(tester);
    expect(gate.requests, 1);
    expect(find.byKey(const ValueKey('fav-folder-cache-all-alert')), findsNothing);
    expect(find.text('请先登录'), findsNothing);
    expect(cache.runs, isEmpty);
  });

  testWidgets('while the folder’s run is under way it says so instead of asking again', (tester) async {
    cache.running.add(3);
    await show(tester);
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-cache')));
    await tester.pump();
    expect(find.text('正在加入缓存…'), findsOneWidget);
    expect(find.byKey(const ValueKey('fav-folder-cache-all-alert')), findsNothing);
    expect(cache.runs, isEmpty);
    await toastGone(tester);
  });

  testWidgets('an empty folder says it has nothing', (tester) async {
    await show(tester, folder: favFolder(1, '默认收藏夹', isDefault: true));
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-cache')));
    await tester.pump();
    expect(find.text('这个收藏夹还没有内容哦'), findsOneWidget);
    expect(find.byKey(const ValueKey('fav-folder-cache-all-alert')), findsNothing);
    await toastGone(tester);
  });

  testWidgets('取消 on the alert does nothing', (tester) async {
    await show(tester);
    await openMore(tester);
    await tester.tap(find.byKey(const ValueKey('fav-more-cache')));
    await settle(tester);
    expect(find.byKey(const ValueKey('fav-folder-cache-all-alert')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('fav-folder-cache-all-alert-取消')));
    await settle(tester);
    expect(find.byKey(const ValueKey('fav-folder-cache-all-alert')), findsNothing);
    expect(cache.runs, isEmpty);
    expect(find.text('正在加入缓存…'), findsNothing);
  });

  testWidgets('缓存 starts the folder’s run and says how it ended', (tester) async {
    final cases = {
      _outcome(FolderCacheStop.finished, queued: 12): '已加入缓存 12 个视频',
      _outcome(FolderCacheStop.limit, queued: 200): '已加入缓存 200 个视频，一次最多200个',
      _outcome(FolderCacheStop.failed, queued: 3): '已加入缓存 3 个视频，其余未能加入',
      _outcome(FolderCacheStop.finished, alreadyCached: 2): '视频都已缓存',
      _outcome(FolderCacheStop.limit, alreadyCached: 5): '没有新的视频加入缓存，一次最多200个',
      _outcome(FolderCacheStop.finished): '没有可缓存的视频',
      _outcome(FolderCacheStop.failed, alreadyCached: 1): '缓存失败，请稍后再试',
      _outcome(FolderCacheStop.riskControl, queued: 4): '操作太频繁，请稍后再试',
    };
    await show(tester);
    for (final MapEntry(key: outcome, value: message) in cases.entries) {
      await confirmCacheAll(tester);
      expect(find.text('正在加入缓存…'), findsOneWidget);
      cache.next!.complete(outcome);
      await tester.pump();
      expect(find.text(message), findsOneWidget, reason: '${outcome.stop} ${outcome.queued}');
      await toastGone(tester);
    }
    expect(cache.runs.map((folder) => (folder.id, folder.title)), everyElement((3, '公开的')));
    expect(cache.runs, hasLength(cases.length));
    expect(gate.requests, 0);
  });

  testWidgets('a run ended logged out asks for the login', (tester) async {
    await show(tester);
    await confirmCacheAll(tester);
    cache.next!.complete(_outcome(FolderCacheStop.loggedOut));
    await settle(tester);
    expect(gate.requests, 1);
    await toastGone(tester);
  });

  testWidgets('a run that outlives its page answers on the app’s navigator', (tester) async {
    await show(tester, pushed: true);
    await confirmCacheAll(tester);
    await toastGone(tester);
    await tester.binding.handlePopRoute();
    await settle(tester, 20);
    expect(find.byType(FolderPage), findsNothing);
    cache.next!.complete(_outcome(FolderCacheStop.finished, queued: 2));
    await settle(tester, 2);
    expect(find.text('已加入缓存 2 个视频'), findsOneWidget);
    await toastGone(tester);

    await tester.tap(find.byKey(const ValueKey('home')));
    await settle(tester, 20);
    await confirmCacheAll(tester);
    await tester.binding.handlePopRoute();
    await settle(tester, 20);
    cache.next!.complete(_outcome(FolderCacheStop.loggedOut));
    await settle(tester);
    expect(gate.requests, 1);
    await toastGone(tester);
  });
}

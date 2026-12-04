import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/favourites/fake_favourites_api.dart';
import 'package:bilifast/favourites/folder_page.dart';
import 'package:bilifast/offline/auto/folder_cache.dart';
import 'package:bilifast/offline/offline_models.dart';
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

  setUp(() {
    gate = FakeLoginGate();
    cache = _FakeFolderCache();
  });

  FakeFavouritesApi demo() => FakeFavouritesApi(
    folders: [favFolder(1, '默认收藏夹', isDefault: true), favFolder(3, '公开的', count: 2)],
    contents: {
      1: const [],
      3: [favVideo(100, title: '公开视频 一'), favVideo(101, title: '公开视频 二')],
    },
  );

  Widget folderPage(FakeFavouritesApi api, FavFolder folder) =>
      FolderPage(folder: folder, api: api, loginGate: gate, open: (context, route) {});

  Future<AppServices> show(WidgetTester tester, {bool loggedIn = true, FavFolder? folder, bool pushed = false}) async {
    tester.view
      ..physicalSize = const Size(440, 956)
      ..devicePixelRatio = 1
      ..padding = const FakeViewPadding(top: 62, bottom: 34);
    addTearDown(tester.view.reset);
    final api = demo();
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
    final names = ['置顶收藏夹', '清除所有失效视频', '缓存全部', '编辑信息', '删除收藏夹'];
    for (final name in names) {
      expect(find.text(name), findsOneWidget);
    }
    expect(find.text('将收藏夹调整到默认收藏夹后'), findsOneWidget);
    final tops = [for (final name in names) tester.getTopLeft(find.text(name)).dy];
    expect(tops, orderedEquals([...tops]..sort()));
    expect(find.text('暂未开放'), findsNothing);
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

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bilifast/offline/auto/fav_auto_cache.dart';
import 'package:bilifast/offline/auto/fav_auto_cache_store.dart';
import 'package:bilifast/offline/fake_offline_library.dart';
import 'package:bilifast/offline/offline_models.dart';
import 'package:bilifast/offline/offline_prefs.dart';
import 'package:bilifast/settings/autoplay_policy.dart';
import 'package:bilifast/video/actions/actions_model.dart';
import 'package:bilifast/video/actions/favourites_model.dart';
import 'package:bilifast/video/fake_page_api.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'auto_cache_support.dart';

const _aid = 2001;

FavFolder _folder(int id, String title, {bool contains = false, bool isDefault = false}) =>
    FavFolder(id: id, title: title, count: 3, isPrivate: false, contains: contains, isDefault: isDefault);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  late FakeAutoCacheApi api;
  late FakePageApi page;
  late FakeOfflineLibrary library;
  late OfflinePrefs prefs;
  late TestEnvironment environment;
  late FavAutoCacheStore store;
  late DateTime clock;
  late bool? cellular;
  late AutoplayPolicy network;
  late Logger logger;

  setUp(() {
    api = FakeAutoCacheApi()
      ..accountFolders = [_folder(3001, '默认收藏夹', isDefault: true), _folder(3002, '二乃'), _folder(3003, '三玖')]
      ..details[_aid] = videoDetail(_aid, parts: 2);
    page = FakePageApi(folders: [_folder(3001, '默认收藏夹', isDefault: true), _folder(3002, '二乃'), _folder(3003, '三玖')]);
    library = FakeOfflineLibrary();
    prefs = OfflinePrefs.memory(autoCacheFavourites: true);
    environment = TestEnvironment();
    clock = DateTime(2026, 11, 30, 12);
    cellular = false;
    logger = Logger(session: 'test')..add(MemorySink());
    store = FavAutoCacheStore.memory(logger: logger);
    // Asked again as the app comes back, as the app's is.
    network = AutoplayPolicy(prefs: () => PlayerPrefs.shared, onCellular: () async => cellular, logger: logger)
      ..onCellularForTest = cellular;
    binding.addObserver(network);
    addTearDown(() {
      binding.removeObserver(network);
      network.dispose();
    });
  });

  tearDown(() => FavAutoCache.shared = null);

  /// Started with 视频 read once already, as on any launch after the switch went on.
  Future<FavAutoCache> cacheReady() async {
    store.baseline(1, [1000]);
    api.favourite(1000);
    api.details[_aid] = videoDetail(_aid, parts: 2);
    final cache = FavAutoCache(
      api: api,
      library: library,
      prefs: prefs,
      environment: environment,
      store: store,
      network: network,
      now: () => clock,
      logger: logger,
    );
    addTearDown(cache.dispose);
    cache.start();
    await cache.settle();
    api.calls.clear();
    return cache;
  }

  ({ActionsModel actions, FavouritesModel sheet}) open({FavAutoCache? cache, bool favourited = false}) {
    final actions = ActionsModel(
      api: page,
      detail: videoDetail(_aid, parts: 2),
      relation: VideoRelation(like: false, dislike: false, favorite: favourited, attention: false, coins: 0),
      isLoggedIn: () => true,
      accountMid: () => 1,
      requestLogin: () {},
      toast: (_) {},
      logger: logger,
    );
    addTearDown(actions.dispose);
    final sheet = FavouritesModel(
      api: page,
      aid: _aid,
      mid: () => 1,
      actions: actions,
      requestLogin: () {},
      autoCache: cache,
      logger: logger,
    );
    addTearDown(sheet.dispose);
    return (actions: actions, sheet: sheet);
  }

  void backToApp() {
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.paused, AppLifecycleState.resumed]) {
      binding.handleAppLifecycleStateChanged(state);
    }
  }

  test('a 完成 adding the video to a folder queues every part under that folder, asking only the view', () async {
    final cache = await cacheReady();
    final (:actions, :sheet) = open(cache: cache);
    await pumpEventQueue();
    sheet
      ..toggle(3003)
      ..toggle(3002);
    await sheet.commit();
    await cache.settle();
    expect(actions.favorited, isTrue);
    expect(api.calls, ['video $_aid']);
    final batch = library.enqueued.single;
    expect(batch.parts.map((part) => part.cid), [_aid * 10 + 1, _aid * 10 + 2]);
    expect(batch.parts.map((part) => part.favFolder).toSet(), {const OfflineFavFolder(id: 3002, title: '二乃')});
    expect(batch.quality, isNull);
    expect(store.seen(1, _aid), isTrue);

    api.favourite(_aid, folders: [3002, 3003]);
    clock = clock.add(const Duration(minutes: 11));
    backToApp();
    await cache.settle();
    expect(library.enqueued, hasLength(1), reason: 'the sync never queues it twice');
  });

  test('the sheet tells the shared one when it is handed none', () async {
    final cache = await cacheReady();
    FavAutoCache.shared = cache;
    final (actions: _, :sheet) = open();
    await pumpEventQueue();
    sheet.toggle(3002);
    await sheet.commit();
    await cache.settle();
    expect(library.enqueued, hasLength(1));
  });

  test('with the switch off a 完成 queues nothing and asks nothing', () async {
    final cache = await cacheReady();
    await prefs.setAutoCacheFavourites(false);
    final (actions: _, :sheet) = open(cache: cache);
    await pumpEventQueue();
    sheet.toggle(3002);
    await sheet.commit();
    await cache.settle();
    expect(page.calls.last, 'updateFavourites add=3002 remove=');
    expect(api.calls, isEmpty);
    expect(library.enqueued, isEmpty);
  });

  test('a 完成 that only takes it out of folders queues nothing', () async {
    page = FakePageApi(
      folders: [_folder(3001, '默认收藏夹', contains: true, isDefault: true), _folder(3002, '二乃', contains: true)],
    );
    final cache = await cacheReady();
    final (actions: _, :sheet) = open(cache: cache, favourited: true);
    await pumpEventQueue();
    sheet.toggle(3002);
    await sheet.commit();
    await cache.settle();
    expect(page.calls.last, 'updateFavourites add= remove=3002');
    expect(api.calls, isEmpty);
    expect(library.enqueued, isEmpty);
  });

  test('a 完成 Bilibili refuses queues nothing', () async {
    final cache = await cacheReady();
    page.failures['updateFavourites'] = const BiliError.api(code: 11007, message: '收藏夹已满');
    final (:actions, :sheet) = open(cache: cache);
    await pumpEventQueue();
    sheet.toggle(3002);
    await sheet.commit();
    await cache.settle();
    expect(actions.favorited, isFalse);
    expect(api.calls, isEmpty);
    expect(library.enqueued, isEmpty);
  });

  group('a video favourited already', () {
    setUp(() {
      page = FakePageApi(folders: [_folder(3001, '默认收藏夹', contains: true, isDefault: true), _folder(3002, '二乃')]);
    });

    test('the folders are asked, and it is queued under the folder just added', () async {
      final cache = await cacheReady();
      api.holding[_aid] = [3001, 3002];
      final (actions: _, :sheet) = open(cache: cache, favourited: true);
      await pumpEventQueue();
      sheet.toggle(3002);
      await sheet.commit();
      await cache.settle();
      expect(api.calls, ['folders $_aid', 'video $_aid']);
      expect(library.enqueued.single.parts.first.favFolder, const OfflineFavFolder(id: 3002, title: '二乃'));
    });

    test('a folder that turns out not to hold it queues nothing, even with another holding it from before', () async {
      final cache = await cacheReady();
      api.holding[_aid] = [3001];
      final (actions: _, :sheet) = open(cache: cache, favourited: true);
      await pumpEventQueue();
      sheet.toggle(3002);
      await sheet.commit();
      await cache.settle();
      expect(api.calls, ['folders $_aid']);
      expect(library.enqueued, isEmpty);
      expect(store.waiting(1), isEmpty);
      expect(store.seen(1, _aid), isFalse, reason: 'a later favourite elsewhere is still new');
    });
  });

  test('off Wi-Fi the favourite waits, and the next sync on Wi-Fi queues it under its folder', () async {
    final cache = await cacheReady();
    cellular = true;
    network.onCellularForTest = true;
    final (actions: _, :sheet) = open(cache: cache);
    await pumpEventQueue();
    sheet.toggle(3002);
    await sheet.commit();
    await cache.settle();
    expect(api.calls, isEmpty);
    expect(library.enqueued, isEmpty);
    expect(store.waiting(1).single.folder, const OfflineFavFolder(id: 3002, title: '二乃'));

    api.favourite(_aid, folders: [3001, 3002], parts: 2);
    cellular = false;
    clock = clock.add(const Duration(minutes: 11));
    backToApp();
    await cache.settle();
    expect(api.calls, ['latest', 'folders $_aid', 'video $_aid']);
    expect(library.enqueued.single.parts.map((part) => part.favFolder?.id).toSet(), {3002});
    expect(store.waiting(1), isEmpty);
  });
}

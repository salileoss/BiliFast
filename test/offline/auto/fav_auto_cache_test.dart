import 'dart:async';
import 'dart:io';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/offline/auto/fav_auto_cache.dart';
import 'package:bilifast/offline/auto/fav_auto_cache_store.dart';
import 'package:bilifast/offline/auto/favourite_parts.dart';
import 'package:bilifast/offline/disk/wifi_gate.dart';
import 'package:bilifast/offline/fake_offline_library.dart';
import 'package:bilifast/offline/offline_models.dart';
import 'package:bilifast/offline/offline_prefs.dart';
import 'package:bilifast/offline/pages/offline_shelf.dart';
import 'package:bilifast/settings/autoplay_policy.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'auto_cache_support.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  late FakeAutoCacheApi api;
  late FakeOfflineLibrary library;
  late OfflinePrefs prefs;
  late TestEnvironment environment;
  late FavAutoCacheStore store;
  late DateTime clock;
  late bool? cellular;
  Object? networkUnread;
  late AutoplayPolicy network;
  late MemorySink sink;
  late Logger logger;

  setUp(() {
    api = FakeAutoCacheApi();
    library = FakeOfflineLibrary();
    prefs = OfflinePrefs.memory(autoCacheFavourites: true);
    environment = TestEnvironment();
    clock = DateTime(2026, 11, 30, 12);
    cellular = false;
    networkUnread = null;
    sink = MemorySink();
    logger = Logger(session: 'test')..add(sink);
    store = FavAutoCacheStore.memory(logger: logger);
    // Asked again as the app comes back, as the app's is.
    network = AutoplayPolicy(
      prefs: () => PlayerPrefs.shared,
      onCellular: () async {
        if (networkUnread case final error?) throw error;
        return cellular;
      },
      logger: logger,
    );
    binding.addObserver(network);
    addTearDown(() {
      binding.removeObserver(network);
      network.dispose();
    });
  });

  /// Started on the network [cellular] names, as read at launch.
  FavAutoCache make({bool start = true, Future<void>? ready}) {
    network.onCellularForTest = cellular;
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
    if (start) cache.start(ready: ready);
    return cache;
  }

  List<int> queuedAids() => {
    for (final batch in library.enqueued)
      for (final part in batch.parts) part.aid,
  }.toList();

  void backToApp() {
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      binding.handleAppLifecycleStateChanged(state);
    }
  }

  /// The switch was on at some earlier launch, which saw [aids] on 视频.
  void baselined(List<int> aids) {
    store.baseline(1, aids);
    for (final aid in aids.reversed) {
      api.favourite(aid);
    }
  }

  Future<void> later(FavAutoCache cache) async {
    clock = clock.add(const Duration(minutes: 11));
    backToApp();
    await cache.settle();
  }

  List<String> videoCalls() => [
    for (final call in api.calls)
      if (call.startsWith('video ')) call,
  ];

  LogEvent line(String msg) => sink.events.singleWhere((event) => event.msg == msg);

  group('the baseline', () {
    test('the first sync notes what 视频 lists and queues nothing', () async {
      api
        ..favourite(1001)
        ..favourite(1002);
      final cache = make();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);
      expect(library.enqueued, isEmpty);
      expect(store.baselined(1), isTrue);
      expect(store.seen(1, 1001) && store.seen(1, 1002), isTrue);
    });

    test('waits for the library to start before asking anything', () async {
      final started = Completer<void>();
      final cache = make(ready: started.future);
      await pumpEventQueue();
      expect(api.calls, isEmpty);
      started.complete();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);
    });

    test('logged out it asks nothing; the login syncs', () async {
      environment = TestEnvironment(account: const LoggedOut(), mid: null);
      final cache = make();
      await cache.settle();
      expect(api.calls, isEmpty);

      environment.set(loggedIn, mid: 1);
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);
    });

    test('switched off then on, it starts again from then', () async {
      baselined([1001]);
      final cache = make();
      await cache.settle();
      api.favourite(1002);
      await prefs.setAutoCacheFavourites(false);
      expect(store.baselined(1), isFalse);
      expect(store.seen(1, 1001), isFalse);

      await prefs.setAutoCacheFavourites(true);
      await cache.settle();
      expect(library.enqueued, isEmpty, reason: '1002 came while the switch was off');
      expect(store.baselined(1), isTrue);

      api.favourite(1003);
      clock = clock.add(const Duration(minutes: 11));
      backToApp();
      await cache.settle();
      expect(queuedAids(), [1003]);
    });

    test('switched on, the sync goes out at once and the tab is asked only once', () async {
      prefs = OfflinePrefs.memory();
      final cache = make();
      await cache.settle();
      expect(api.calls, isEmpty, reason: 'off: nothing asked');

      await prefs.setAutoCacheFavourites(true);
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);
      api.favourite(1001);
      await prefs.setAutoCacheFavourites(false);
      await prefs.setAutoCacheFavourites(true);
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest', 'latest']);
    });

    test(
      'a page listing no videos is no baseline: the tab is asked again, and 视频\'s favourites then aren\'t queued',
      () async {
        api.nonVideos = 3;
        final cache = make();
        await cache.settle();
        expect(store.baselined(1), isFalse);
        expect(line('fav auto cache not read').f, {
          'reason': const LogString('no videos'),
          'listed': const LogInt(3),
          'total': const LogInt(3),
        });

        api
          ..nonVideos = 0
          ..favourite(1001)
          ..favourite(1002);
        await later(cache);
        expect(api.calls, ['videosTab', 'latest', 'videosTab', 'latest']);
        expect(store.baselined(1), isTrue);
        expect(library.enqueued, isEmpty, reason: 'favourited before the first read of 视频');

        api.favourite(1003);
        await later(cache);
        expect(queuedAids(), [1003]);
      },
    );

    test('a baselined account queues nothing from a page listing no videos', () async {
      baselined([1000]);
      api
        ..unfavourite(1000)
        ..nonVideos = 2;
      final cache = make();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);
      expect(store.waiting(1), isEmpty);
      expect(library.enqueued, isEmpty);
    });

    test('an empty 视频 is a baseline: everything after it is new', () async {
      final cache = make();
      await cache.settle();
      expect(store.baselined(1), isTrue);
      api.favourite(1001);
      await later(cache);
      expect(queuedAids(), [1001]);
    });

    test('a library that fails to start is logged by its type, still reaches the crash log, and syncs go on', () async {
      final uncaught = <Object>[];
      late FavAutoCache cache;
      runZonedGuarded(() {
        cache = make(ready: Future.error(const FileSystemException('Cannot open', '/private/offline/library.json')));
      }, (error, _) => uncaught.add(error));
      await cache.settle();
      expect(uncaught.single, isA<FileSystemException>());
      expect(line('fav auto cache library not started').f, {'error': const LogString('FileSystemException')});
      expect(api.calls, ['videosTab', 'latest']);
    });
  });

  group('a later sync', () {
    test('queues only the new ones, oldest first, at most 10, the rest the next time', () async {
      baselined([1000]);
      for (var aid = 1001; aid <= 1012; aid++) {
        api.favourite(aid);
      }
      final cache = make();
      await cache.settle();
      expect(queuedAids(), [for (var aid = 1001; aid <= 1010; aid++) aid]);
      expect(api.calls.where((call) => call.startsWith('video ')), hasLength(10));
      expect(store.waiting(1).map((entry) => entry.aid), [1011, 1012]);

      clock = clock.add(const Duration(minutes: 11));
      backToApp();
      await cache.settle();
      expect(queuedAids(), [for (var aid = 1001; aid <= 1012; aid++) aid]);
      expect(store.waiting(1), isEmpty);
    });

    test('each video takes every part, at the sheet\'s default quality, in the first folder holding it', () async {
      baselined([1000]);
      api.favourite(1001, parts: 3, folders: [31, 32]);
      final cache = make();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest', 'folders 1001', 'video 1001']);
      expect(library.enqueued, hasLength(1));
      final batch = library.enqueued.single;
      expect(batch.quality, isNull, reason: 'the best the account gets, as the 缓存 sheet opens on');
      expect(batch.parts.map((part) => part.cid), [10011, 10012, 10013]);
      expect(batch.parts.map((part) => part.partTitle), ['第1话', '第2话', '第3话']);
      expect(batch.parts.map((part) => part.favFolder).toSet(), {const OfflineFavFolder(id: 31, title: '默认收藏夹')});
    });

    test('older favourites moving up into the first page are never queued', () async {
      api.pageSize = 3;
      for (var aid = 1001; aid <= 1004; aid++) {
        api.favourite(aid);
      }
      final cache = make();
      await cache.settle();
      expect(store.seen(1, 1001), isFalse, reason: 'on the second page at the baseline');

      api
        ..unfavourite(1004)
        ..unfavourite(1003)
        ..favourite(1005);
      clock = clock.add(const Duration(minutes: 11));
      backToApp();
      await cache.settle();
      expect(queuedAids(), [1005]);
      expect(store.seen(1, 1001), isTrue);
      expect(api.calls.where((call) => call.endsWith('1001')), isEmpty);
    });

    test(
      'when the baseline saw all of 视频, everything unseen is new, even with nothing seen left on the page',
      () async {
        api.favourite(1001);
        final cache = make();
        await cache.settle();
        api
          ..unfavourite(1001)
          ..favourite(1002)
          ..favourite(1003);
        clock = clock.add(const Duration(minutes: 11));
        backToApp();
        await cache.settle();
        expect(queuedAids(), [1002, 1003]);
      },
    );

    test('a removed video is skipped and marked seen, asking nothing about it', () async {
      baselined([1000]);
      api
        ..favourite(1001, invalid: true)
        ..favourite(1002);
      final cache = make();
      await cache.settle();
      expect(queuedAids(), [1002]);
      expect(api.calls.where((call) => call.endsWith('1001')), isEmpty);
      expect(store.seen(1, 1001), isTrue);
      expect(store.waiting(1), isEmpty);
    });

    test('a video the view says is gone is dropped and the rest go on', () async {
      baselined([1000]);
      api
        ..favourite(1001)
        ..favourite(1002);
      api.failures['video 1001'] = const BiliError.api(code: 62002, message: '稿件不可见');
      final cache = make();
      await cache.settle();
      expect(queuedAids(), [1002]);
      expect(store.waiting(1), isEmpty);
      expect(store.seen(1, 1001), isTrue);
    });

    test('a video no folder holds any more is dropped', () async {
      baselined([1000]);
      api.favourite(1001, folders: const []);
      final cache = make();
      await cache.settle();
      expect(library.enqueued, isEmpty);
      expect(api.calls, isNot(contains('video 1001')));
      expect(store.waiting(1), isEmpty);
    });

    test('a lost connection leaves the rest for the next sync, asked again then', () async {
      baselined([1000]);
      api
        ..favourite(1001)
        ..favourite(1002);
      api.failures['video 1001'] = const BiliError.network('SocketException');
      final cache = make();
      await cache.settle();
      expect(library.enqueued, isEmpty);
      expect(api.calls.where((call) => call.startsWith('video ')), ['video 1001'], reason: 'nothing asked after it');
      expect(store.waiting(1).map((entry) => entry.aid), [1001, 1002]);

      api.failures.clear();
      clock = clock.add(const Duration(minutes: 11));
      backToApp();
      await cache.settle();
      expect(queuedAids(), [1001, 1002]);
    });

    test('a favourite an answer keeps refusing is given up after three syncs', () async {
      baselined([1000]);
      api.favourite(1001);
      api.failures['video 1001'] = const BiliError.api(code: -400, message: '请求错误');
      final cache = make();
      await cache.settle();
      for (var i = 0; i < 2; i++) {
        clock = clock.add(const Duration(minutes: 11));
        backToApp();
        await cache.settle();
      }
      expect(api.calls.where((call) => call == 'video 1001'), hasLength(3));
      expect(store.waiting(1), isEmpty);

      clock = clock.add(const Duration(minutes: 11));
      backToApp();
      await cache.settle();
      expect(api.calls.where((call) => call == 'video 1001'), hasLength(3));
    });

    for (final (kind, error) in [
      ('an HTTP error', const BiliError.http(500) as Object),
      ('a decoding error', const BiliError.decoding('no data')),
      ('an error of our own', StateError('bad state')),
    ]) {
      test('$kind counts towards giving up too, and the next favourite goes on after it', () async {
        baselined([1000]);
        api
          ..favourite(1001)
          ..favourite(1002);
        api.failures['video 1001'] = error;
        final cache = make();
        await cache.settle();
        for (var sync = 0; sync < 3; sync++) {
          await later(cache);
        }
        expect(videoCalls(), ['video 1001', 'video 1001', 'video 1001', 'video 1002']);
        expect(queuedAids(), [1002]);
        expect(store.seen(1, 1001), isTrue);
      });
    }

    test('a lost connection never counts towards giving up', () async {
      baselined([1000]);
      api.favourite(1001);
      api.failures['folders'] = const BiliError.network('SocketException');
      final cache = make();
      await cache.settle();
      for (var sync = 0; sync < 4; sync++) {
        await later(cache);
      }
      expect(store.waiting(1), const [FavWaiting(aid: 1001)]);
      api.failures.clear();
      await later(cache);
      expect(queuedAids(), [1001]);
    });

    test('a favourite told by the sheet that an answer keeps refusing gets three tries, not a fresh three', () async {
      baselined([1000]);
      final cache = make();
      await cache.settle();
      api.favourite(2001, folders: [32]);
      api.failures['video 2001'] = const BiliError.api(code: -400, message: '请求错误');
      cache.favourited(mid: 1, aid: 2001, folder: const OfflineFavFolder(id: 32, title: '二乃'), confirmed: true);
      await cache.settle();
      for (var sync = 0; sync < 6; sync++) {
        await later(cache);
      }
      expect(api.calls.where((call) => call == 'video 2001'), hasLength(FavAutoCache.maxTries));
      expect(store.known(1, 2001), isTrue);
      expect(store.waiting(1), isEmpty);
    });

    test('switched off, what waits is dropped and never queued', () async {
      baselined([1000]);
      api.favourite(1001);
      cellular = true;
      final cache = make();
      await cache.settle();
      cache.favourited(mid: 1, aid: 2001, folder: const OfflineFavFolder(id: 32, title: '二乃'), confirmed: true);
      await cache.settle();
      expect(store.waiting(1).map((entry) => entry.aid), [1001, 2001]);

      await prefs.setAutoCacheFavourites(false);
      expect(store.waiting(1), isEmpty);
      cellular = false;
      await prefs.setAutoCacheFavourites(true);
      await cache.settle();
      await later(cache);
      expect(library.enqueued, isEmpty);
      expect(videoCalls(), isEmpty);
    });

    test('a favourite told for an account that isn\'t the one logged in is ignored', () async {
      baselined([1000]);
      final cache = make();
      await cache.settle();
      api.calls.clear();
      cache.favourited(mid: 2, aid: 2001, folder: const OfflineFavFolder(id: 32, title: '二乃'), confirmed: true);
      await cache.settle();
      expect(store.waiting(2), isEmpty);
      expect(store.known(2, 2001), isFalse);
      expect(api.calls, isEmpty);
      expect(library.enqueued, isEmpty);
    });

    test('the switch going off mid-sync stops the queueing; what was queued stays', () async {
      baselined([1000]);
      api
        ..favourite(1001)
        ..favourite(1002);
      final hold = api.holds['video'] = Completer<void>();
      final cache = make();
      await pumpEventQueue();
      expect(api.calls.last, 'video 1001');
      await prefs.setAutoCacheFavourites(false);
      hold.complete();
      await cache.settle();
      expect(library.enqueued, isEmpty);
      expect(api.calls.where((call) => call.startsWith('video ')), ['video 1001']);
    });
  });

  group('returns', () {
    test('a return syncs at most once per 10 minutes', () async {
      baselined([1000]);
      final cache = make();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);

      clock = clock.add(const Duration(minutes: 5));
      backToApp();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);

      clock = clock.add(const Duration(minutes: 6));
      backToApp();
      backToApp();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest', 'latest']);
    });
  });

  group('Wi-Fi only', () {
    test('off Wi-Fi new favourites wait, and the next sync on Wi-Fi queues them', () async {
      baselined([1000]);
      api.favourite(1001);
      cellular = true;
      final cache = make();
      await cache.settle();
      expect(library.enqueued, isEmpty);
      expect(api.calls, ['videosTab', 'latest'], reason: 'nothing asked about the video off Wi-Fi');
      expect(store.waiting(1).map((entry) => entry.aid), [1001]);

      cellular = false;
      clock = clock.add(const Duration(minutes: 11));
      backToApp();
      await cache.settle();
      expect(queuedAids(), [1001]);
    });

    test('mobile data, no network and a network that can\'t be read all wait, each said in the log', () async {
      baselined([1000]);
      api.favourite(1001);
      cellular = true;
      final cache = make();
      await cache.settle();
      cellular = null;
      await later(cache);
      networkUnread = PlatformException(code: 'channel-error');
      await later(cache);
      expect(library.enqueued, isEmpty);
      expect(videoCalls(), isEmpty);
      expect(
        [
          for (final event in sink.events)
            if (event.msg == 'fav auto cache waits for wifi') event.f['network'],
        ],
        const [LogString('cellular'), LogString('unknown'), LogString('unknown')],
      );
      expect(
        {
          for (final event in sink.events)
            if (event.msg == 'autoplay network unknown') event.f['error'],
        },
        {const LogString('PlatformException')},
      );
    });

    test(
      'a failed read after Wi-Fi closes the downloads\' gate and the queueing alike; Wi-Fi again opens both',
      () async {
        baselined([1000]);
        final gate = OfflineWifiGate.settings(prefs: prefs, network: network);
        final cache = make();
        await cache.settle();
        expect(gate.onWifi, isTrue);

        networkUnread = PlatformException(code: 'channel-error');
        api.favourite(1001);
        await later(cache);
        expect(gate.onWifi, isFalse, reason: 'the last reading no longer holds');
        expect(videoCalls(), isEmpty);
        expect(store.waiting(1).map((entry) => entry.aid), [1001]);

        networkUnread = null;
        await network.refresh();
        await cache.settle();
        expect(gate.onWifi, isTrue);
        expect(queuedAids(), [1001]);
        expect(line('fav auto cache on wifi').f, {'waiting': const LogInt(1)});
      },
    );

    test('Wi-Fi coming back queues what waits at once, asking no list', () async {
      baselined([1000]);
      api.favourite(1001);
      cellular = true;
      final cache = make();
      await cache.settle();
      cache.favourited(mid: 1, aid: 2001, folder: const OfflineFavFolder(id: 32, title: '二乃'), confirmed: true);
      await cache.settle();
      api
        ..favourite(2001)
        ..calls.clear();

      cellular = false;
      network.onCellularForTest = false;
      await cache.settle();
      expect(api.calls, ['folders 1001', 'video 1001', 'folders 2001', 'video 2001']);
      expect(queuedAids(), [1001, 2001]);
      expect(line('fav auto cache on wifi').f, {'waiting': const LogInt(2)});
    });

    test('Wi-Fi coming back queues at most 10, one drain at a time', () async {
      baselined([1000]);
      for (var aid = 1001; aid <= 1012; aid++) {
        api.favourite(aid);
      }
      cellular = true;
      final cache = make();
      await cache.settle();
      api.calls.clear();

      cellular = false;
      network
        ..onCellularForTest = false
        ..onCellularForTest = true
        ..onCellularForTest = false;
      await cache.settle();
      expect(videoCalls(), hasLength(FavAutoCache.maxPerSync));
      expect(api.calls, isNot(contains('latest')));
      expect(store.waiting(1).map((entry) => entry.aid), [1011, 1012]);
    });

    test('Wi-Fi coming back asks nothing under a hold', () async {
      baselined([1000]);
      api.favourite(1001);
      cellular = true;
      final cache = make();
      await cache.settle();
      api.calls.clear();

      cellular = false;
      store.hold(clock.add(const Duration(hours: 1)));
      network.onCellularForTest = false;
      await cache.settle();
      expect(api.calls, isEmpty);
      expect(store.waiting(1).map((entry) => entry.aid), [1001]);
    });

    test('with 仅Wi-Fi off, Wi-Fi coming back leaves what a lost connection left for the next sync', () async {
      prefs = OfflinePrefs.memory(autoCacheFavourites: true, autoCacheWifiOnly: false);
      baselined([1000]);
      api.favourite(1001);
      api.failures['folders'] = const BiliError.network('SocketException');
      cellular = true;
      final cache = make();
      await cache.settle();
      api
        ..failures.clear()
        ..calls.clear();

      network.onCellularForTest = false;
      await cache.settle();
      expect(api.calls, isEmpty);
      expect(store.waiting(1).map((entry) => entry.aid), [1001]);
    });

    test('with 仅Wi-Fi off, mobile data queues; turning it off queues what waits', () async {
      baselined([1000]);
      api.favourite(1001);
      cellular = true;
      final cache = make();
      await cache.settle();
      expect(library.enqueued, isEmpty);

      await prefs.setAutoCacheWifiOnly(false);
      await cache.settle();
      expect(queuedAids(), [1001]);
    });
  });

  group('the library', () {
    OfflineItem cachedPart(int aid, {int part = 1, OfflineFavFolder? folder}) => OfflineItem(
      request: favouriteParts(videoDetail(aid, parts: 3), folder)[part - 1],
      state: OfflineState.done,
      addedAt: clock.subtract(const Duration(days: 1)),
    );

    test('what it queues never lifts the library\'s hold', () async {
      baselined([1000]);
      api.favourite(1001);
      final cache = make();
      await cache.settle();
      expect(library.enqueued.single.resume, isFalse);
    });

    test('held by the library for risk control, it asks nothing, a favourite from the sheet included', () async {
      baselined([1000]);
      api.favourite(1001);
      library.heldForRiskControl = true;
      final cache = make();
      await cache.settle();
      cache.favourited(mid: 1, aid: 2001, folder: const OfflineFavFolder(id: 32, title: '二乃'), confirmed: true);
      await cache.settle();
      expect(api.calls, isEmpty);
      expect(library.enqueued, isEmpty);
      expect(store.waiting(1).map((entry) => entry.aid), [2001]);
      expect([
        for (final event in sink.events)
          if (event.msg == 'fav auto cache waits for library') event.f,
      ], hasLength(2));

      library.heldForRiskControl = false;
      api.favourite(2001);
      await later(cache);
      expect(queuedAids().toSet(), {1001, 2001});
    });

    test('a hold coming mid-run stops it before it queues more', () async {
      baselined([1000]);
      api
        ..favourite(1001)
        ..favourite(1002);
      final hold = api.holds['video'] = Completer<void>();
      final cache = make();
      await pumpEventQueue();
      expect(api.calls.last, 'video 1001');
      library.heldForRiskControl = true;
      hold.complete();
      await cache.settle();
      expect(library.enqueued, isEmpty);
      expect(videoCalls(), ['video 1001']);
      expect(store.waiting(1).map((entry) => entry.aid), [1001, 1002]);
    });

    test(
      'a video with a part cached from the sheet gets the rest on that part\'s line, the log counting them',
      () async {
        baselined([1000]);
        library.put(cachedPart(1001));
        api.favourite(1001, parts: 3, folders: [32]);
        final cache = make();
        await cache.settle();

        final parts = library.enqueued.single.parts;
        expect(parts.map((part) => part.cid), [10012, 10013]);
        expect(parts.map((part) => part.favFolder), [null, null]);
        expect(line('fav auto cache queued').f, {
          'aid': const LogInt(1001),
          'bvid': LogString(bvidOf(1001)),
          'parts': const LogInt(2),
          'cached': const LogInt(1),
          'collection': const LogBool(false),
        });

        for (final item in library.items) {
          library.put(item.copyWith(state: OfflineState.done));
        }
        expect(OfflineShelf.of(library).done, [
          GroupEntry(group: ShelfGroup.video(bvidOf(1001)), title: '视频标题1001', cids: const [10011, 10012, 10013]),
        ]);
      },
    );

    test('a 合集 video with a part cached from the sheet keeps the 合集 on the rest', () async {
      baselined([1000]);
      const season = UgcSeason(id: 77, title: '合集', intro: '', sections: []);
      final sheet = favouriteParts(videoDetail(1001, parts: 2, season: season), null).first;
      library.put(OfflineItem(request: sheet, state: OfflineState.done, addedAt: clock));
      api.favourite(1001, parts: 2, season: season);
      final cache = make();
      await cache.settle();

      final part = library.enqueued.single.parts.single;
      expect((part.cid, part.favFolder, part.collection), (10012, null, sheet.collection));
    });

    test('a video with a part another folder cached gets the rest in that folder', () async {
      baselined([1000]);
      const earlier = OfflineFavFolder(id: 31, title: '默认收藏夹');
      library.put(cachedPart(1001, part: 2, folder: earlier));
      api.favourite(1001, parts: 3, folders: [32]);
      final cache = make();
      await cache.settle();
      expect(library.enqueued.single.parts.map((part) => (part.cid, part.favFolder)), [
        (10011, earlier),
        (10013, earlier),
      ]);
    });

    test('a video whose every part is cached queues nothing and is done with', () async {
      baselined([1000]);
      library
        ..put(cachedPart(1001))
        ..put(cachedPart(1001, part: 2))
        ..put(cachedPart(1001, part: 3));
      api.favourite(1001, parts: 3);
      final cache = make();
      await cache.settle();
      expect(library.enqueued, isEmpty);
      expect(store.waiting(1), isEmpty);
      expect(store.seen(1, 1001), isTrue);
      expect(line('fav auto cache dropped').f, {'aid': const LogInt(1001), 'reason': const LogString('cached')});
    });
  });

  group('account safety', () {
    test('risk control holds every sync for 6 hours', () async {
      baselined([1000]);
      api.failures['latest'] = const BiliError.api(code: -352, message: '风控校验失败');
      final cache = make();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);
      api.failures.clear();
      api.favourite(1001);

      clock = clock.add(const Duration(hours: 5, minutes: 59));
      backToApp();
      await cache.settle();
      await prefs.setAutoCacheWifiOnly(false);
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);

      clock = clock.add(const Duration(minutes: 2));
      backToApp();
      await cache.settle();
      expect(queuedAids(), [1001]);
    });

    test('an HTTP 412 holds as well', () async {
      baselined([1000]);
      api.failures['videosTab'] = const BiliError.http(412);
      final cache = make();
      await cache.settle();
      clock = clock.add(const Duration(hours: 1));
      backToApp();
      await cache.settle();
      expect(api.calls, ['videosTab']);
    });

    for (final call in ['folders', 'video']) {
      test('-352 on a video\'s $call call holds every run for 6 hours, counting no refusal', () async {
        baselined([1000]);
        api
          ..favourite(1001)
          ..favourite(1002);
        api.failures['$call 1001'] = const BiliError.api(code: -352, message: '风控校验失败');
        final cache = make();
        await cache.settle();
        expect(api.calls.last, '$call 1001', reason: 'nothing asked after it');
        expect(store.waiting(1).first.tries, 0);
        api.failures.clear();
        final asked = api.calls.length;

        clock = clock.add(const Duration(hours: 5));
        backToApp();
        await cache.settle();
        cache.favourited(mid: 1, aid: 1002, folder: const OfflineFavFolder(id: 32, title: '二乃'), confirmed: true);
        await cache.settle();
        expect(api.calls, hasLength(asked), reason: 'held');

        clock = clock.add(const Duration(hours: 1, minutes: 1));
        backToApp();
        await cache.settle();
        expect(queuedAids(), [1001, 1002]);
      });

      test('-101 on a video\'s $call call stops every run until a login, counting no refusal', () async {
        baselined([1000]);
        api.favourite(1001);
        api.failures['$call 1001'] = const BiliError.api(code: -101, message: '账号未登录');
        final cache = make();
        await cache.settle();
        api.failures.clear();
        final asked = api.calls.length;
        await later(cache);
        expect(api.calls, hasLength(asked));
        expect(store.waiting(1).single.tries, 0);

        environment.logins.value++;
        await cache.settle();
        expect(queuedAids(), [1001]);
      });
    }

    test('a hold outlasts a relaunch', () async {
      final folder = await Directory.systemTemp.createTemp('fav_auto_cache_hold');
      addTearDown(() => folder.delete(recursive: true));
      final path = '${folder.path}${Platform.pathSeparator}fav_auto_cache.json';
      store = await FavAutoCacheStore.load(path, logger: logger);
      baselined([1000]);
      api.failures['latest'] = const BiliError.api(code: -412, message: '请求被拦截');
      final first = make();
      await first.settle();
      first.dispose();
      await store.settle();
      api
        ..failures.clear()
        ..calls.clear()
        ..favourite(1001);

      clock = clock.add(const Duration(hours: 5));
      store = await FavAutoCacheStore.load(path, logger: logger);
      final again = make();
      await again.settle();
      expect(api.calls, isEmpty);

      clock = clock.add(const Duration(hours: 1, minutes: 1));
      await later(again);
      expect(queuedAids(), [1001]);
      await store.settle();
    });

    test('a hold longer than 6 hours (the clock went back) holds 6 hours from then', () async {
      baselined([1000]);
      store.hold(clock.add(const Duration(days: 3)));
      final cache = make();
      await cache.settle();
      expect(api.calls, isEmpty);
      expect(store.heldUntil, clock.add(FavAutoCache.riskHold));

      clock = clock.add(const Duration(hours: 6, minutes: 1));
      backToApp();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);
    });

    test('-101 stops every sync until a login', () async {
      baselined([1000]);
      api.failures['latest'] = const BiliError.api(code: -101, message: '账号未登录');
      final cache = make();
      await cache.settle();
      api.failures.clear();
      clock = clock.add(const Duration(minutes: 11));
      backToApp();
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);

      environment.logins.value++;
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest', 'latest']);
    });

    test('one sync at a time: a sync asked while one runs answers with it', () async {
      final hold = api.holds['latest'] = Completer<void>();
      final cache = make();
      await pumpEventQueue();
      final again = cache.sync(force: true);
      final more = cache.sync(force: true);
      hold.complete();
      await Future.wait([again, more]);
      await cache.settle();
      expect(api.calls, ['videosTab', 'latest']);
    });

    test('a logout mid-sync stops it', () async {
      baselined([1000]);
      api.favourite(1001);
      final hold = api.holds['folders'] = Completer<void>();
      final cache = make();
      await pumpEventQueue();
      environment.set(const LoggedOut());
      hold.complete();
      await cache.settle();
      expect(library.enqueued, isEmpty);
      expect(api.calls, isNot(contains('video 1001')));
    });

    test('nothing before start', () async {
      api.favourite(1001);
      final cache = make(start: false);
      cache.favourited(mid: 1, aid: 1001, folder: const OfflineFavFolder(id: 32, title: '二乃'), confirmed: true);
      await cache.sync(force: true);
      await pumpEventQueue();
      expect(api.calls, isEmpty);
      expect(library.enqueued, isEmpty);
    });
  });

  group('the log', () {
    test('carries counts and ids only: no titles, folder names or errors\' text', () async {
      baselined([1000]);
      api
        ..favourite(1001, folders: [32])
        ..favourite(1002, invalid: true)
        ..favourite(1003)
        ..favourite(1004);
      api.failures['video 1003'] = const BiliError.api(code: 62002, message: '稿件不可见');
      api.failures['video 1004'] = const BiliError.api(
        code: -400,
        message: '请求错误 https://api.bilibili.com/x?SESSDATA=x',
      );
      final cache = make();
      await cache.settle();
      api.failures['latest'] = const BiliError.api(code: -352, message: '风控校验失败');
      clock = clock.add(const Duration(minutes: 11));
      backToApp();
      await cache.settle();
      cache.favourited(mid: 1, aid: 1001, folder: const OfflineFavFolder(id: 32, title: '二乃'), confirmed: true);
      await cache.settle();

      final lines = [
        for (final event in sink.events)
          if (event.msg.startsWith('fav auto cache')) event,
      ];
      expect(lines.map((event) => event.msg).toSet(), containsAll(['fav auto cache sync', 'fav auto cache queued']));
      final allowed = RegExp(
        r'^(BV\w+|api -?\d+|http \d+|network \w+|list|tab|folders|view|gone|refused|not held|'
        r'no parts|cached|login|risk|cellular|unknown)$',
      );
      for (final event in lines) {
        for (final MapEntry(:key, :value) in event.f.entries) {
          switch (value) {
            case LogInt() || LogBool():
              break;
            case LogString(:final value):
              expect(allowed.hasMatch(value), isTrue, reason: '${event.msg} $key: $value');
            default:
              fail('${event.msg} $key: $value');
          }
        }
      }
      final text = [for (final event in sink.events) '${event.toJson()}'].join();
      for (final secret in ['标题', '二乃', '默认收藏夹', '稿件不可见', '请求错误', 'SESSDATA', 'https']) {
        expect(text, isNot(contains(secret)));
      }
    });
  });
}

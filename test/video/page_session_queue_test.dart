import 'dart:async';
import 'dart:convert';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/account/keychain_store.dart';
import 'package:bilifast/account/login_gate.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/device/device_controls.dart';
import 'package:bilifast/device/orientation.dart';
import 'package:bilifast/device/player_device.dart';
import 'package:bilifast/home/recent_store.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/settings/autoplay_policy.dart';
import 'package:bilifast/video/fake_page_api.dart';
import 'package:bilifast/video/page_playback.dart';
import 'package:bilifast/video/page_session.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:bilifast/video/player_session.dart';
import 'package:bilifast/video/queue/play_queue.dart';
import 'package:bilifast/video/video_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../app/fake_keychain.dart';
import '../playback/fakes.dart';
import '../support/fake_player.dart';
import '../support/fake_player_session.dart';

/// The canned view: two parts.
const bv = 'BV1GJ411x7h7';
const p1 = 137649199;
const p2 = 137649200;
const a = 'BV1QA411q7aa';
const b = 'BV1QB411q7bb';
const c = 'BV1QC411q7cc';
const d = 'BV1QD411q7dd';
const relatedBv = 'BV1EF411e9oF';
const relatedPath = '/x/web-interface/archive/related';
const related =
    '{"code":0,"data":[{"aid":9,"bvid":"$relatedBv","cid":5,"title":"相关视频","pic":"","duration":60,'
    '"owner":{"mid":7,"name":"UP"},"stat":{"view":1,"danmaku":0,"like":0}}]}';

/// The canned answers, with the view answering each one-part video by the id asked; [bv] keeps the canned two parts.
final class _Views implements HTTPTransport {
  _Views(this.canned);

  final CannedHttp canned;

  static const cids = {a: 501, b: 502, c: 503, d: 504, relatedBv: 5};

  @override
  Future<HTTPResponse> send(HTTPRequest request) {
    final bvid = request.url.queryParameters['bvid'];
    final cid = cids[bvid];
    final path = request.url.path;
    if (cid == null || (path != Canned.signedViewPath && path != Canned.viewPath)) return canned.send(request);
    canned.requests.add(request);
    final body =
        '{"code":0,"data":{"bvid":"$bvid","aid":$cid,"title":"视频$cid","owner":{"mid":1,"name":"UP"},'
        '"pages":[{"cid":$cid,"page":1,"part":"","duration":100}]}}';
    return Future.value(HTTPResponse(status: 200, headers: {}, body: utf8.encode(body), finalURL: request.url));
  }
}

QueueItem _item(String bvid, {int? cid}) => QueueItem(bvid: bvid, title: '标题$bvid', cid: cid);

class _NoLogin implements LoginGate {
  @override
  Future<bool> request(BuildContext context) async => false;
}

/// A page opened from a 收藏夹 or 稍后再看 plays on through it (GitHub issue 7).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late CannedHttp http;
  late FakePlayer player;
  late ManualClock time;
  late FakeTimers timers;
  late PlayerPrefs prefs;
  late List<String> opened;
  late List<bool> followedOpens;
  late PlaybackController controller;
  late MemorySink logs;
  final sessions = <PagePlayerSession>[];
  final queues = <PlayQueue>[];

  setUp(() {
    http = Canned.http()..routes[relatedPath] = (200, related);
    player = FakePlayer();
    time = ManualClock(10000);
    timers = FakeTimers();
    prefs = PlayerPrefs.memory();
    opened = [];
    followedOpens = [];
    logs = MemorySink();
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    final logger = Logger(session: 'test');
    controller = PlaybackController(
      client: BiliClient(transport: _Views(http), cookies: CookieJar(Canned.cookies), now: () => now, logger: logger),
      engine: FakeEngine(),
      player: player,
      clock: time.clock,
      now: () => now,
      startTimer: FakeTimers().start,
      logger: logger,
    );
  });

  tearDown(() {
    for (final session in sessions) {
      session.dispose();
    }
    sessions.clear();
    for (final queue in queues) {
      queue.dispose();
    }
    queues.clear();
    controller.dispose();
  });

  /// The page's session, `open` playing on the same controller as the page's does, following [queue] when given.
  PagePlayerSession makeSession([PlayQueue? queue]) {
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    final session = PagePlayerSession(
      controller: controller,
      client: BiliClient(transport: _Views(http), cookies: CookieJar(Canned.cookies), now: () => now),
      open: (bvid, {cid, followed = false}) {
        opened.add('$bvid ${cid ?? '-'}');
        followedOpens.add(followed);
        unawaited(controller.openVideo(bvid, cid: cid));
      },
      isVip: () => false,
      isLoggedIn: () => true,
      requestLogin: () {},
      prefs: prefs,
      clock: time.clock,
      startTimer: timers.start,
      logger: Logger(session: 'test')..add(logs),
    );
    if (queue != null) session.followQueue(queue);
    sessions.add(session);
    return session;
  }

  PlayQueue makeQueue(List<QueueItem> items, {required String playing, QueueLoader? loader, bool hasMore = false}) {
    final queue = PlayQueue(
      kind: QueueKind.folder,
      title: '收藏夹',
      items: items,
      playing: playing,
      loader: loader,
      hasMore: hasMore,
      startTimer: FakeTimers().start,
      logger: Logger(session: 'test')..add(logs),
    );
    queues.add(queue);
    return queue;
  }

  PlayQueue folderOf(List<String> bvids, {required String playing}) =>
      makeQueue([for (final bvid in bvids) _item(bvid)], playing: playing);

  void playing() {
    player.emit(const StatusChanged(PlayerStatus.playing));
    player.emit(const DurationChanged(100));
  }

  Future<void> ended() async {
    player.emit(const StatusChanged(PlayerStatus.ended));
    await settle();
  }

  /// Plays what the page opened last to its end.
  Future<void> playThrough() async {
    await settle();
    playing();
    await ended();
  }

  List<String> messages() => [for (final event in logs.events) event.msg];

  group('at the end', () {
    test("a video ends and the queue's next opens, whatever 自动连播 says, as nobody asked", () async {
      final queue = folderOf([a, b, c], playing: a);
      final session = makeSession(queue)..setAutoplayNext(false);
      await controller.openVideo(a);
      playing();
      await ended();
      expect(opened, ['$b -']);
      expect(followedOpens, [true]);
      expect(queue.playing, b, reason: 'the queue follows the open the moment it is asked for');
      expect(session.ended, isFalse);
      expect(messages(), contains('autoplay'));

      await playThrough();
      expect(opened, ['$b -', '$c -']);
    });

    test("a video in parts plays them in order first, then the queue's next; never its 合集", () async {
      final queue = folderOf([bv, a], playing: bv);
      final session = makeSession(queue);
      await controller.openVideo(bv, cid: p1);
      expect(session.next?.cid, p2);
      playing();
      await ended();
      expect(opened, ['$bv $p2']);
      await settle();
      expect(session.next, Episode(bvid: a, cid: 0, title: '标题$a', current: false));
      await playThrough();
      expect(opened, ['$bv $p2', '$a -']);
    });

    test('the last one stops on its frame: no end screen, nothing opened, the related video neither in the '
        'background', () async {
      final queue = folderOf([a, b], playing: b);
      final session = makeSession(queue);
      await controller.openVideo(b);
      await settle();
      expect(session.related, isNotEmpty);
      expect(session.next, isNull);
      playing();
      await ended();
      expect(opened, isEmpty);
      expect(session.ended, isFalse, reason: 'KaiC: as the official app, the video just stops');
      expect(messages(), contains('queue ended'));

      await session.replay();
      playing();
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      await ended();
      expect(opened, isEmpty, reason: '后台连播 goes through the queue alone');
      expect(session.ended, isFalse);
    });

    test('▶ after the last plays it again from the start', () async {
      final session = makeSession(folderOf([a, b], playing: b));
      await controller.openVideo(b);
      playing();
      await ended();
      player.calls.clear();
      session.togglePlay();
      await settle();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
    });

    test('列表循环 goes round the queue; a queue of one video goes round its own parts', () async {
      final session = makeSession(folderOf([a, b], playing: b))..setLoop(LoopMode.list);
      await controller.openVideo(b);
      expect(session.next?.bvid, a);
      playing();
      await ended();
      expect(opened, ['$a -']);

      sessions.remove(session..dispose());
      opened.clear();
      makeSession(folderOf([bv], playing: bv)).setLoop(LoopMode.list);
      await controller.openVideo(bv, cid: p2);
      playing();
      await ended();
      expect(opened, ['$bv $p1']);
    });

    test('单集循环 plays the same video again', () async {
      makeSession(folderOf([a, b], playing: a)).setLoop(LoopMode.single);
      await controller.openVideo(a);
      playing();
      player.calls.clear();
      await ended();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
      expect(opened, isEmpty);
    });

    test('in the background the next plays only with 后台连播; held back, it stops with no end screen', () async {
      prefs.backgroundNext = false;
      final session = makeSession(folderOf([a, b], playing: a));
      await controller.openVideo(a);
      playing();
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      await ended();
      expect(opened, isEmpty);
      expect(session.ended, isFalse);
      expect(messages(), contains('autoplay skipped in the background'));

      prefs.backgroundNext = true;
      await session.replay();
      playing();
      await ended();
      expect(opened, ['$b -']);
      expect(followedOpens, [true]);
      expect(messages(), contains('background autoplay'));
    });
  });

  group('the last video loaded with more pages', () {
    test('asks for the next page as it opens, so ⏭ has its next; the end plays it', () async {
      final asked = <int>[];
      final queue = makeQueue(
        [_item(a), _item(b)],
        playing: a,
        hasMore: true,
        loader: (page) async {
          asked.add(page);
          return (items: [_item(c)], hasMore: false);
        },
      );
      final session = makeSession(queue);
      await controller.openVideo(a);
      await settle();
      expect(asked, isEmpty, reason: 'its next is loaded');
      session.playQueued(_item(b));
      await settle();
      expect(asked, [2]);
      expect(session.next?.bvid, c);
      await playThrough();
      expect(opened, ['$b -', '$c -']);
      expect(asked, [2]);
    });

    test('with the page still on its way at the end, the next opens once it lands; played again meanwhile, nothing '
        'does', () async {
      final gate = Completer<void>();
      final queue = makeQueue(
        [_item(a)],
        playing: a,
        hasMore: true,
        loader: (page) async {
          await gate.future;
          return (items: [_item(b)], hasMore: false);
        },
      );
      final session = makeSession(queue);
      await controller.openVideo(a);
      playing();
      await ended();
      expect(opened, isEmpty);
      gate.complete();
      await settle();
      expect(opened, ['$b -']);

      opened.clear();
      sessions.remove(session..dispose());
      final slow = Completer<void>();
      final again = makeQueue(
        [_item(c)],
        playing: c,
        hasMore: true,
        loader: (page) async {
          await slow.future;
          return (items: [_item(d)], hasMore: false);
        },
      );
      final replayed = makeSession(again);
      await controller.openVideo(c);
      playing();
      await ended();
      await replayed.replay();
      playing();
      slow.complete();
      await settle();
      expect(opened, isEmpty);
    });

    test('a failed page ends the queue there', () async {
      final queue = makeQueue(
        [_item(a)],
        playing: a,
        hasMore: true,
        loader: (page) async => throw const BiliAPIError(code: -352, message: 'risk'),
      );
      final session = makeSession(queue);
      await controller.openVideo(a);
      playing();
      await ended();
      expect(opened, isEmpty);
      expect(session.ended, isFalse);
      expect(messages().where((message) => message == 'queue page failed'), hasLength(1));
    });

    test('under 列表循环 a failed page stops the last loaded there: no going round, no replay, ▶▶ does nothing', () async {
      final queue = makeQueue(
        [_item(a), _item(b)],
        playing: b,
        hasMore: true,
        loader: (page) async => throw const BiliAPIError(code: -352, message: 'risk'),
      );
      final session = makeSession(queue)..setLoop(LoopMode.list);
      await controller.openVideo(b);
      await settle();
      expect(queue.failed, isTrue);
      expect(session.next, isNull, reason: 'a, the first, does not follow the last loaded');
      playing();
      player.calls.clear();
      await ended();
      expect(opened, isEmpty);
      expect(player.calls, isNot(contains('seek 0.0 precise')));
      player.emit(const RemoteCommand(RemoteCommandKind.next));
      await settle();
      expect(opened, isEmpty);
      expect(messages().where((message) => message == 'queue page failed'), hasLength(1), reason: 'never asked again');
    });

    test('under 列表循环 ⏭ does not go round to the first while the next is on a later page; it is that page\'s', () async {
      final gate = Completer<void>();
      final queue = makeQueue(
        [_item(a), _item(b)],
        playing: b,
        hasMore: true,
        loader: (page) async {
          await gate.future;
          return (items: [_item(c)], hasMore: false);
        },
      );
      final session = makeSession(queue)..setLoop(LoopMode.list);
      await controller.openVideo(b);
      await settle();
      expect(queue.nextOnLaterPage, isTrue);
      expect(session.next, isNull);
      gate.complete();
      await settle();
      expect(session.next?.bvid, c);
    });

    test('a session and queue let go while the next page loads open nothing and throw nothing', () async {
      final gate = Completer<void>();
      final queue = makeQueue(
        [_item(a)],
        playing: a,
        hasMore: true,
        loader: (page) async {
          await gate.future;
          return (items: [_item(b)], hasMore: false);
        },
      );
      final session = makeSession(queue);
      await controller.openVideo(a);
      playing();
      await ended();
      sessions.remove(session..dispose());
      queues.remove(queue..dispose());
      gate.complete();
      await settle();
      expect(opened, isEmpty);
    });
  });

  group('⏭, ◀◀ and ▶▶', () {
    test("⏭ is the queue's next after the parts: a 收藏夹's opens without a part, a 稍后再看 row's on its part, "
        'as the user asked', () async {
      final queue = makeQueue([_item(a), _item(b, cid: 502), _item(c)], playing: a);
      final session = makeSession(queue);
      await controller.openVideo(a);
      session.playEpisode(session.next!);
      expect(opened, ['$b 502']);
      await settle();
      session.playEpisode(session.next!);
      expect(opened, ['$b 502', '$c -']);
      expect(followedOpens, [false, false]);
    });

    test('a row tapped opens its video and the queue follows at once; the row playing does nothing', () async {
      final queue = folderOf([a, b, c], playing: a);
      final session = makeSession(queue);
      await controller.openVideo(a);
      session.playQueued(_item(a));
      expect(opened, isEmpty);
      session.playQueued(_item(c));
      expect(opened, ['$c -']);
      expect(queue.playing, c);
    });

    test("the lock screen's ▶▶ and ◀◀ go through the queue; the first goes to the start, the last offers no "
        'next, not even the related video', () async {
      final queue = folderOf([a, b, c], playing: b);
      makeSession(queue);
      await controller.openVideo(b);
      await settle();
      playing();
      await settle();
      expect(player.nowPlaying?.hasNext, isTrue);
      Future<void> press(RemoteCommandKind kind) async {
        player.emit(RemoteCommand(kind));
        await settle();
      }

      await press(RemoteCommandKind.next);
      expect(opened, ['$c -']);
      playing();
      await settle();
      expect(player.nowPlaying?.hasNext, isFalse);
      await press(RemoteCommandKind.next);
      expect(opened, ['$c -'], reason: 'nothing after the last');
      await press(RemoteCommandKind.previous);
      expect(opened, ['$c -', '$b -']);
      playing();
      await press(RemoteCommandKind.previous);
      playing();
      expect(opened.last, '$a -');
      player.calls.clear();
      await press(RemoteCommandKind.previous);
      expect(player.calls, ['seek 0.0'], reason: 'nothing before the first');
      expect(followedOpens, everyElement(isFalse));
    });

    test("选集's other part of the queue's video playing opens that part", () async {
      final session = makeSession(makeQueue([_item(bv, cid: p1), _item(a)], playing: bv));
      await controller.openVideo(bv, cid: p2);
      await settle();
      session.playEpisode(session.episodes.firstWhere((episode) => episode.cid == p1));
      expect(opened, ['$bv $p1']);
    });

    test('under 列表循环 ◀◀ on the first goes to the last over the whole list; with pages left it stays', () async {
      makeSession(folderOf([a, b, c], playing: a)).setLoop(LoopMode.list);
      await controller.openVideo(a);
      playing();
      await settle();
      player.emit(const RemoteCommand(RemoteCommandKind.previous));
      await settle();
      expect(opened, ['$c -']);

      opened.clear();
      for (final session in sessions) {
        session.dispose();
      }
      sessions.clear();
      final queue = makeQueue(
        [_item(a), _item(b)],
        playing: a,
        hasMore: true,
        loader: (page) async => (items: [_item(c)], hasMore: false),
      );
      makeSession(queue).setLoop(LoopMode.list);
      await controller.openVideo(a);
      playing();
      await settle();
      player.calls.clear();
      player.emit(const RemoteCommand(RemoteCommandKind.previous));
      await settle();
      expect(opened, isEmpty);
      expect(player.calls, ['seek 0.0']);
    });

    test('◀◀ goes back through the parts first', () async {
      makeSession(folderOf([a, bv], playing: bv));
      await controller.openVideo(bv, cid: p2);
      playing();
      await settle();
      player.emit(const RemoteCommand(RemoteCommandKind.previous));
      await settle();
      expect(opened, ['$bv $p1']);
    });
  });

  test("a video from elsewhere on a queue's page goes by the page's own rules", () async {
    final queue = folderOf([a, b], playing: a);
    final session = makeSession(queue);
    await controller.openVideo(a);
    await settle();
    session.playRelated(session.related.first);
    await settle();
    expect(queue.playing, relatedBv, reason: 'the sheet marks no row');
    expect(session.next, isNull);
    playing();
    await ended();
    expect(opened, ['$relatedBv -']);
    expect(session.ended, isTrue, reason: 'its end screen, as any page');

    session.playQueued(_item(b));
    expect(opened.last, '$b -');
    expect(queue.playing, b);
  });

  test('选集 keeps listing the video\'s own parts; a page without a queue has none', () async {
    final session = makeSession(folderOf([a, bv], playing: bv));
    await controller.openVideo(bv, cid: p1);
    expect(session.episodes.map((episode) => episode.cid), [p1, p2]);
    expect(makeSession().queue, isNull);
  });

  test("its order changing tells the page, and ⏭ follows it", () async {
    final queue = folderOf([a, b, c], playing: b);
    final session = makeSession(queue);
    await controller.openVideo(b);
    playing();
    await settle();
    var notified = 0;
    session.addListener(() => notified += 1);
    queue.setOrder(QueueOrder.reverse);
    expect(notified, greaterThan(0));
    expect(session.next?.bvid, a);
  });

  group("the page's playback", () {
    late AppServices services;

    Future<void> host(WidgetTester tester) async {
      final savedPrefs = PlayerPrefs.shared;
      final savedPolicy = AutoplayPolicy.shared;
      PlayerPrefs.shared = PlayerPrefs.memory();
      AutoplayPolicy.shared = AutoplayPolicy.fixed();
      addTearDown(() {
        PlayerPrefs.shared = savedPrefs;
        AutoplayPolicy.shared = savedPolicy;
      });
      final logger = Logger(session: 'test');
      final environment = await AppEnvironment.load(
        keychain: FakeKeychain(const StoredCookies(Canned.cookies)),
        http: _Views(Canned.http()),
        logger: logger,
      );
      await environment.refreshAccount();
      final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
      final playback = AppPlayback(
        () async => PlaybackController(
          client: environment.client,
          engine: FakeEngine(),
          player: FakePlayer(),
          clock: ManualClock(10000).clock,
          now: () => now,
          startTimer: FakeTimers().start,
          logger: logger,
        ),
      );
      addTearDown(playback.dispose);
      services = AppServices(
        environment: environment,
        playback: playback,
        recents: await RecentStore.load(null, logger: logger),
        device: PlayerDevice(orientation: OrientationController(), controls: NoDeviceControls()),
        loginGate: _NoLogin(),
        pageApi: FakePageApi(),
      );
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: services.navigator,
          builder: (context, child) => AppScope(services: services, child: child!),
          home: const SizedBox(),
        ),
      );
    }

    Future<void> frames(WidgetTester tester, [int n = 10]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets("hands its route's queue to the session, keeps it for the small window's page, gives a page started "
        'over a copy, and disposes it with itself', (tester) async {
      await host(tester);
      final queue = PlayQueue(kind: QueueKind.folder, title: '收藏夹', items: [_item(a), _item(b)], playing: a);
      VideoRoute? restored;
      final page = PagePlayback(
        services: services,
        route: VideoRoute(bvid: a, start: 0, queue: queue),
        createSession: pageSession,
        restorePage: (route) {
          restored = route;
          return const SizedBox();
        },
      )..start();
      await frames(tester);
      expect(page.queue, same(queue));
      expect(page.session?.queue, same(queue));

      queue.setOrder(QueueOrder.reverse);
      final again = page.restartRoute.queue!;
      expect(again, isNot(same(queue)));
      expect(again.items, queue.items);
      expect(again.order, QueueOrder.reverse);
      expect(again.playing, a);
      again.dispose();

      expect(page.pushPage(), isTrue);
      await frames(tester, 2);
      expect(restored?.playback, same(page));
      expect(restored?.queue, same(queue));

      page.close();
      await frames(tester, 4);
      expect(() => ChangeNotifier.debugAssertNotDisposed(queue), throwsFlutterError);
    });

    testWidgets("a test's own session is left as it was made", (tester) async {
      await host(tester);
      final fake = FakePlayerSession();
      final queue = PlayQueue(kind: QueueKind.watchLater, title: '稍后再看', items: [_item(a)], playing: a);
      final page = PagePlayback(
        services: services,
        route: VideoRoute(bvid: a, start: 0, queue: queue),
        createSession: ({
          required controller,
          required services,
          required open,
          required onSeeked,
          required requestLogin,
          required willPlay,
        }) => fake,
        restorePage: (_) => const SizedBox(),
      )..start();
      await frames(tester);
      expect(page.session, same(fake));
      expect(fake.queue, isNull);
      expect(page.queue, same(queue));
      page.close();
      await frames(tester, 4);
    });
  });
}

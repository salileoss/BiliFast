import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, FileSystemException;
import 'dart:typed_data' show Uint8List;

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player/playback_clock.dart';
import 'package:bilifast/shared/image_disk_cache.dart';
import 'package:bilifast/video/page_session.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:bilifast/video/player_session.dart';
import 'package:bilifast/video/watch_reporter.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../playback/fakes.dart';
import '../support/fake_player.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;
const p2 = 137649200;
const playerInfoPath = '/x/player/wbi/v2';
const relatedPath = '/x/web-interface/archive/related';
const watchLaterPath = '/x/v2/history/toview/add';
const heartbeatPath = '/x/click-interface/web/heartbeat';

String playerInfo({int lastPlayCid = 0, String chapter = '开场'}) =>
    '{"code":0,"data":{"last_play_cid":$lastPlayCid,"view_points":['
    '{"type":2,"from":0,"to":60,"content":"$chapter"},{"type":2,"from":60,"to":120,"content":"正片"}]}}';

const related =
    '{"code":0,"data":[{"aid":9,"bvid":"BV1EF411e9oF","cid":5,"title":"相关视频","pic":"","duration":60,'
    '"owner":{"mid":7,"name":"UP"},"stat":{"view":1,"danmaku":0,"like":0}}]}';

String _episode(String bvid, int cid, String title) =>
    '{"aid":1,"cid":$cid,"title":"$title","bvid":"$bvid","arc":{"aid":1,"title":"$title","duration":100,'
    '"pic":"https://i0.hdslb.com/$cid.jpg","pubdate":1700000000,"stat":{"view":12000,"danmaku":34}}}';

Episode _seasonEpisode(String bvid, int cid, String title, {required bool current}) => Episode(
  bvid: bvid,
  cid: cid,
  title: title,
  current: current,
  cover: 'https://i0.hdslb.com/$cid.jpg',
  duration: 100,
  pubdate: 1700000000,
  views: 12000,
  danmaku: 34,
);

/// A one-part video [bvid] in a 合集 of two sections: 第一集 and 第二集, then 番外.
String seasonView(String bvid, int cid) =>
    '{"code":0,"data":{"bvid":"$bvid","aid":2,"title":"合集里的视频",'
    '"owner":{"mid":1,"name":"UP"},"pages":[{"cid":$cid,"page":1,"part":"","duration":100}],'
    '"ugc_season":{"id":1,"title":"合集","sections":['
    '{"id":1,"title":"正片","episodes":[${_episode('BV1AA411a1aa', 1001, '第一集')},${_episode('BV1BB411b1bb', 1002, '第二集')}]},'
    '{"id":2,"title":"特别篇","episodes":[${_episode('BV1CC411c1cc', 1003, '番外')}]}]}}}';

/// The app's controller, telling what the sessions said of the background.
final class HeardController extends PlaybackController {
  HeardController({
    required super.client,
    required super.engine,
    required super.player,
    super.clock,
    super.now,
    super.startTimer,
    super.logger,
  });

  final inBackgroundHeard = <bool>[];

  @override
  set inBackground(bool value) {
    inBackgroundHeard.add(value);
    super.inBackground = value;
  }
}

final class FakePeriodic {
  final ticks = <void Function()>[];
  final timers = <FakeTimer>[];

  Timer start(Duration period, void Function() tick) {
    final timer = FakeTimer(period, tick);
    ticks.add(tick);
    timers.add(timer);
    return timer;
  }

  void tick() {
    for (var i = 0; i < timers.length; i++) {
      if (timers[i].isActive) ticks[i]();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late CannedHttp http;
  late FakeEngine engine;
  late FakePlayer player;
  late ManualClock time;
  late FakePeriodic periodic;
  late FakeTimers timers;
  late PlayerPrefs prefs;
  late List<String> opened;
  late List<bool> followedOpens;
  late List<double> seeks;
  late PlaybackController controller;
  late Set<String> refused;
  late MemorySink logs;
  late bool loggedIn;
  late bool vip;
  late int logins;
  final sessions = <PagePlayerSession>[];
  final controllers = <PlaybackController>[];

  setUp(() {
    http = Canned.http()
      ..routes[relatedPath] = (200, related)
      ..routes[watchLaterPath] = (200, '{"code":0,"message":"0"}');
    engine = FakeEngine();
    player = FakePlayer();
    time = ManualClock(10000);
    periodic = FakePeriodic();
    timers = FakeTimers();
    prefs = PlayerPrefs.memory();
    opened = [];
    followedOpens = [];
    seeks = [];
    refused = {};
    logs = MemorySink();
    loggedIn = true;
    vip = false;
    logins = 0;
  });

  tearDown(() {
    for (final session in sessions) {
      session.dispose();
    }
    sessions.clear();
    for (final controller in controllers) {
      controller.dispose();
    }
    controllers.clear();
  });

  PlaybackController makeController() {
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    final logger = Logger(session: 'test');
    final client = BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger);
    controller = HeardController(
      client: client,
      engine: engine,
      player: RefusingPlayer(player, refused),
      clock: time.clock,
      now: () => now,
      startTimer: FakeTimers().start,
      logger: logger,
    );
    controllers.add(controller);
    return controller;
  }

  /// A session as the video page makes it: `open` plays on the same controller. [on] is a controller another page's
  /// session already has; [onSeeked] hears the seeks the page's watch reports would, else [seeks] keeps them.
  PagePlayerSession makeSession({
    PlaybackController? on,
    void Function(double seconds)? onSeeked,
    CoverFile? coverFile,
  }) {
    final controller = on ?? makeController();
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    final session = PagePlayerSession(
      controller: controller,
      client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now),
      open: (bvid, {cid, followed = false}) {
        opened.add('$bvid ${cid ?? '-'}');
        followedOpens.add(followed);
        unawaited(controller.openVideo(bvid, cid: cid));
      },
      isVip: () => vip,
      isLoggedIn: () => loggedIn,
      requestLogin: () => logins += 1,
      onSeeked: onSeeked ?? seeks.add,
      prefs: prefs,
      coverFile: coverFile,
      clock: time.clock,
      periodic: periodic.start,
      startTimer: timers.start,
      logger: Logger(session: 'test')..add(logs),
    );
    sessions.add(session);
    return session;
  }

  void playing() {
    player.emit(const StatusChanged(PlayerStatus.playing));
    player.emit(const DurationChanged(712));
  }

  Future<void> ended() async {
    player.emit(const StatusChanged(PlayerStatus.ended));
    await settle();
  }

  int pauses() => player.calls.where((call) => call == 'pause').length;

  List<String> callsAfterLastLoad() => player.calls.sublist(player.calls.lastIndexWhere((c) => c.startsWith('load')));

  test('the chosen rate plays the next part too, and a new page starts at 1×', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    await session.setRate(1.5);
    expect(player.calls.last, 'rate 1.5');
    session.playEpisode(session.episodes[1]);
    await settle();
    expect(controller.page?.cid, p2);
    expect(callsAfterLastLoad(), contains('rate 1.5'), reason: 'applied after the load');
    expect(session.rate, 1.5);

    session.dispose();
    sessions.remove(session);
    final next = PagePlayerSession(
      controller: controller,
      client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies)),
      open: (_, {cid, followed = false}) {},
      isVip: () => false,
      isLoggedIn: () => true,
      requestLogin: () {},
      prefs: prefs,
    );
    sessions.add(next);
    expect(next.rate, 1);
  });

  test('hold to speed up plays at 2× without changing the rate, then goes back', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    await session.setRate(1.25);
    var notified = 0;
    session.addListener(() => notified++);
    session.speedUp(true);
    expect(player.calls.last, 'rate 2.0');
    expect(session.speedingUp, isTrue);
    expect(session.rate, 1.25);
    session.speedUp(false);
    expect(player.calls.last, 'rate 1.25');
    expect(session.speedingUp, isFalse);
    expect(notified, 2);
  });

  test(
    'a hold only changes the rate of the player: no pause, play, seek or load; the engine just hears the rate',
    () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      player.emit(PositionChanged(seconds: 0.2, hostMs: time.clock.nowMs(), rate: 1));
      await settle();
      player.calls.clear();
      final prepares = engine.prepared.length;
      final releases = engine.released.length;
      final hints = engine.hints.length;
      final drops = engine.cacheDrops;

      session.speedUp(true);
      // As AVPlayer reports a rate change: the rate, then readings at it.
      player.emit(const RateChanged(2));
      time.advance(600);
      player.emit(PositionChanged(seconds: 1.4, hostMs: time.clock.nowMs(), rate: 2));
      await settle();
      session.speedUp(false);
      player.emit(const RateChanged(1));
      time.advance(600);
      player.emit(PositionChanged(seconds: 2.0, hostMs: time.clock.nowMs(), rate: 1));
      await settle();

      expect(player.calls, ['rate 2.0', 'rate 1.0']);
      expect(engine.prepared, hasLength(prepares));
      expect(engine.released, hasLength(releases));
      expect(engine.hints, hasLength(hints));
      expect(engine.cacheDrops, drops);
      expect(engine.stalls, isEmpty);
      expect(engine.playheads.map((playhead) => playhead.rate), containsAllInOrder([2.0, 1.0]));
      expect(controller.rate, 1);
      expect(controller.phase, PlaybackPhase.playing);
    },
  );

  test('fit and mirroring reach the player and stay for the next load; fit is saved', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    await session.setFit(FitMode.fill);
    await session.setMirrored(true);
    expect(prefs.fit, FitMode.fill);
    await controller.openVideo(bv, cid: p2);
    await settle();
    expect(callsAfterLastLoad(), containsAll(['fit fill', 'mirrored true']));
  });

  group('at the end', () {
    test('单集循环 plays the same part again from 0', () async {
      final session = makeSession()..setLoop(LoopMode.single);
      await controller.openVideo(bv, cid: p1);
      playing();
      player.calls.clear();
      await ended();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
      expect(opened, isEmpty);
      expect(session.ended, isFalse);
    });

    test('自动连播 opens the next part through the page', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      expect(session.next, const Episode(bvid: bv, cid: p2, title: 'P2 第二集', current: false, duration: 100));
      playing();
      await ended();
      expect(opened, ['$bv $p2']);
      expect(followedOpens, [true], reason: 'nobody asked for it, which its watch reports say');
      expect(controller.page?.cid, p2);
    });

    test('without 自动连播 or a loop, the end screen shows', () async {
      final session = makeSession()..setAutoplayNext(false);
      await controller.openVideo(bv, cid: p1);
      playing();
      var notified = 0;
      session.addListener(() => notified++);
      await ended();
      expect(opened, isEmpty);
      expect(session.ended, isTrue);
      expect(notified, greaterThan(0));
    });

    test('the last part with nothing after it ends', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p2);
      expect(session.next, isNull);
      playing();
      await ended();
      expect(opened, isEmpty);
      expect(session.ended, isTrue);
    });

    test('列表循环 wraps from the last part to the first', () async {
      final session = makeSession()..setLoop(LoopMode.list);
      await controller.openVideo(bv, cid: p2);
      expect(session.next?.cid, p1);
      playing();
      await ended();
      expect(opened, ['$bv $p1']);
    });

    test('列表循环 wraps a 合集 from its last episode to its first', () async {
      http.routes[Canned.signedViewPath] = (200, seasonView('BV1CC411c1cc', 1003));
      makeSession().setLoop(LoopMode.list);
      await controller.openVideo('BV1CC411c1cc');
      playing();
      await ended();
      expect(opened, ['BV1AA411a1aa 1001']);
    });

    test('replay after the end screen plays from 0, and togglePlay does the same', () async {
      final session = makeSession()..setAutoplayNext(false);
      await controller.openVideo(bv, cid: p2);
      playing();
      await ended();
      expect(session.ended, isTrue);
      player.calls.clear();
      session.togglePlay();
      await settle();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
      expect(session.ended, isFalse);
    });
  });

  group('in 竖屏 (loopsAtEnd)', () {
    test('with 自动连播 on and a next part, the end plays the same part again from 0', () async {
      final session = makeSession()..loopsAtEnd = true;
      await controller.openVideo(bv, cid: p1);
      expect(session.next?.cid, p2);
      playing();
      player.calls.clear();
      await ended();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
      expect(opened, isEmpty);
      expect(controller.page?.cid, p1);
      expect(session.ended, isFalse);
      expect(seeks, [0], reason: 'the page hears the jump to 0, as 单集循环 tells it');
      expect(logs.events.map((event) => event.msg), contains('vertical loop'));
    });

    test('with 自动连播 and the loop off, the last part plays again instead of the end screen, every time', () async {
      final session = makeSession()
        ..setAutoplayNext(false)
        ..loopsAtEnd = true;
      expect(session.loop, LoopMode.off);
      await controller.openVideo(bv, cid: p2);
      playing();
      player.calls.clear();
      await ended();
      playing();
      await ended();
      expect(player.calls.where((call) => call == 'seek 0.0 precise'), hasLength(2));
      expect(session.ended, isFalse);
      expect(opened, isEmpty);
    });

    test('列表循环 and a 合集\'s next episode give way to it too', () async {
      http.routes[Canned.signedViewPath] = (200, seasonView('BV1AA411a1aa', 1001));
      final session = makeSession()
        ..setLoop(LoopMode.list)
        ..loopsAtEnd = true;
      await controller.openVideo('BV1AA411a1aa');
      expect(session.next?.bvid, 'BV1BB411b1bb');
      playing();
      player.calls.clear();
      await ended();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
      expect(opened, isEmpty);
    });

    test('out of 竖屏 again, the end follows 自动连播 and shows the end screen as before', () async {
      final session = makeSession()
        ..loopsAtEnd = true
        ..loopsAtEnd = false;
      await controller.openVideo(bv, cid: p1);
      playing();
      await ended();
      expect(opened, ['$bv $p2']);
      expect(controller.page?.cid, p2);

      session.setAutoplayNext(false);
      playing();
      player.calls.clear();
      await ended();
      expect(session.ended, isTrue);
      expect(player.calls, isNot(contains('seek 0.0 precise')));
      expect(logs.events.map((event) => event.msg), isNot(contains('vertical loop')));
    });

    test('turned on over the end screen, it plays again from 0 at once; otherwise turning it does nothing', () async {
      final session = makeSession()..setAutoplayNext(false);
      await controller.openVideo(bv, cid: p2);
      playing();
      await ended();
      expect(session.ended, isTrue);
      player.calls.clear();
      session.loopsAtEnd = false;
      await settle();
      expect(player.calls, isEmpty);
      expect(session.ended, isTrue);

      session.loopsAtEnd = true;
      await settle();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
      expect(session.ended, isFalse);
      expect(seeks, [0]);

      player.calls.clear();
      session.loopsAtEnd = false;
      session.loopsAtEnd = true;
      await settle();
      expect(player.calls, isEmpty, reason: 'playing, nothing restarts');
    });

    test('a covered page turned on over its end screen plays nothing', () async {
      final session = makeSession()..setAutoplayNext(false);
      await controller.openVideo(bv, cid: p2);
      playing();
      await ended();
      session.active = false;
      player.calls.clear();
      session.loopsAtEnd = true;
      await settle();
      expect(player.calls, isEmpty);
      expect(session.ended, isTrue);
    });

    test('in the background it starts over too: with 后台听视频 off, paused by the background check without picture in '
        'picture, playing on in it', () async {
      prefs.backgroundListen = false;
      final session = makeSession()..loopsAtEnd = true;
      await controller.openVideo(bv, cid: p1);
      playing();
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      player.calls.clear();
      await ended();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
      expect(opened, isEmpty);
      player.emit(const StatusChanged(PlayerStatus.playing));
      timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
      expect(player.calls.skip(player.calls.length - 2), ['pause', 'now playing null']);

      session.didChangeAppLifecycleState(AppLifecycleState.resumed);
      player.emit(const StatusChanged(PlayerStatus.playing));
      player.emit(const PictureInPictureChanged(true));
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      player.calls.clear();
      await ended();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
      player.emit(const StatusChanged(PlayerStatus.playing));
      timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
      expect(player.calls, isNot(contains('pause')));
      expect(opened, isEmpty);
    });

    test('the watch reports go on over the loop: the end, 0, then every 15 s again', () async {
      http.routes[heartbeatPath] = (200, '{"code":0,"message":"0"}');
      final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
      WatchReporter? reporter;
      makeSession(onSeeked: (seconds) => reporter?.seeked(seconds)).loopsAtEnd = true;
      final opening = controller.openVideo(bv, cid: p1);
      reporter = WatchReporter(
        controller: controller,
        client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now),
        loggedIn: () => true,
      );
      await opening;
      void position(double seconds) {
        time.advance(PlaybackClock.jumpSettleMs);
        player.emit(PositionChanged(seconds: seconds, hostMs: time.clock.nowMs(), rate: 1));
      }

      playing();
      position(16);
      await ended();
      player.emit(const StatusChanged(PlayerStatus.playing));
      position(5);
      position(16);
      await ended();
      await reporter.leave();
      final played = [
        for (final request in http.to(heartbeatPath)) Uri.splitQueryString(utf8.decode(request.body!))['played_time'],
      ];
      expect(played, ['0', '16', '-1', '0', '16', '-1', '0', '0'], reason: 'the last is leaving, back at 0');
    });
  });

  test('a one-part video in a 合集: 选集 lists its section and 自动连播 plays the next episode', () async {
    http.routes[Canned.signedViewPath] = (200, seasonView('BV1AA411a1aa', 1001));
    final session = makeSession();
    await controller.openVideo('BV1AA411a1aa');
    expect(session.episodesAreParts, isFalse);
    expect(session.episodes, [
      _seasonEpisode('BV1AA411a1aa', 1001, '第一集', current: true),
      _seasonEpisode('BV1BB411b1bb', 1002, '第二集', current: false),
    ]);
    expect(session.next, _seasonEpisode('BV1BB411b1bb', 1002, '第二集', current: false));
    expect(session.title, '合集里的视频');
    playing();
    await ended();
    expect(opened, ['BV1BB411b1bb 1002']);
  });

  test('a video in parts lists its parts as P1 name, titles with the part and shares with ?p', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p2);
    expect(session.episodesAreParts, isTrue);
    expect(session.episodes.map((e) => (e.title, e.current, e.duration)), [
      ('P1 第一集', false, 712),
      ('P2 第二集', true, 100),
    ]);
    expect(session.episodes.map((e) => e.cover), [null, null], reason: 'parts have no cover of their own');
    expect(session.title, '第二集');
    expect(session.shareLink.toString(), 'https://www.bilibili.com/video/$bv?p=2');
    await controller.openVideo(bv, cid: p1);
    expect(session.shareLink.toString(), 'https://www.bilibili.com/video/$bv');
  });

  group('in the background with 后台听视频 off', () {
    setUp(() => prefs.backgroundListen = false);

    test('without picture in picture the player pauses; with it, it plays on', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      player.calls.clear();
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
      expect(player.calls, ['pause', 'now playing null'], reason: 'nothing on the lock screen may play it');

      session.didChangeAppLifecycleState(AppLifecycleState.resumed);
      player.emit(const StatusChanged(PlayerStatus.playing));
      player.emit(const PictureInPictureChanged(true));
      player.calls.clear();
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
      expect(player.calls, isEmpty);
    });

    test('autoplay is skipped without picture in picture', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      await ended();
      expect(opened, isEmpty);
      expect(session.ended, isTrue);
    });

    test('with picture in picture autoplay goes on', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      player.emit(const PictureInPictureChanged(true));
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      await ended();
      expect(opened, ['$bv $p2']);
    });
  });

  group('后台听视频 (on by default)', () {
    test("the player's policy is applied at the start, by the switch, and at every inactive", () async {
      final session = makeSession();
      expect(player.calls, contains('background true'));
      player.calls.clear();
      session.setBackgroundListen(false);
      expect(player.calls, ['background false']);
      expect(prefs.backgroundListen, isFalse);

      // 设置's row, while the page was covered.
      prefs.backgroundListen = true;
      player.calls.clear();
      session.didChangeAppLifecycleState(AppLifecycleState.inactive);
      expect(player.calls, ['background true'], reason: 'iOS reads the policy as the app leaves');
      session
        ..didChangeAppLifecycleState(AppLifecycleState.hidden)
        ..didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(player.calls, ['background true']);
    });

    test('nothing pauses in the background; each change is logged with what decided it', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      player.calls.clear();
      session
        ..didChangeAppLifecycleState(AppLifecycleState.inactive)
        ..didChangeAppLifecycleState(AppLifecycleState.hidden)
        ..didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(timers.activeWith(PagePlayerSession.backgroundGrace), isNull);
      player.emit(const StatusChanged(PlayerStatus.buffering));
      player.emit(const StatusChanged(PlayerStatus.playing));
      expect(player.calls, isNot(contains('pause')));
      final lines = [
        for (final event in logs.events)
          if (event.msg == 'lifecycle') event.f.map((key, value) => MapEntry(key, value.toJson())),
      ];
      expect(lines.map((line) => line['state']), ['inactive', 'hidden', 'paused']);
      expect(lines.last, {
        'state': 'paused',
        'active': true,
        'wantsPlay': true,
        'pictureInPicture': false,
        'backgroundListen': true,
      });
    });

    test('the controller hears when the app is in the background', () async {
      final session = makeSession();
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        session.didChangeAppLifecycleState(state);
      }
      expect((controller as HeardController).inBackgroundHeard, [false, true, false]);
    });
  });

  group('后台连播 (on by default)', () {
    test('a part ending in the background opens the next on the same controller, 自动连播 off or not', () async {
      final session = makeSession()..setAutoplayNext(false);
      await controller.openVideo(bv, cid: p1);
      playing();
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      await ended();
      expect(opened, ['$bv $p2']);
      expect(followedOpens, [true]);
      expect(controller.page?.cid, p2);
      expect(player.loaded?.autoplay, isTrue);
      expect(session.ended, isFalse);
      expect(logs.events.map((event) => event.msg), contains('background autoplay'));
    });

    test("a 合集's next episode plays too", () async {
      http.routes[Canned.signedViewPath] = (200, seasonView('BV1AA411a1aa', 1001));
      makeSession().setAutoplayNext(false);
      await controller.openVideo('BV1AA411a1aa');
      playing();
      sessions.single.didChangeAppLifecycleState(AppLifecycleState.paused);
      await ended();
      expect(opened, ['BV1BB411b1bb 1002']);
    });

    test('after the last part the first related video plays; in front the end screen shows as before', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p2);
      await settle();
      playing();
      await ended();
      expect(opened, isEmpty, reason: 'in front, 自动连播 has nothing after the last part');
      expect(session.ended, isTrue);

      await session.replay();
      playing();
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      await ended();
      expect(opened, ['BV1EF411e9oF -']);
      expect(followedOpens, [true]);
      expect(session.ended, isFalse);
    });

    for (final (name, answer) in [('answered empty', (200, '{"code":0,"data":[]}')), ('failed', (500, ''))]) {
      test('after the last part with the related videos $name, it ends and opens nothing', () async {
        http.routes[relatedPath] = answer;
        final session = makeSession();
        await controller.openVideo(bv, cid: p2);
        await settle();
        playing();
        session.didChangeAppLifecycleState(AppLifecycleState.paused);
        await ended();
        expect(opened, isEmpty);
        expect(session.ended, isTrue);
      });
    }

    test(
      'after the last part with the related videos still on their way, it ends; their answer opens nothing',
      () async {
        final gate = http.gates[relatedPath] = Completer<void>();
        final session = makeSession();
        await controller.openVideo(bv, cid: p2);
        await settle();
        playing();
        session.didChangeAppLifecycleState(AppLifecycleState.paused);
        await ended();
        expect(opened, isEmpty);
        expect(session.ended, isTrue);
        gate.complete();
        await settle();
        expect(session.related, isNotEmpty);
        expect(opened, isEmpty);
      },
    );

    test('单集循环 still plays the same part again', () async {
      makeSession().setLoop(LoopMode.single);
      await controller.openVideo(bv, cid: p1);
      playing();
      sessions.single.didChangeAppLifecycleState(AppLifecycleState.paused);
      player.calls.clear();
      await ended();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
      expect(opened, isEmpty);
    });

    for (final (name, change) in [
      ('后台连播 off', (PlayerPrefs saved) => saved.backgroundNext = false),
      ('后台听视频 off', (PlayerPrefs saved) => saved.backgroundListen = false),
    ]) {
      test('with $name the end screen shows, the next part skipped', () async {
        change(prefs);
        final session = makeSession();
        await controller.openVideo(bv, cid: p1);
        await settle();
        playing();
        session.didChangeAppLifecycleState(AppLifecycleState.paused);
        await ended();
        expect(opened, isEmpty);
        expect(session.ended, isTrue);
        expect(logs.events.map((event) => event.msg), contains('autoplay skipped in the background'));
      });
    }
  });

  group('the lock screen', () {
    const cover = 'http://i0.hdslb.com/bfs/archive/cover.jpg';
    late List<String> coversAsked;
    late CoverFile coverFile;

    setUp(() {
      http.routes[Canned.signedViewPath] = (200, Canned.view.replaceFirst('"title"', '"pic":"$cover","title"'));
      coversAsked = [];
      coverFile = (url) async {
        coversAsked.add(url);
        return 'covers/one.jpg';
      };
    });

    List<String> lockScreen() => [
      for (final call in player.calls)
        if (call.startsWith('now playing')) call,
    ];

    const shown = NowPlayingInfo(
      title: '测试视频',
      artist: 'UP主',
      artworkPath: 'covers/one.jpg',
      hasPrevious: true,
      hasNext: true,
    );

    test("shows the page's video once it plays: its title, uploader, cover file and both skips; told again for the "
        'next part and as play starts again; cleared when the player lets it go', () async {
      final session = makeSession(coverFile: coverFile);
      await controller.openVideo(bv, cid: p1);
      await settle();
      expect(lockScreen(), isEmpty, reason: 'not before it plays');
      playing();
      await settle();
      expect(coversAsked, ['https://i1.hdslb.com/bfs/archive/cover.jpg']);
      expect(player.nowPlaying, shown);

      player.calls.clear();
      player.emit(const StatusChanged(PlayerStatus.paused));
      expect(lockScreen(), isEmpty, reason: 'paused on the page shown, it keeps the lock screen');
      player.emit(const StatusChanged(PlayerStatus.playing));
      expect(lockScreen(), ['now playing 测试视频'], reason: 'taken back from any other page');

      player.calls.clear();
      session.playEpisode(session.episodes[1]);
      await settle();
      expect(lockScreen(), ['now playing 测试视频'], reason: 'P2, its ⏭ the related video');
      expect(player.nowPlaying, shown);
      expect(coversAsked, hasLength(1), reason: 'the same cover');

      // As PagePlayback closes a page left playing.
      playing();
      player.calls.clear();
      session.active = false;
      expect(lockScreen(), isEmpty);
      controller.close();
      await settle();
      expect(player.calls.last, 'now playing null');
      expect(player.nowPlaying, isNull);
    });

    test(
      '⏭ is off on the last part without related videos; the cover is left out when its file cannot be had',
      () async {
        http.routes[relatedPath] = (200, '{"code":0,"data":[]}');
        makeSession(coverFile: (url) async => throw const FileSystemException('gone'));
        await controller.openVideo(bv, cid: p2);
        playing();
        await settle();
        expect(
          player.nowPlaying,
          const NowPlayingInfo(title: '测试视频', artist: 'UP主', hasPrevious: true, hasNext: false),
        );
        final failed = logs.events.where((event) => event.msg == 'now playing cover failed');
        expect(failed.length, inInclusiveRange(1, 2), reason: 'asked once more at the next update');
        expect(failed.map((event) => event.f['error']?.toJson()).toSet(), {'FileSystemException'});
      },
    );

    test(
      'a covered page keeps it only while its video plays, and shown again paused leaves it to the others',
      () async {
        final session = makeSession(coverFile: coverFile);
        await controller.openVideo(bv, cid: p1);
        playing();
        await settle();
        player.calls.clear();
        session.active = false;
        expect(lockScreen(), isEmpty);
        player.emit(const StatusChanged(PlayerStatus.paused));
        expect(lockScreen(), ['now playing null']);

        player.calls.clear();
        session.active = true;
        await settle();
        expect(lockScreen(), isEmpty, reason: 'another page may have it, playing in the small window');
        player.emit(const StatusChanged(PlayerStatus.playing));
        expect(lockScreen(), ['now playing 测试视频']);
      },
    );

    test("推荐's card never sets it; the page that takes the card over does", () async {
      final session = makeSession(coverFile: coverFile)..active = false;
      await controller.openVideo(bv, cid: p1);
      playing();
      await settle();
      expect(lockScreen(), isEmpty);
      session.active = true;
      await settle();
      expect(player.nowPlaying, shown);
    });

    test('a session let go while it has the lock screen clears it', () async {
      final session = makeSession(coverFile: coverFile);
      await controller.openVideo(bv, cid: p1);
      playing();
      await settle();
      session.dispose();
      sessions.remove(session);
      expect(player.calls.last, 'now playing null');
    });

    test('its buttons: ▶ and ❚❚ as the page\'s, seeks the page hears, ▶▶ as ⏭ then the related video, ◀◀ to the '
        'part before or the start', () async {
      makeSession(coverFile: coverFile);
      await controller.openVideo(bv, cid: p1);
      await settle();
      playing();
      await settle();
      Future<void> press(RemoteCommandKind kind, {double? seconds}) async {
        player.emit(RemoteCommand(kind, seconds: seconds));
        await settle();
      }

      player.calls.clear();
      await press(RemoteCommandKind.play);
      expect(player.calls, isEmpty, reason: 'already playing');
      await press(RemoteCommandKind.pause);
      expect(player.calls, ['pause']);
      player.emit(const StatusChanged(PlayerStatus.paused));
      player.calls.clear();
      await press(RemoteCommandKind.pause);
      expect(player.calls, isEmpty);
      await press(RemoteCommandKind.toggle);
      expect(player.calls, ['play']);
      player.emit(const StatusChanged(PlayerStatus.playing));

      player.calls.clear();
      await press(RemoteCommandKind.seek, seconds: 30);
      expect(player.calls, ['seek 30.0']);
      expect(seeks, [30]);

      player.calls.clear();
      await press(RemoteCommandKind.previous);
      expect(player.calls, ['seek 0.0'], reason: 'P1 has nothing before it');
      expect(seeks, [30, 0]);

      await press(RemoteCommandKind.next);
      expect(opened, ['$bv $p2']);
      playing();
      await press(RemoteCommandKind.previous);
      expect(opened, ['$bv $p2', '$bv $p1']);
      playing();
      await press(RemoteCommandKind.next);
      playing();
      await press(RemoteCommandKind.next);
      expect(opened.last, 'BV1EF411e9oF -', reason: 'after the last part, the related video');
      expect(followedOpens, everyElement(isFalse), reason: 'the lock screen\'s buttons are the user asking');
    });

    test("the app's cover file is the picture cache's copy, once written; else why there is none", () async {
      const url = 'https://i1.hdslb.com/bfs/archive/cover.jpg';
      Future<String?> missing(String url) async {
        try {
          await cachedCoverFile(url);
          return null;
        } on CoverMissing catch (missing) {
          return missing.reason;
        }
      }

      expect(await missing(url), 'no cache');
      final folder = await Directory.systemTemp.createTemp('covers');
      addTearDown(() => folder.delete(recursive: true));
      final saved = ImageDiskCache.shared;
      addTearDown(() => ImageDiskCache.shared = saved);
      var answer = [1, 2, 3];
      final cache = ImageDiskCache.shared = ImageDiskCache(
        folder: folder.path,
        fetch: (url, headers) async => Uint8List.fromList(answer),
      );
      final path = await cachedCoverFile(url);
      expect(await File(path).readAsBytes(), [1, 2, 3], reason: 'written by the time it answers');

      answer = [];
      expect(await missing('$url?empty'), 'empty');
      answer = [4];
      // A folder where the picture's file should be: the rename into place fails.
      Directory(cache.fileOf('$url?blocked').path).createSync();
      expect(await missing('$url?blocked'), 'store failed');
    });

    test(
      'a cover with no file is logged with why, never its address, and asked once more at the next update',
      () async {
        final asked = <String>[];
        makeSession(
          coverFile: (url) async {
            asked.add(url);
            throw const CoverMissing('store failed');
          },
        );
        await controller.openVideo(bv, cid: p1);
        playing();
        await settle();
        for (var i = 0; i < 3; i++) {
          player.emit(const StatusChanged(PlayerStatus.paused));
          player.emit(const StatusChanged(PlayerStatus.playing));
          await settle();
        }
        expect(asked, hasLength(2), reason: 'once more, not on every update');
        expect(player.nowPlaying?.artworkPath, isNull);
        final lines = logs.events.where((event) => event.msg == 'now playing cover missing').toList();
        expect(lines, hasLength(2));
        expect(lines.first.f.map((key, value) => MapEntry(key, value.toJson())), {'reason': 'store failed'});
      },
    );

    test('across 后台连播 to a related video it is never cleared, then shows the new video', () async {
      final session = makeSession(coverFile: coverFile);
      await controller.openVideo(bv, cid: p2);
      await settle();
      playing();
      await settle();
      expect(player.nowPlaying, shown);
      http.routes[Canned.signedViewPath] = (
        200,
        Canned.view.replaceAll(bv, 'BV1EF411e9oF').replaceFirst('测试视频', '相关视频'),
      );
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      player.calls.clear();
      await ended();
      expect(opened, ['BV1EF411e9oF -']);
      await settle();
      playing();
      await settle();
      expect(lockScreen(), isNot(contains('now playing null')));
      expect(player.nowPlaying?.title, '相关视频');
    });

    test('two pages: the lower one, shown again beside the upper one in the small window, takes nothing until it '
        'plays; letting the upper one go clears only its own', () async {
      final lowerPlayer = player;
      final lower = makeSession(coverFile: coverFile);
      await controller.openVideo(bv, cid: p1);
      playing();
      await settle();
      expect(lowerPlayer.nowPlaying, shown);
      lower.active = false;
      lowerPlayer.emit(const StatusChanged(PlayerStatus.paused));
      expect(lowerPlayer.nowPlaying, isNull, reason: 'covered and paused');

      final upperPlayer = player = FakePlayer();
      final upper = makeSession(coverFile: coverFile);
      await controller.openVideo(bv, cid: p2);
      playing();
      await settle();
      expect(upperPlayer.nowPlaying, shown);
      upperPlayer.emit(const PictureInPictureChanged(true));
      lowerPlayer.calls.clear();
      lower.active = true;
      await settle();
      expect(lowerPlayer.calls.where((call) => call.startsWith('now playing')), isEmpty);
      expect(upperPlayer.nowPlaying, shown);

      upper.dispose();
      sessions.remove(upper);
      expect(upperPlayer.nowPlaying, isNull);
      expect(lowerPlayer.calls.where((call) => call.startsWith('now playing')), isEmpty);
      lowerPlayer.emit(const StatusChanged(PlayerStatus.playing));
      expect(lowerPlayer.nowPlaying, shown);
    });

    test(
      'a covered page ignores its buttons, even before its pause lands; one kept for the small window does not',
      () async {
        final session = makeSession(coverFile: coverFile);
        await controller.openVideo(bv, cid: p1);
        playing();
        await settle();
        session.active = false;
        player.calls.clear();
        for (final kind in RemoteCommandKind.values) {
          player.emit(RemoteCommand(kind, seconds: kind == RemoteCommandKind.seek ? 30 : null));
        }
        await settle();
        expect(opened, isEmpty);
        expect(player.calls, isEmpty);
        expect(logs.events.where((event) => event.msg == 'remote command ignored'), hasLength(6));
        player.emit(const StatusChanged(PlayerStatus.paused));
        expect(player.nowPlaying, isNull);

        // Shown again and played, then popped into the small window: still active.
        session.active = true;
        player.emit(const StatusChanged(PlayerStatus.playing));
        player.emit(const PictureInPictureChanged(true));
        session.didChangeAppLifecycleState(AppLifecycleState.paused);
        player.emit(const RemoteCommand(RemoteCommandKind.next));
        await settle();
        expect(opened, ['$bv $p2']);
      },
    );

    group('with 后台听视频 off', () {
      setUp(() => prefs.backgroundListen = false);

      /// Playing with the lock screen, then away: iOS pauses it as the app leaves, unless the small window plays it.
      Future<PagePlayerSession> inBackground({bool pictureInPicture = false}) async {
        final session = makeSession(coverFile: coverFile);
        await controller.openVideo(bv, cid: p1);
        playing();
        await settle();
        expect(player.nowPlaying, shown);
        if (pictureInPicture) player.emit(const PictureInPictureChanged(true));
        player.calls.clear();
        session
          ..didChangeAppLifecycleState(AppLifecycleState.inactive)
          ..didChangeAppLifecycleState(AppLifecycleState.hidden);
        if (!pictureInPicture) player.emit(const StatusChanged(PlayerStatus.paused));
        return session;
      }

      test('away without the small window it comes off once the grace is over, and back on return', () async {
        final session = await inBackground();
        expect(lockScreen(), isEmpty, reason: 'the small window can report its start late');
        timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
        expect(lockScreen(), ['now playing null']);
        session.didChangeAppLifecycleState(AppLifecycleState.paused);
        expect(lockScreen(), ['now playing null']);

        session.didChangeAppLifecycleState(AppLifecycleState.inactive);
        expect(lockScreen(), ['now playing null', 'now playing 测试视频']);
        expect(player.nowPlaying, shown);
      });

      test('in the small window it stays, and comes off if the window goes while away', () async {
        final session = await inBackground(pictureInPicture: true);
        timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
        expect(lockScreen(), isEmpty);
        player.emit(const PictureInPictureChanged(false));
        expect(lockScreen(), ['now playing null']);
        session.didChangeAppLifecycleState(AppLifecycleState.resumed);
        expect(player.nowPlaying, shown);
      });

      test(
        'away without the small window, no button plays it: ▶, ⏯, ⏭ and ◀◀ do nothing; ❚❚ and seeking still go',
        () async {
          await inBackground();
          Future<void> press(RemoteCommandKind kind, {double? seconds}) async {
            player.emit(RemoteCommand(kind, seconds: seconds));
            await settle();
          }

          player.calls.clear();
          for (final kind in [
            RemoteCommandKind.play,
            RemoteCommandKind.toggle,
            RemoteCommandKind.next,
            RemoteCommandKind.previous,
          ]) {
            await press(kind);
          }
          expect(player.calls, isEmpty);
          expect(opened, isEmpty);
          expect(
            logs.events
                .where((event) => event.msg == 'remote command ignored')
                .map((event) => event.f['kind']?.toJson()),
            ['play', 'toggle', 'next', 'previous'],
          );
          await press(RemoteCommandKind.seek, seconds: 30);
          expect(player.calls, ['seek 30.0']);
          player.emit(const StatusChanged(PlayerStatus.playing));
          player.calls.clear();
          await press(RemoteCommandKind.toggle);
          expect(player.calls, ['pause'], reason: 'a ⏯ that pauses');

          player.emit(const StatusChanged(PlayerStatus.paused));
          player.emit(const PictureInPictureChanged(true));
          player.calls.clear();
          await press(RemoteCommandKind.play);
          expect(player.calls, ['play'], reason: 'the small window plays on in the background');
        },
      );
    });

    test('▶ after the end plays from the start', () async {
      final session = makeSession(coverFile: coverFile)..setAutoplayNext(false);
      await controller.openVideo(bv, cid: p2);
      playing();
      await ended();
      expect(session.ended, isTrue);
      player.calls.clear();
      player.emit(const RemoteCommand(RemoteCommandKind.play));
      await settle();
      expect(player.calls, containsAllInOrder(['seek 0.0 precise', 'play']));
    });
  });

  group('an interruption', () {
    Future<void> interrupt({required bool began, bool shouldResume = false}) async {
      player.emit(AudioInterruption(began: began, shouldResume: shouldResume));
      await settle();
    }

    test('ended with the hint plays again what was playing when it began, whichever came first', () async {
      makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      player.calls.clear();
      await interrupt(began: true);
      player.emit(const StatusChanged(PlayerStatus.paused));
      await interrupt(began: false, shouldResume: true);
      expect(player.calls, ['play']);

      player.emit(const StatusChanged(PlayerStatus.playing));
      player.calls.clear();
      player.emit(const StatusChanged(PlayerStatus.paused));
      time.advance(200);
      await interrupt(began: true);
      await interrupt(began: false, shouldResume: true);
      expect(player.calls, ['play'], reason: "the player's own pause reached the page first");
    });

    test('a page covered during it stays paused when it ends: covering it decided that', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      await interrupt(began: true);
      player.emit(const StatusChanged(PlayerStatus.paused));
      session.active = false;
      player.calls.clear();
      await interrupt(began: false, shouldResume: true);
      expect(player.calls.where((call) => call == 'play'), isEmpty);
    });

    test('without the hint, or over a video already paused, nothing plays', () async {
      makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      await interrupt(began: true);
      player.emit(const StatusChanged(PlayerStatus.paused));
      player.calls.clear();
      await interrupt(began: false);
      expect(player.calls, isEmpty);

      time.advance(60000);
      await interrupt(began: true);
      await interrupt(began: false, shouldResume: true);
      expect(player.calls, isEmpty, reason: 'paused a minute before it began');
    });

    for (final (name, pause) in <(String, void Function(PagePlayerSession session))>[
      ('❚❚ on the page', (session) => session.togglePlay()),
      ("the lock screen's ❚❚", (_) => player.emit(const RemoteCommand(RemoteCommandKind.pause))),
      (
        '定时关闭',
        (session) {
          session.setSleepTimer(const Duration(minutes: 1));
          time.advance(60000);
          periodic.tick();
        },
      ),
    ]) {
      test('a pause asked by $name just before it began is not undone, landed or still on its way', () async {
        final session = makeSession();
        await controller.openVideo(bv, cid: p1);
        playing();
        await settle();
        pause(session);
        await settle();
        expect(player.calls.last, 'pause');
        player.emit(const StatusChanged(PlayerStatus.paused));
        time.advance(500);
        player.calls.clear();
        await interrupt(began: true);
        await interrupt(began: false, shouldResume: true);
        expect(player.calls, isEmpty);

        player.emit(const StatusChanged(PlayerStatus.playing));
        time.advance(5000);
        pause(session);
        await interrupt(began: true);
        player.emit(const StatusChanged(PlayerStatus.paused));
        player.calls.clear();
        await interrupt(began: false, shouldResume: true);
        expect(player.calls, isEmpty);
      });
    }

    test('a pause the page asked for, then played again, leaves the next interruption its own', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      session.togglePlay();
      player.emit(const StatusChanged(PlayerStatus.paused));
      session.togglePlay();
      player.emit(const StatusChanged(PlayerStatus.playing));
      time.advance(200);
      player.calls.clear();
      await interrupt(began: true);
      player.emit(const StatusChanged(PlayerStatus.paused));
      await interrupt(began: false, shouldResume: true);
      expect(player.calls, ['play']);
    });

    test('定时关闭 firing during it is not undone at its end', () async {
      final session = makeSession()..setSleepTimer(const Duration(minutes: 1));
      await controller.openVideo(bv, cid: p1);
      playing();
      await interrupt(began: true);
      player.emit(const StatusChanged(PlayerStatus.paused));
      time.advance(60000);
      periodic.tick();
      expect(session.sleepTimer, isNull);
      player.calls.clear();
      await interrupt(began: false, shouldResume: true);
      expect(player.calls, isNot(contains('play')));
    });

    group('with 后台听视频 off', () {
      setUp(() => prefs.backgroundListen = false);

      void away(PagePlayerSession session) => session
        ..didChangeAppLifecycleState(AppLifecycleState.inactive)
        ..didChangeAppLifecycleState(AppLifecycleState.hidden)
        ..didChangeAppLifecycleState(AppLifecycleState.paused);

      void back(PagePlayerSession session) => session
        ..didChangeAppLifecycleState(AppLifecycleState.hidden)
        ..didChangeAppLifecycleState(AppLifecycleState.inactive)
        ..didChangeAppLifecycleState(AppLifecycleState.resumed);

      /// A call while it played in front; the app went away for it, past the grace.
      Future<PagePlayerSession> calledAway() async {
        final session = makeSession();
        await controller.openVideo(bv, cid: p1);
        playing();
        await settle();
        expect(player.nowPlaying, isNotNull);
        await interrupt(began: true);
        player.emit(const StatusChanged(PlayerStatus.paused));
        away(session);
        timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
        return session;
      }

      List<String> lockScreen() => [
        for (final call in player.calls)
          if (call.startsWith('now playing')) call,
      ];

      test(
        'ending with the app still away it plays nothing; the lock screen stays for its end, then comes off',
        () async {
          await calledAway();
          expect(
            lockScreen(),
            isNot(contains('now playing null')),
            reason: 'its end goes to the lock screen\'s player',
          );
          player.calls.clear();
          await interrupt(began: false, shouldResume: true);
          expect(player.calls, ['now playing null']);
          expect(logs.events.map((event) => event.msg), contains('not resumed in the background'));
        },
      );

      test('back in front before it ends, it plays again, the lock screen kept throughout', () async {
        final session = await calledAway();
        back(session);
        await interrupt(began: false, shouldResume: true);
        expect(player.calls.last, 'play');
        expect(lockScreen(), isNot(contains('now playing null')));
      });

      test("the background check's own pause just before it began is not undone after the return", () async {
        final session = makeSession();
        await controller.openVideo(bv, cid: p1);
        playing();
        away(session);
        timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
        expect(player.calls, contains('pause'));
        player.emit(const StatusChanged(PlayerStatus.paused));
        time.advance(500);
        await interrupt(began: true);
        back(session);
        player.calls.clear();
        await interrupt(began: false, shouldResume: true);
        expect(player.calls, isNot(contains('play')));
      });

      test(
        'in the small window, a call that takes the window down while away keeps the lock screen for its end',
        () async {
          final session = makeSession();
          await controller.openVideo(bv, cid: p1);
          playing();
          player.emit(const PictureInPictureChanged(true));
          await settle();
          away(session);
          timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
          await interrupt(began: true);
          player.emit(const StatusChanged(PlayerStatus.paused));
          player.emit(const PictureInPictureChanged(false));
          await settle();
          expect(lockScreen(), isNot(contains('now playing null')));
          player.calls.clear();
          await interrupt(began: false, shouldResume: true);
          expect(player.calls, ['now playing null'], reason: 'no window, so nothing plays in the background');
        },
      );
    });
  });

  group('人像防挡', () {
    const maskUrl = 'https://upos-sz-mirrorcos.bilivideo.com/dm_mask/mask.webmask';
    String withMask(int cid) => playerInfo(lastPlayCid: p1).replaceFirst(
      '"data":{',
      '"data":{"dm_mask":{"cid":$cid,"plat":0,"fps":30,'
          '"time":7,"mask_url":"$maskUrl"},',
    );

    test('the mask of the part playing: from the player info that chose it, else its own; none until known', () async {
      http.routes[playerInfoPath] = (200, withMask(p1));
      final session = makeSession();
      await controller.openVideo(bv);
      await settle();
      expect(session.danmakuMask.value?.cid, p1);
      expect(session.danmakuMask.value?.url, Uri.parse(maskUrl));

      final gate = http.gates[playerInfoPath] = Completer<void>();
      http.routes[playerInfoPath] = (200, withMask(p2));
      final heard = <DanmakuMaskInfo?>[];
      session.danmakuMask.addListener(() => heard.add(session.danmakuMask.value));
      session.playEpisode(session.episodes[1]);
      await settle();
      expect(session.danmakuMask.value, isNull, reason: "P2's isn't known yet");
      gate.complete();
      await settle();
      expect(session.danmakuMask.value?.cid, p2);
      expect(heard.map((mask) => mask?.cid), [null, p2]);

      http.routes[playerInfoPath] = (200, playerInfo());
      await controller.openVideo(bv, cid: p1);
      await settle();
      expect(session.danmakuMask.value, isNull, reason: 'a part without one');
    });

    test('each part logs once whether it has one: present, refused with its host alone, or none', () async {
      http.routes[playerInfoPath] = (200, withMask(p1));
      final session = makeSession();
      await controller.openVideo(bv);
      await settle();
      http.routes[playerInfoPath] = (
        200,
        playerInfo().replaceFirst(
          '"data":{',
          '"data":{"dm_mask":{"cid":$p2,"mask_url":"https://masks.example.com/dm_mask/x.webmask?sign=SECRET"},',
        ),
      );
      session.playEpisode(session.episodes[1]);
      await settle();
      http.routes[playerInfoPath] = (200, playerInfo());
      await controller.openVideo(bv, cid: p1);
      await settle();
      final lines = [
        for (final event in logs.events)
          if (event.msg == 'danmaku mask info') event.f.map((key, value) => MapEntry(key, value.toJson())),
      ];
      expect(lines, [
        {'cid': p1, 'mask': 'present'},
        {'cid': p2, 'mask': 'refused', 'host': 'masks.example.com'},
        {'cid': p1, 'mask': 'none'},
      ]);
    });
  });

  test('定时关闭 counts down, pauses at zero and turns itself off', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    playing();
    session.setSleepTimer(const Duration(minutes: 1));
    expect(session.sleepTimer, const Duration(minutes: 1));
    expect(session.sleepRemaining.value, const Duration(minutes: 1));
    time.advance(30000);
    periodic.tick();
    expect(session.sleepRemaining.value, const Duration(seconds: 30));
    player.calls.clear();
    time.advance(30000);
    periodic.tick();
    expect(player.calls, ['pause']);
    expect(session.sleepTimer, isNull);
    expect(session.sleepRemaining.value, isNull);
    expect(periodic.timers.every((timer) => !timer.isActive), isTrue);

    session.setSleepTimer(const Duration(minutes: 15));
    session.setSleepTimer(null);
    expect(session.sleepRemaining.value, isNull);
    expect(periodic.timers.every((timer) => !timer.isActive), isTrue);
  });

  group('看点', () {
    test('the player info that chose the part gives its chapters; another part asks once for its own', () async {
      http.routes[playerInfoPath] = (200, playerInfo(lastPlayCid: p1));
      final session = makeSession();
      await controller.openVideo(bv);
      await settle();
      expect(http.to(playerInfoPath), hasLength(1));
      expect(session.chapters.map((c) => c.title), ['开场', '正片']);

      http.routes[playerInfoPath] = (200, playerInfo(chapter: '第二P开场'));
      session.playEpisode(session.episodes[1]);
      await settle();
      expect(http.to(playerInfoPath), hasLength(2));
      expect(http.to(playerInfoPath).last.url.queryParameters['cid'], '$p2');
      expect(session.chapters.first.title, '第二P开场');
    });

    test('a part given asks once; a failure leaves none', () async {
      http.routes[playerInfoPath] = (500, '');
      final session = makeSession();
      await controller.openVideo(bv, cid: p2);
      await settle();
      expect(http.to(playerInfoPath), hasLength(1));
      expect(session.chapters, isEmpty);
    });
  });

  test('related videos are asked for once per video, not per part', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    await settle();
    expect(session.related.single.bvid, 'BV1EF411e9oF');
    await controller.openVideo(bv, cid: p2);
    await settle();
    expect(http.to(relatedPath), hasLength(1));
    session.playRelated(session.related.single);
    expect(opened, ['BV1EF411e9oF -']);
  });

  test('related videos are asked for as the open starts, not after its view answers', () async {
    final gate = http.gates[Canned.signedViewPath] = Completer<void>();
    final controller = makeController();
    unawaited(controller.openVideo(bv));
    final session = makeSession(on: controller);
    await settle();
    expect(controller.video, isNull, reason: 'the view is still out');
    expect(http.to(relatedPath), hasLength(1));
    expect(session.related.single.bvid, 'BV1EF411e9oF');
    gate.complete();
    await settle();
    expect(controller.video?.bvid, bv);
    expect(http.to(relatedPath), hasLength(1), reason: 'the view landing asks nothing more');
    expect(session.related.single.bvid, 'BV1EF411e9oF');
  });

  test(
    'a card\'s session (set inactive as made) asks nothing at the open; released before its view, nothing at all',
    () async {
      final gate = http.gates[Canned.signedViewPath] = Completer<void>();
      final controller = makeController();
      unawaited(controller.openVideo(bv));
      final card = makeSession(on: controller)..active = false;
      await settle();
      expect(controller.video, isNull, reason: 'the view is still out');
      expect(http.to(relatedPath), isEmpty);
      card.dispose();
      sessions.remove(card);
      controller.close();
      gate.complete();
      await settle();
      expect(http.to(relatedPath), isEmpty);
    },
  );

  test('a card handed to a page before its view lands asks then; after, on its video', () async {
    final gate = http.gates[Canned.signedViewPath] = Completer<void>();
    final controller = makeController();
    unawaited(controller.openVideo(bv));
    final card = makeSession(on: controller)..active = false;
    await settle();
    card.active = true;
    await settle();
    expect(controller.video, isNull);
    expect(http.to(relatedPath), hasLength(1));
    expect(card.related.single.bvid, 'BV1EF411e9oF');
    gate.complete();
    await settle();
    expect(http.to(relatedPath), hasLength(1), reason: 'the view landing asks nothing more');
  });

  test('a card whose view lands while inactive asks once a page takes it over', () async {
    final gate = http.gates[Canned.signedViewPath] = Completer<void>();
    final controller = makeController();
    unawaited(controller.openVideo(bv));
    final card = makeSession(on: controller)..active = false;
    gate.complete();
    await settle();
    expect(controller.video?.bvid, bv);
    expect(http.to(relatedPath), isEmpty);
    card.active = true;
    await settle();
    expect(http.to(relatedPath), hasLength(1));
    expect(card.related.single.bvid, 'BV1EF411e9oF');
  });

  test('a failed related call logs its kind and code, never its text', () async {
    http.routes[relatedPath] = (200, '{"code":-352,"message":"https://api.bilibili.com/secret"}');
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    await settle();
    expect(session.related, isEmpty);
    final line = logs.events.singleWhere((event) => event.msg == 'related failed');
    final fields = line.f.map((key, value) => MapEntry(key, value.toJson()));
    expect(fields['error'], 'BiliAPIError');
    expect(fields['code'], -352);
    expect('$fields', isNot(contains('http')));
  });

  test('once its page left, the session ignores the next page\'s video', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    await settle();
    session.active = false;
    controller.close();
    http.routes[Canned.signedViewPath] = (200, seasonView('BV1AA411a1aa', 1001));
    await controller.openVideo('BV1AA411a1aa');
    await settle();
    expect(http.to(relatedPath), hasLength(1));
    expect(session.related.single.bvid, 'BV1EF411e9oF');
    playing();
    await ended();
    expect(opened, isEmpty);
  });

  group('inactive (covered by another video page, or left)', () {
    test('a page left before its video arrived follows nothing of the next page\'s', () async {
      final gate = http.gates[Canned.signedViewPath] = Completer<void>();
      final first = makeSession();
      unawaited(controller.openVideo(bv, cid: p1));
      await settle();
      first.active = false;
      controller.close();
      final second = makeSession(on: controller);
      unawaited(controller.openVideo(bv, cid: p2));
      gate.complete();
      await settle();
      expect(controller.page?.cid, p2);
      expect(http.to(relatedPath), hasLength(2), reason: 'each page asked for its related videos as its open began');
      expect(http.to(playerInfoPath), hasLength(1));
      expect(second.related.single.bvid, 'BV1EF411e9oF');
    });

    test('a covered page runs no end rules: 单集循环 seeks once when the page above ends', () async {
      final first = makeSession()..setLoop(LoopMode.single);
      await controller.openVideo(bv, cid: p1);
      playing();
      first.active = false;
      final opening = controller.openVideo(bv, cid: p2);
      final second = makeSession(on: controller);
      await opening;
      playing();
      player.calls.clear();
      await ended();
      expect(player.calls.where((call) => call == 'seek 0.0 precise'), hasLength(1));
      expect(second.ended, isFalse);
    });

    test('a covered page\'s 定时关闭 stops counting, then counts on from where it was', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      session.setSleepTimer(const Duration(minutes: 1));
      time.advance(20000);
      periodic.tick();
      session.active = false;
      player.calls.clear();
      time.advance(120000);
      periodic.tick();
      expect(player.calls, isEmpty);
      expect(session.sleepRemaining.value, const Duration(seconds: 40));
      session.active = true;
      time.advance(39000);
      periodic.tick();
      expect(session.sleepRemaining.value, const Duration(seconds: 1));
      time.advance(1000);
      periodic.tick();
      expect(player.calls, ['pause']);
    });

    test('a covered page leaves the background alone', () async {
      prefs.backgroundListen = false;
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      session.active = false;
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      expect(timers.active, isEmpty);
      session.active = true;
      player.calls.clear();
      timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
      expect(player.calls, ['pause', 'now playing null'], reason: 'active again in the background, it checks again');
    });

    test('active again, it catches up with its player at once', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      await settle();
      session.active = false;
      await controller.openVideo(bv, cid: p2);
      await settle();
      final asked = http.to(playerInfoPath).length;
      session.active = true;
      await settle();
      expect(http.to(playerInfoPath), hasLength(asked + 1), reason: "P2's 看点");
      playing();
      await ended();
      expect(session.ended, isTrue, reason: 'its end rules apply again: nothing plays after the last part');
    });
  });

  group('the end screen', () {
    test('gives way as soon as another open starts, before its video arrives', () async {
      final session = makeSession()..setAutoplayNext(false);
      await controller.openVideo(bv, cid: p1);
      playing();
      await ended();
      expect(session.ended, isTrue);
      final view = http.gates[Canned.signedViewPath] = Completer<void>();
      session.playEpisode(session.episodes[1]);
      expect(session.ended, isFalse);
      view.complete();
      await settle();

      playing();
      await ended();
      expect(session.ended, isTrue, reason: 'P2 is the last part');
      final again = http.gates[Canned.signedViewPath] = Completer<void>();
      unawaited(controller.openVideo(bv, cid: p1));
      expect(session.ended, isFalse, reason: "the page's own open");
      again.complete();
      await settle();
    });
  });

  group('backgrounded during a load with 后台听视频 off', () {
    setUp(() => prefs.backgroundListen = false);

    test('the load is paused as soon as it starts playing, once', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
      player.calls.clear();
      player.emit(const StatusChanged(PlayerStatus.buffering));
      expect(pauses(), 1);
      player.emit(const StatusChanged(PlayerStatus.paused));
      player.emit(const StatusChanged(PlayerStatus.playing));
      expect(pauses(), 1);
    });

    test('back in front first, or in picture in picture, it plays', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
      session.didChangeAppLifecycleState(AppLifecycleState.resumed);
      player.calls.clear();
      player.emit(const StatusChanged(PlayerStatus.playing));
      expect(pauses(), 0);

      await controller.openVideo(bv, cid: p2);
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
      player.emit(const PictureInPictureChanged(true));
      player.calls.clear();
      player.emit(const StatusChanged(PlayerStatus.playing));
      expect(pauses(), 0);
    });
  });

  test('isVertical: the stream\'s shape once known, the signed view\'s before, nothing of the last video', () async {
    http.routes[Canned.signedViewPath] = (
      200,
      Canned.view.replaceFirst('"pages"', '"dimension":{"width":1080,"height":1920,"rotate":0},"pages"'),
    );
    final session = makeSession();
    final playUrl = http.gates[Canned.playUrlPath] = Completer<void>();
    final opening = controller.openVideo(bv, cid: p1);
    await settle();
    expect(session.detail?.bvid, bv);
    expect(session.isVertical, isTrue, reason: 'no stream yet');
    playUrl.complete();
    await opening;
    expect(session.isVertical, isFalse, reason: 'the chosen stream is 3840×2160');
    player.emit(const SizeChanged(width: 1080, height: 1920));
    expect(session.isVertical, isTrue);

    http.routes[Canned.signedViewPath] = (200, seasonView('BV1AA411a1aa', 1001));
    final next = http.gates[Canned.playUrlPath] = Completer<void>();
    final other = controller.openVideo('BV1AA411a1aa');
    await settle();
    expect(session.video?.bvid, 'BV1AA411a1aa');
    expect(session.isVertical, isFalse);
    next.complete();
    await other;
  });

  test("layoutVertical keeps the last video's shape through an open of another, until the next one's is in", () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    player.emit(const SizeChanged(width: 1080, height: 1920));
    expect(session.layoutVertical, isTrue);

    http.routes[Canned.signedViewPath] = (200, seasonView('BV1AA411a1aa', 1001));
    final view = http.gates[Canned.signedViewPath] = Completer<void>();
    final playUrl = http.gates[Canned.playUrlPath] = Completer<void>();
    final other = controller.openVideo('BV1AA411a1aa');
    expect(session.opening, isTrue);
    expect(session.isVertical, isFalse, reason: 'nothing of the last video');
    expect(session.layoutVertical, isTrue);
    view.complete();
    await settle();
    expect(session.detail?.bvid, 'BV1AA411a1aa');
    expect(session.layoutVertical, isTrue, reason: 'its detail has no shape');
    playUrl.complete();
    await other;
    expect(session.layoutVertical, isFalse, reason: 'its stream is 3840×2160');

    player.emit(const SizeChanged(width: 1080, height: 1920));
    const wideShape = '"dimension":{"width":1920,"height":1080,"rotate":0},"pages"';
    http.routes[Canned.signedViewPath] = (200, seasonView('BV1BB411b1bb', 1002).replaceFirst('"pages"', wideShape));
    final wideStream = http.gates[Canned.playUrlPath] = Completer<void>();
    final wide = controller.openVideo('BV1BB411b1bb');
    expect(session.layoutVertical, isTrue);
    await settle();
    expect(session.opening, isTrue);
    expect(session.layoutVertical, isFalse, reason: "the next one's detail says it is wide");
    wideStream.complete();
    await wide;
  });

  String lastRate() => player.calls.lastWhere((call) => call.startsWith('rate'));

  test(
    'holding 2× through an autoplay part change plays the next part at 2×, and at the chosen rate when let go',
    () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      await session.setRate(1.5);
      playing();
      session.speedUp(true);
      expect(player.calls.last, 'rate 2.0');
      await ended();
      expect(controller.page?.cid, p2);
      playing();
      await settle();
      expect(lastRate(), 'rate 2.0', reason: 'the finger is still down');
      expect(session.speedingUp, isTrue);
      player.calls.clear();
      session.speedUp(false);
      await settle();
      expect(player.calls, ['rate 1.5']);
      expect(session.rate, 1.5);
      expect(session.speedingUp, isFalse);
    },
  );

  test('a quality reload under a held finger stays at 2×, and a reload without one keeps the chosen rate', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    await session.setRate(1.25);
    playing();
    session.speedUp(true);
    await session.setQuality(80);
    await settle();
    playing();
    await settle();
    expect(callsAfterLastLoad(), contains('rate 1.25'), reason: 'the controller puts the chosen rate back');
    expect(lastRate(), 'rate 2.0');
    session.speedUp(false);
    expect(lastRate(), 'rate 1.25');

    await session.setQuality(120);
    await settle();
    playing();
    await settle();
    expect(lastRate(), 'rate 1.25');
  });

  group('a timestamp', () {
    test('seeks and plays a paused video', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      player.emit(const StatusChanged(PlayerStatus.paused));
      player.calls.clear();
      await session.seekAndPlay(30);
      expect(player.calls, containsAllInOrder(['seek 30.0', 'play']));
    });

    test('just seeks a playing video', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      player.calls.clear();
      await session.seekAndPlay(30);
      expect(player.calls, contains('seek 30.0'));
      expect(player.calls, isNot(contains('play')));
    });

    test('after the end plays from the timestamp, not from the start', () async {
      final session = makeSession()..setAutoplayNext(false);
      await controller.openVideo(bv, cid: p2);
      playing();
      await ended();
      expect(session.ended, isTrue);
      player.calls.clear();
      await session.seekAndPlay(50);
      expect(player.calls, containsAllInOrder(['seek 50.0', 'play']));
      expect(player.calls, isNot(contains('seek 0.0 precise')));
      expect(session.ended, isFalse);
    });
  });

  group('setters', () {
    test('one the player refuses answers with its toast, keeps the old value and logs why', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      expect(await session.setRate(1.5), isNull);
      refused.addAll({'rate', 'fit', 'mirrored', 'pip'});
      expect(await session.setRate(2), '切换倍速失败');
      expect(session.rate, 1.5);
      expect(await session.setFit(FitMode.fill), '切换画面尺寸失败');
      expect(session.fit, FitMode.fit);
      expect(prefs.fit, FitMode.fit, reason: 'the next page does not start with it');
      expect(await session.setMirrored(true), '切换镜像失败');
      expect(session.mirrored, isFalse);
      expect(await session.startPictureInPicture(), '小窗播放启动失败');
      expect(
        logs.events.map((event) => event.msg),
        containsAll(['rate failed', 'fit failed', 'mirror failed', 'pip start failed']),
      );
    });

    test('a switch that throws answers with its toast', () async {
      final refusing = _RefusingController(
        client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies)),
        engine: engine,
        player: player,
      );
      controllers.add(refusing);
      final session = makeSession(on: refusing);
      expect(await session.setBtr(false), '切换 BTR 加速失败');
      expect(await session.setQuality(80), '切换清晰度失败');
      expect(await session.setCodec(VideoCodec.avc), '切换编码失败');
    });
  });

  test('稍后再看 toasts what happened', () async {
    final session = makeSession();
    expect((await session.watchLater()).message, '视频还没有加载完');
    await controller.openVideo(bv, cid: p1);
    expect((await session.watchLater()).message, '已添加至稍后再看');
    expect(http.to(watchLaterPath), hasLength(1));
    http.routes[watchLaterPath] = (200, '{"code":-412,"message":""}');
    expect((await session.watchLater()).ok, isFalse);
    expect(logins, 0);
  });

  test('稍后再看 logged out asks for the login once and sends nothing', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    loggedIn = false;
    final result = await session.watchLater();
    expect((result.message, result.ok), ('', false));
    expect(logins, 1);
    expect(http.to(watchLaterPath), isEmpty);
  });

  test('稍后再看 that Bilibili answers with -101 asks for the login instead of toasting', () async {
    final session = makeSession();
    await controller.openVideo(bv, cid: p1);
    http.routes[watchLaterPath] = (200, '{"code":-101,"message":"账号未登录"}');
    final result = await session.watchLater();
    expect((result.message, result.ok), ('', false));
    expect(logins, 1);
    expect(http.to(watchLaterPath), hasLength(1));
  });

  test('the screenshot toasts 已保存到相册, or 保存失败 when the player cannot', () async {
    final session = makeSession();
    expect(session.canCaptureFrame, isTrue);
    expect((await session.captureFrame()).message, '已保存到相册');
    session.dispose();
    sessions.remove(session);

    player = FakePlayer(capabilities: PlayerCapabilities.none);
    final without = makeSession();
    expect(without.canCaptureFrame, isFalse);
    expect(without.pictureInPictureSupported, isFalse);
    expect((await without.captureFrame()).message, '保存失败');
  });

  group('seeks', () {
    test('a committed seek holds scrubbing at the target until it lands', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      session.scrub(90);
      expect(session.position, 90);
      session.hint(95);
      expect(engine.hints.last.seconds, 95);
      final commit = session.commitSeek(100);
      expect(session.scrubbing.value, 100, reason: 'held while the seek runs');
      expect(player.calls, contains('seek 100.0'));
      await commit;
      expect(session.scrubbing.value, isNull);
      expect(controller.clock.seconds, closeTo(100, 0.01));
    });

    test('a drag begun before the seek landed keeps its own target', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      final commit = session.commitSeek(100);
      session.scrub(200);
      await commit;
      expect(session.scrubbing.value, 200);
    });

    test('a drag that ends without a seek takes its hint back', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      session.scrub(50);
      session.hint(50);
      session.cancelScrub();
      expect(session.scrubbing.value, isNull);
      expect(engine.hints.last.seconds, isNull);
    });

    test('nothing seeks before the duration is known', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      session.scrub(10);
      await session.commitSeek(10);
      expect(session.scrubbing.value, isNull);
      expect(player.calls.where((c) => c.startsWith('seek')), isEmpty);
    });

    test('a drag whose duration went away lets go of the bar and takes its hint back', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      session.scrub(50);
      session.hint(50);
      controller.duration.value = 0;
      await session.commitSeek(60);
      expect(session.scrubbing.value, isNull);
      expect(engine.hints.last.seconds, isNull);
      expect(player.calls.where((c) => c.startsWith('seek')), isEmpty);
    });

    test('a seek the player refuses is logged and lets go of the bar', () async {
      final session = makeSession();
      await controller.openVideo(bv, cid: p1);
      playing();
      refused.add('seek');
      session.scrub(90);
      await session.commitSeek(100);
      expect(session.scrubbing.value, isNull);
      expect(logs.events.map((event) => event.msg), contains('seek failed'));
    });
  });

  test('settings that Swift kept are saved and applied to the next page', () async {
    prefs.rememberDanmaku = true;
    final session = makeSession();
    session
      ..setLoop(LoopMode.list)
      ..setAutoplayNext(false)
      ..setShowStats(true)
      ..setDanmakuOn(false);
    await session.setBtr(false);
    await session.setQuality(80);
    await session.setCodec(VideoCodec.avc);
    expect(prefs.toJson(), {
      'autoplay': false,
      'loop': 'list',
      'fit': 'fit',
      'btr': false,
      'node': 'auto',
      'showStats': true,
      'danmakuOn': false,
      'coinAlsoLike': true,
      'quality': 80,
      'codec': 'avc',
      'rememberDanmaku': true,
    });

    final fresh = PlaybackController(
      client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies)),
      engine: FakeEngine(),
      player: FakePlayer(),
    );
    final next = PagePlayerSession(
      controller: fresh,
      client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies)),
      open: (_, {cid, followed = false}) {},
      isVip: () => true,
      isLoggedIn: () => true,
      requestLogin: () {},
      prefs: prefs,
    );
    sessions.add(next);
    await settle();
    expect(fresh.mode, PlaybackMode.direct);
    expect(fresh.selectedQuality, 80);
    expect(fresh.codec, VideoCodec.avc);
    expect(next.btr, isFalse);
    expect(next.isVip, isTrue);
    expect(next.loop, LoopMode.list);
    controllers.add(fresh);
  });

  group('记忆弹幕开关状态', () {
    test('off, a page starts with danmaku on and its switch never reaches the prefs', () {
      final before = prefs.toJson();
      final first = makeSession();
      expect(first.danmakuOn, isTrue);
      var heard = 0;
      first.addListener(() => heard++);
      first.setDanmakuOn(false);
      expect(first.danmakuOn, isFalse);
      expect(heard, 1);
      expect(prefs.danmakuOn, isTrue);
      expect(prefs.toJson(), before);

      final next = makeSession();
      expect(next.danmakuOn, isTrue, reason: 'another video page');
      expect(first.danmakuOn, isFalse, reason: 'each page keeps its own');
    });

    test('off, a switch saved while it was on is not where pages start, nor where an open page goes once it is on', () {
      prefs.danmakuOn = false;
      expect(PagePlayerSession.danmakuAtStart(prefs), isTrue);
      final page = makeSession();
      expect(page.danmakuOn, isTrue);
      prefs.rememberDanmaku = true;
      expect(page.danmakuOn, isTrue, reason: 'the page keeps its own until toggled');
    });

    test('on, each toggle is saved and the pages opened after start with it; a page already open keeps its own', () {
      prefs.rememberDanmaku = true;
      expect(PagePlayerSession.danmakuAtStart(prefs), isTrue);
      final first = makeSession();
      expect(first.danmakuOn, isTrue);
      first.setDanmakuOn(false);
      expect(prefs.danmakuOn, isFalse);
      expect(PagePlayerSession.danmakuAtStart(prefs), isFalse);
      final next = makeSession();
      expect(next.danmakuOn, isFalse);
      next.setDanmakuOn(true);
      expect(prefs.danmakuOn, isTrue);
      expect(first.danmakuOn, isFalse, reason: 'each page keeps its own');
    });

    test('read at each toggle: turned on during a page, its toggles from then on are saved for the next video', () {
      final page = makeSession();
      // From this video's ⋮ → 更多播放设置 → 弹幕/字幕设置.
      prefs.rememberDanmaku = true;
      page.setDanmakuOn(false);
      expect(prefs.danmakuOn, isFalse, reason: 'though the page started without it');
      expect(makeSession().danmakuOn, isFalse, reason: 'the next video opens with danmaku off');
      page.setDanmakuOn(true);
      expect(prefs.danmakuOn, isTrue);

      prefs.rememberDanmaku = false;
      page.setDanmakuOn(false);
      expect(page.danmakuOn, isFalse);
      expect(prefs.danmakuOn, isTrue, reason: 'turned off again, a toggle stays on its page');
    });

    for (final remember in [false, true]) {
      test(
        'the parts opened on the page keep its switch, and so does showing it again (记忆 ${remember ? '开' : '关'})',
        () async {
          prefs.rememberDanmaku = remember;
          final session = makeSession();
          await controller.openVideo(bv, cid: p1);
          session.setDanmakuOn(false);
          expect(prefs.danmakuOn, !remember);
          // Another page's toggle, saved while this one was covered.
          prefs.danmakuOn = true;
          session.playEpisode(session.episodes[1]);
          await settle();
          expect(controller.page?.cid, p2);
          expect(session.danmakuOn, isFalse);
          session
            ..active = false
            ..active = true;
          expect(session.danmakuOn, isFalse);
        },
      );
    }

    test("a page taking 推荐's card over starts there", () {
      prefs
        ..rememberDanmaku = true
        ..danmakuOn = false;
      final card = makeSession()
        ..holdForCard()
        ..active = false;
      expect(card.danmakuOn, isFalse);
      prefs.rememberDanmaku = false;
      card.active = true;
      expect(card.danmakuOn, isTrue);
      card.setDanmakuOn(false);
      card
        ..active = false
        ..active = true;
      expect(card.danmakuOn, isFalse, reason: 'shown again is no new start');
    });
  });

  group('优先播放HDR清晰度', () {
    late MemorySink choices;

    String hdrStream(int id, String codecs) =>
        '{"id":$id,"baseUrl":"https://upos-sz-mirrorcos.bilivideo.com/v/$id.m4s?deadline=${Canned.deadline}&upsig=a",'
        '"backupUrl":[],"bandwidth":20000000,"mimeType":"video/mp4","codecs":"$codecs","width":3840,"height":2160,'
        '"SegmentBase":{"Initialization":"0-1200","indexRange":"1201-1800"},"codecid":12}';

    setUp(() {
      final hdr = '${hdrStream(126, 'dvh1.08.07')},${hdrStream(125, 'hvc1.2.4.L153.90')}';
      http.routes[Canned.playUrlPath] = (200, Canned.playUrl().replaceFirst('"video":[', '"video":[$hdr,'));
      // 自动 on an 8K video saved this ceiling: HDR is the best below it.
      prefs.quality = 127;
      choices = MemorySink();
    });

    PlaybackController logged() {
      final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
      final logger = Logger(session: 'test')..add(choices);
      final made = controller = PlaybackController(
        client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now),
        engine: engine,
        player: player,
        clock: time.clock,
        now: () => now,
        startTimer: FakeTimers().start,
        logger: logger,
      );
      controllers.add(made);
      return made;
    }

    Iterable<Map<String, Object?>> passedOver() => choices.events
        .where((event) => event.msg == 'hdr passed over')
        .map((event) => event.f.map((key, value) => MapEntry(key, value.toJson())));

    int chosen() => engine.prepared.last.choice.video.id;

    test('on, HDR plays as before', () async {
      makeSession(on: logged());
      expect(controller.preferHdr, isTrue);
      await controller.openVideo(bv, cid: p1);
      expect(chosen(), 126);
      expect(passedOver(), isEmpty);
    });

    test('off, the page opens at the best below HDR and says what it passed over', () async {
      prefs.preferHdr = false;
      makeSession(on: logged());
      expect(controller.preferHdr, isFalse, reason: 'handed over as the page starts');
      await controller.openVideo(bv, cid: p1);
      expect(chosen(), 120);
      expect(passedOver(), [
        {'hdr': '125,126', 'quality': 120},
      ]);
    });

    test('off, a hand pick of 真彩 HDR still plays', () async {
      prefs
        ..preferHdr = false
        ..quality = 125;
      makeSession(on: logged());
      await controller.openVideo(bv, cid: p1);
      expect(chosen(), 125);
      expect(passedOver(), isEmpty);
    });

    test('each open takes it as it stands; the part playing keeps its choice', () async {
      final session = makeSession(on: logged());
      await controller.openVideo(bv, cid: p1);
      expect(chosen(), 126);
      prefs.preferHdr = false;
      expect(controller.preferHdr, isTrue, reason: 'nothing reopens for it');

      session.playEpisode(session.episodes[1]);
      await settle();
      expect(controller.page?.cid, p2);
      expect(controller.preferHdr, isFalse);
      expect(chosen(), 120);
    });

    test('自动 saves the ceiling the account may play: turned off afterwards, the next open passes HDR over', () async {
      vip = true;
      prefs.quality = null;
      final session = makeSession(on: logged());
      await controller.openVideo(bv, cid: p1);
      expect(chosen(), 120, reason: 'nothing saved: 4K');
      await session.setAutoQuality();
      await settle();
      expect(prefs.quality, 127);
      expect(chosen(), 126);
      expect(session.playingQuality, 126, reason: '清晰度 marks the stream it landed on, as when it saved that');

      prefs.preferHdr = false;
      session.playEpisode(session.episodes[1]);
      await settle();
      expect(controller.page?.cid, p2);
      expect(controller.preferHdr, isFalse);
      expect(chosen(), 120, reason: 'off, a video offering HDR opens at the best below it');
    });

    test('自动 tapped with it off saves the same ceiling: turned on afterwards, the next open reaches HDR', () async {
      vip = true;
      prefs
        ..quality = null
        ..preferHdr = false;
      final session = makeSession(on: logged());
      await controller.openVideo(bv, cid: p1);
      await session.setAutoQuality();
      await settle();
      expect(prefs.quality, 127);
      expect(chosen(), 120);

      prefs.preferHdr = true;
      session.playEpisode(session.episodes[1]);
      await settle();
      expect(chosen(), 126);
    });

    test('自动 chooses the part playing again by the pref as it stands, its ceiling already saved', () async {
      vip = true;
      final session = makeSession(on: logged());
      await controller.openVideo(bv, cid: p1);
      expect(chosen(), 126);
      prefs.preferHdr = false;
      await session.setAutoQuality();
      await settle();
      expect(prefs.quality, 127);
      expect(chosen(), 120);
      expect(controller.preferHdr, isFalse);
    });

    test('a tap on a quality still saves that quality: 杜比视界 picked with it off plays', () async {
      vip = true;
      prefs.preferHdr = false;
      final session = makeSession(on: logged());
      await controller.openVideo(bv, cid: p1);
      expect(chosen(), 120);
      await session.setQuality(126);
      await settle();
      expect(prefs.quality, 126);
      expect(chosen(), 126);
    });

    test("without 大会员 自动's ceiling is 1080P, so no 大会员 stream is chosen", () async {
      final session = makeSession(on: logged());
      await controller.openVideo(bv, cid: p1);
      await session.setAutoQuality();
      await settle();
      expect(prefs.quality, 80);
      expect(chosen(), 80);
    });

    test(
      "竖屏's next video, warmed after it changed over the page, is chosen as its open will and plays from the warm",
      () async {
        const nextBv = 'BV1Nx411c7mD';
        const nextCid = 222;
        final nextDetail = VideoDetail.fromJson({
          'bvid': nextBv,
          'aid': 2,
          'title': '下一个',
          'owner': {'mid': 3, 'name': 'UP'},
          'pages': [
            {'cid': nextCid, 'page': 1, 'part': '', 'duration': 60},
          ],
        });
        final session = makeSession(on: logged());
        await controller.openVideo(bv, cid: p1);
        await controller.warm(nextBv, cid: nextCid, detail: nextDetail);
        expect(engine.warmed.single.choice.video.id, 126);

        // 清晰度设置 over the page. Its cover drops the warm too (PagePlayback), which here is left to the ask again.
        session.active = false;
        prefs.preferHdr = false;
        session.active = true;
        expect(controller.preferHdr, isTrue, reason: 'the part playing keeps its choice');
        await controller.warm(nextBv, cid: nextCid, detail: nextDetail);
        expect(engine.warmed.map((request) => request.choice.video.id), [126, 120]);

        await controller.openVideo(nextBv, cid: nextCid);
        final load = choices.events.where((event) => event.msg == 'load').last;
        expect(load.f['warm']?.toJson(), 'hit');
        expect(controller.playing?.quality, 120);
      },
    );

    test('an offline page leaves it alone', () {
      prefs.preferHdr = false;
      final made = logged();
      final session = PagePlayerSession(
        controller: made,
        client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies)),
        open: (_, {cid, followed = false}) {},
        isVip: () => true,
        isLoggedIn: () => true,
        requestLogin: () {},
        prefs: prefs,
        playlist: _NoPlaylist(),
      );
      sessions.add(session);
      expect(made.preferHdr, isTrue);
    });
  });
}

final class _NoPlaylist extends ChangeNotifier implements SessionPlaylist {
  @override
  List<Episode> get episodes => const [];

  @override
  String? coverFileOf(int cid) => null;
}

/// A controller whose switches fail outright.
final class _RefusingController extends PlaybackController {
  _RefusingController({required super.client, required super.engine, required super.player});

  @override
  Future<void> setMode(PlaybackMode mode) => Future.error(StateError('mode refused'));

  @override
  Future<void> setQuality(int quality, {bool? preferHdr}) => Future.error(StateError('quality refused'));

  @override
  Future<void> setCodec(VideoCodec codec) => Future.error(StateError('codec refused'));
}

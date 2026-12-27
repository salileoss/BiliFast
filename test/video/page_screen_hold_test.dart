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
import 'package:bilifast/player/keep_awake.dart';
import 'package:bilifast/settings/autoplay_policy.dart';
import 'package:bilifast/video/fake_page_api.dart';
import 'package:bilifast/video/page_playback.dart';
import 'package:bilifast/video/page_session.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:bilifast/video/video_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../app/fake_keychain.dart';
import '../playback/fakes.dart';
import '../support/fake_player.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;

class _NoLogin implements LoginGate {
  @override
  Future<bool> request(BuildContext context) async => false;
}

/// The screen's hold as the page and 推荐's card drive the controller: a pause the page asks for lets go before the
/// first frame too, and a card holds nothing until a page takes it over.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<bool> sent;
  late KeepAwake awake;

  setUp(() {
    sent = [];
    awake = KeepAwake((on) async => sent.add(on));
  });

  group('the page', () {
    late CannedHttp http;
    late FakePlayer player;
    late FakeTimers timers;
    late PlayerPrefs prefs;
    late PlaybackController controller;
    late PagePlayerSession session;

    setUp(() {
      http = Canned.http();
      player = FakePlayer();
      timers = FakeTimers();
      prefs = PlayerPrefs.memory();
      final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
      final logger = Logger(session: 'test')..add(MemorySink());
      final client = BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger);
      final clock = ManualClock(10000).clock;
      controller = PlaybackController(
        client: client,
        engine: FakeEngine(),
        player: player,
        clock: clock,
        now: () => now,
        startTimer: FakeTimers().start,
        logger: logger,
        keepAwake: awake,
      );
      session = PagePlayerSession(
        controller: controller,
        client: client,
        open: (bvid, {cid, followed = false}) {},
        isVip: () => false,
        isLoggedIn: () => true,
        requestLogin: () {},
        prefs: prefs,
        clock: clock,
        startTimer: timers.start,
        logger: logger,
      );
      addTearDown(() {
        session.dispose();
        controller.dispose();
      });
    });

    test('⏸ on a slow start lets go of the screen; ▶ holds it again', () async {
      await controller.openVideo(bv, cid: p1, start: 0);
      player.emit(const StatusChanged(PlayerStatus.buffering));
      expect(awake.on, isTrue);
      session.togglePlay();
      expect(player.calls.last, 'pause');
      player.emit(const StatusChanged(PlayerStatus.paused));
      expect(awake.on, isFalse);

      session.togglePlay();
      expect(player.calls.last, 'play');
      expect(awake.on, isTrue);
      player.emit(const StatusChanged(PlayerStatus.playing));
      expect(awake.on, isTrue);
      await settle();
      expect(sent, [true, false, true]);
    });

    test('with 后台听视频 off, a load the background check pauses at its first wait lets go; back, ▶ holds again', () async {
      prefs.backgroundListen = false;
      await controller.openVideo(bv, cid: p1, start: 0);
      session.didChangeAppLifecycleState(AppLifecycleState.paused);
      timers.activeWith(PagePlayerSession.backgroundGrace)!.fire();
      expect(awake.on, isTrue, reason: 'still loading, the check watches the load');
      player.calls.clear();
      player.emit(const StatusChanged(PlayerStatus.buffering));
      expect(player.calls, contains('pause'));
      player.emit(const StatusChanged(PlayerStatus.paused));
      expect(awake.on, isFalse);

      session.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(awake.on, isFalse, reason: 'nothing plays it on return by itself');
      session.togglePlay();
      expect(player.calls.last, 'play');
      player.emit(const StatusChanged(PlayerStatus.playing));
      expect(awake.on, isTrue);
      await settle();
      expect(sent, [true, false, true]);
    });
  });

  group('推荐\'s card', () {
    late AppServices services;
    late List<FakePlayer> players;

    setUp(() {
      players = [];
      final savedPrefs = PlayerPrefs.shared;
      final savedPolicy = AutoplayPolicy.shared;
      PlayerPrefs.shared = PlayerPrefs.memory();
      AutoplayPolicy.shared = AutoplayPolicy.fixed();
      addTearDown(() {
        PlayerPrefs.shared = savedPrefs;
        AutoplayPolicy.shared = savedPolicy;
      });
    });

    Future<void> host(WidgetTester tester) async {
      final logger = Logger(session: 'test')..add(MemorySink());
      final environment = await AppEnvironment.load(
        keychain: FakeKeychain(const StoredCookies(Canned.cookies)),
        http: Canned.http(),
        logger: logger,
      );
      await environment.refreshAccount();
      final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
      final playback = AppPlayback(() async {
        final player = FakePlayer();
        players.add(player);
        return PlaybackController(
          client: environment.client,
          engine: FakeEngine(),
          player: player,
          clock: ManualClock(10000).clock,
          now: () => now,
          startTimer: FakeTimers().start,
          logger: logger,
          keepAwake: awake,
        );
      });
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

    Future<PagePlayback> card(WidgetTester tester) async {
      final card = PagePlayback(
        services: services,
        route: const VideoRoute(bvid: bv, cid: p1, start: 0),
        createSession: pageSession,
        restorePage: (_) => const SizedBox(),
        inline: true,
      )..start();
      await frames(tester);
      return card;
    }

    Future<void> closed(WidgetTester tester, PagePlayback playback) async {
      playback.close();
      await frames(tester, 4);
    }

    testWidgets('a card playing holds nothing; the page taking it over holds the screen', (tester) async {
      await host(tester);
      final playback = await card(tester);
      final player = players.single;
      player.emit(const StatusChanged(PlayerStatus.playing));
      expect(playback.controller!.phase, PlaybackPhase.playing);
      expect(awake.on, isFalse);

      playback.attach(Object(), requestLogin: () {});
      await tester.pump();
      expect(playback.inline, isFalse);
      expect(awake.on, isTrue);
      await closed(tester, playback);
      expect(awake.on, isFalse);
      expect(sent, [true, false]);
    });

    testWidgets('a card looping on 首页 holds nothing through its loops', (tester) async {
      await host(tester);
      final playback = await card(tester);
      final player = players.single;
      for (var loop = 0; loop < 3; loop++) {
        player.emit(const StatusChanged(PlayerStatus.playing));
        player.emit(const StatusChanged(PlayerStatus.ended));
        await playback.session!.replay();
        await frames(tester, 2);
      }
      player.emit(const StatusChanged(PlayerStatus.playing));
      expect(player.calls.where((call) => call == 'play'), isNotEmpty, reason: 'it looped');
      expect(awake.on, isFalse);
      await closed(tester, playback);
      expect(sent, isEmpty);
    });
  });
}

import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/device/device_controls.dart';
import 'package:bilifast/device/orientation.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player_ui/chrome_state.dart';
import 'package:bilifast/player_ui/panels/panel_controller.dart';
import 'package:bilifast/player_ui/panels/panel_layer.dart';
import 'package:bilifast/player_ui/player_ui.dart';
import 'package:bilifast/video/page_session.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:bilifast/video/player_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../playback/fakes.dart';
import '../support/fake_player.dart';
import '../support/fake_player_session.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;
const toast = '该视频暂不支持3.0X，已按2.0X播放';

/// The controller's two members, which its own tests cover, stood in for: readying counted, the fall back told here.
class _FastController extends PlaybackController {
  _FastController({
    required super.client,
    required super.engine,
    required super.player,
    super.clock,
    super.now,
    super.startTimer,
    super.logger,
  });

  int readied = 0;
  final fallBacks = StreamController<String>.broadcast();

  @override
  void readyFast() => readied++;

  @override
  Stream<String> get fastFellBack => fallBacks.stream;

  @override
  void dispose() {
    unawaited(fallBacks.close());
    super.dispose();
  }
}

/// 倍速 above 2.0X on a page: what shows the choices readies the file, and a pick that can't have it says so once a
/// part.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FastController controller;
  late PagePlayerSession session;

  void build() {
    final http = Canned.http()
      ..routes[Canned.playUrlPath] = (200, Canned.playUrl().replaceAll('"id":120', '"id":116'))
      ..routes['/x/web-interface/archive/related'] = (200, '{"code":0,"data":[]}')
      ..routes['/x/player/wbi/v2'] = (200, '{"code":0,"data":{}}');
    final time = ManualClock(10000);
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    final logger = Logger(session: 'test');
    controller = _FastController(
      client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger),
      engine: FakeEngine(),
      player: FakePlayer(
        capabilities: const PlayerCapabilities(pictureInPicture: true, frameCapture: true, fastNeedsFile: true),
      ),
      clock: time.clock,
      now: () => now,
      startTimer: FakeTimers().start,
      logger: logger,
    );
    session = PagePlayerSession(
      controller: controller,
      client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now),
      open: (bvid, {cid, followed = false}) => unawaited(controller.openVideo(bvid, cid: cid)),
      isVip: () => false,
      isLoggedIn: () => true,
      requestLogin: () {},
      prefs: PlayerPrefs.memory(),
      clock: time.clock,
      periodic: FakeTimers().start,
      startTimer: FakeTimers().start,
      logger: logger,
    );
  }

  void tearDownSession() {
    session.dispose();
    controller.dispose();
  }

  group('the session', () {
    late List<String> toasts;

    setUp(() {
      build();
      toasts = [];
      session.toasts.listen(toasts.add);
    });

    tearDown(tearDownSession);

    test('readies on the controller, and not once disposed', () {
      session.readyFast();
      expect(controller.readied, 1);
      session.dispose();
      session.readyFast();
      expect(controller.readied, 1);
    });

    test('toasts the fall back at 3.0X once a part, however many files fail', () async {
      await controller.openVideo(bv, cid: p1);
      await session.setRate(3.0);
      controller.fallBacks.add('no file');
      await settle();
      expect(toasts, [toast]);

      controller.fallBacks.add('no file');
      await settle();
      expect(toasts, [toast], reason: 'another token of the same part');
    });

    test('the next part toasts again', () async {
      await controller.openVideo(bv, cid: p1);
      await session.setRate(3.0);
      controller.fallBacks.add('no file');
      await settle();
      session.playEpisode(session.episodes[1]);
      await settle();
      expect(session.part?.cid, isNot(p1));
      controller.fallBacks.add('no file');
      await settle();
      expect(toasts, [toast, toast]);
    });

    test('says nothing once the rate is back at 2.0X or under', () async {
      await controller.openVideo(bv, cid: p1);
      await session.setRate(3.0);
      await session.setRate(2.0);
      controller.fallBacks.add('no file');
      await settle();
      expect(toasts, isEmpty);
    });

    test('a covered page says nothing, and a disposed one stops listening', () async {
      await controller.openVideo(bv, cid: p1);
      await session.setRate(3.0);
      session.active = false;
      controller.fallBacks.add('no file');
      await settle();
      expect(toasts, isEmpty);
      session.active = true;
      session.dispose();
      expect(controller.fallBacks.hasListener, isFalse);
    });
  });

  group('the panel layer', () {
    late OrientationController orientation;
    late ChromeState chrome;
    late PanelController panels;

    Future<void> mount(WidgetTester tester, PlayerSession session) async {
      orientation = OrientationController();
      chrome = ChromeState();
      panels = PanelController();
      addTearDown(() {
        panels.dispose();
        chrome.dispose();
        orientation.dispose();
      });
      final ui = PlayerUi(
        session: session,
        chrome: chrome,
        panels: panels,
        orientation: orientation,
        device: NoDeviceControls(),
        onBack: () {},
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Stack(
            children: [Positioned.fill(child: PanelLayer(ui: ui))],
          ),
        ),
      );
    }

    Future<void> open(WidgetTester tester, PlayerPanel panel) async {
      panels.open(panel);
      await tester.pumpAndSettle();
      panels.close();
      await tester.pumpAndSettle();
    }

    testWidgets('the 倍速 panel and portrait ⋮ ready the file; landscape ⋮, with no 倍速, does not', (tester) async {
      build();
      addTearDown(tearDownSession);
      await mount(tester, session);
      await open(tester, PlayerPanel.speed);
      expect(controller.readied, 1);
      await open(tester, PlayerPanel.more);
      expect(controller.readied, 2);
      await open(tester, PlayerPanel.episodes);
      expect(controller.readied, 2);

      orientation.enterLandscape();
      await tester.pumpAndSettle();
      await open(tester, PlayerPanel.more);
      expect(controller.readied, 2);
      await open(tester, PlayerPanel.speed);
      expect(controller.readied, 3);
    });

    testWidgets('shows the session\'s toast with no panel open', (tester) async {
      build();
      addTearDown(tearDownSession);
      await mount(tester, session);
      await tester.runAsync(() => session.setRate(3.0));
      controller.fallBacks.add('no file');
      await tester.pump();
      expect(find.text(toast), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text(toast), findsNothing);
    });

    testWidgets('a session that is no page\'s readies nothing and has no toast', (tester) async {
      final fake = FakePlayerSession();
      addTearDown(fake.dispose);
      await mount(tester, fake);
      await open(tester, PlayerPanel.speed);
      expect(tester.takeException(), isNull);
    });
  });
}

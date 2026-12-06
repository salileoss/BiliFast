import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player/playback_clock.dart';
import 'package:bilifast/video/page_session.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter_test/flutter_test.dart';

import '../playback/fakes.dart';
import '../support/fake_player.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;
const p2 = 137649200;

/// Hold to 2× over a 3.0X chosen on a player that needs the file above 2.0× (iOS): letting go comes back to the rate
/// the item in the player runs at, never 3× on the playlists.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late CannedHttp http;
  late FakeEngine engine;
  late FakePlayer player;
  late ManualClock time;
  late PlaybackController controller;
  late PagePlayerSession session;

  setUp(() {
    http = Canned.http()
      // 1080P60, which 3× plays as it is.
      ..routes[Canned.playUrlPath] = (200, Canned.playUrl().replaceAll('"id":120', '"id":116'))
      ..routes['/x/web-interface/archive/related'] = (200, '{"code":0,"data":[]}')
      ..routes['/x/player/wbi/v2'] = (200, '{"code":0,"data":{}}');
    engine = FakeEngine();
    player = FakePlayer(
      capabilities: const PlayerCapabilities(pictureInPicture: true, frameCapture: true, fastNeedsFile: true),
    );
    time = ManualClock(10000);
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    final logger = Logger(session: 'test');
    controller = PlaybackController(
      client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger),
      engine: engine,
      player: player,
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
  });

  tearDown(() {
    session.dispose();
    controller.dispose();
  });

  Future<void> playingAt3x() async {
    await controller.openVideo(bv, cid: p1);
    player.emit(const StatusChanged(PlayerStatus.playing));
    player.emit(const DurationChanged(712));
    time.advance(PlaybackClock.jumpSettleMs);
    player.emit(PositionChanged(seconds: 40, hostMs: time.clock.nowMs(), rate: 1));
    await session.setRate(3.0);
  }

  String lastRate() => player.calls.lastWhere((call) => call.startsWith('rate'));

  test('while the file is made: holding plays 2×, letting go stays at 2× on the playlists', () async {
    final gate = engine.fastGate = Completer<void>();
    await playingAt3x();
    expect(lastRate(), 'rate 2.0');
    session.speedUp(true);
    expect(session.speedingUp, isTrue);
    session.speedUp(false);
    expect(player.calls.last, 'rate 2.0', reason: '3× on the playlists would show keyframes only');
    expect(session.rate, 3.0);

    gate.complete();
    await settle();
    expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
    expect(lastRate(), 'rate 3.0');
  });

  test('the file landing under a held finger keeps 2× until let go, then 3×', () async {
    final gate = engine.fastGate = Completer<void>();
    await playingAt3x();
    session.speedUp(true);
    gate.complete();
    await settle();
    expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
    expect(lastRate(), 'rate 2.0', reason: 'the finger is still down');
    session.speedUp(false);
    expect(player.calls.last, 'rate 3.0');
  });

  test('on the file: holding plays 2× on the file, letting go 3×, with nothing loaded', () async {
    await playingAt3x();
    await settle();
    expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
    player.calls.clear();
    session.speedUp(true);
    session.speedUp(false);
    expect(player.calls, ['rate 2.0', 'rate 3.0']);
  });

  test('a new part under a held finger at 3.0X: 2× through the playlists and the file, 3× when let go', () async {
    await playingAt3x();
    await settle();
    session.speedUp(true);
    final gate = engine.fastGate = Completer<void>();
    session.playEpisode(session.episodes[1]);
    await settle();
    expect(controller.page?.cid, p2);
    player.emit(const StatusChanged(PlayerStatus.playing));
    await settle();
    expect(lastRate(), 'rate 2.0');
    gate.complete();
    await settle();
    expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
    expect(lastRate(), 'rate 2.0', reason: 'the finger is still down');
    session.speedUp(false);
    expect(player.calls.last, 'rate 3.0');
  });

  test('a page let go mid-hold leaves the player at the rate of its item', () async {
    final gate = engine.fastGate = Completer<void>();
    await playingAt3x();
    session.speedUp(true);
    player.calls.clear();
    session.dispose();
    expect(player.calls.where((call) => call.startsWith('rate')), ['rate 2.0']);
    gate.complete();
    await settle();
    expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
    expect(player.calls.last, 'rate 3.0');
  });
}

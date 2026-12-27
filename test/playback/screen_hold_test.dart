import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player/keep_awake.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player.dart';
import 'fakes.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;

/// The screen stays on while a video plays or is about to, and only then.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late CannedHttp http;
  late List<bool> sent;
  late KeepAwake awake;

  setUp(() {
    http = Canned.http();
    sent = [];
    awake = KeepAwake((on) async => sent.add(on));
  });

  ({PlaybackController controller, FakePlayer player}) make({bool disposeAtEnd = true}) {
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    final logger = Logger(session: 'test')..add(MemorySink());
    final player = FakePlayer();
    final controller = PlaybackController(
      client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger),
      engine: FakeEngine(),
      player: player,
      clock: ManualClock(10000).clock,
      now: () => now,
      startTimer: FakeTimers().start,
      logger: logger,
      keepAwake: awake,
    );
    if (disposeAtEnd) addTearDown(controller.dispose);
    return (controller: controller, player: player);
  }

  /// A video opened to play, its first frame shown.
  Future<({PlaybackController controller, FakePlayer player})> playing({bool disposeAtEnd = true}) async {
    final rig = make(disposeAtEnd: disposeAtEnd);
    await rig.controller.openVideo(bv, cid: p1, start: 0);
    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    expect(rig.controller.phase, PlaybackPhase.playing);
    return rig;
  }

  test('a playing video holds the screen', () async {
    await playing();
    expect(awake.on, isTrue);
    await settle();
    expect(sent, [true]);
  });

  test('a pause lets go, and playing again holds once more', () async {
    final rig = await playing();
    rig.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(awake.on, isFalse);
    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    expect(awake.on, isTrue);
    await settle();
    expect(sent, [true, false, true]);
  });

  test('buffering after playing keeps holding, with nothing sent', () async {
    final rig = await playing();
    rig.player.emit(const StatusChanged(PlayerStatus.buffering));
    expect(awake.on, isTrue);
    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    await settle();
    expect(sent, [true]);
  });

  test('a load asked to play holds before its first frame, through the start\'s pause', () async {
    final rig = make();
    http.gates[Canned.playUrlPath] = Completer<void>();
    final opening = rig.controller.openVideo(bv, cid: p1, start: 30);
    expect(awake.on, isTrue, reason: 'the view and playurl calls are part of the start');
    http.gates[Canned.playUrlPath]!.complete();
    await opening;
    expect(rig.controller.phase, PlaybackPhase.loading);
    // AVPlayer reports paused while the start's seek runs.
    rig.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(awake.on, isTrue);
    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    await settle();
    expect(sent, [true]);
  });

  test('a load asked to stay paused holds nothing, nor does one a covered page holds', () async {
    final rig = make();
    await rig.controller.openVideo(bv, cid: p1, start: 0, autoplay: false);
    rig.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(awake.on, isFalse);

    rig.controller.holdAutoplay(true);
    await rig.controller.openVideo(bv, cid: p1, start: 0);
    rig.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(awake.on, isFalse, reason: 'the held load starts paused');
    rig.controller.holdAutoplay(false);
    expect(awake.on, isFalse, reason: 'loaded paused, it plays only on ▶');
    await settle();
    expect(sent, isEmpty);
  });

  test('a covered page\'s hold lets go mid-load, and lifting it holds again before the load lands', () async {
    final rig = make();
    http.gates[Canned.playUrlPath] = Completer<void>();
    final opening = rig.controller.openVideo(bv, cid: p1, start: 0);
    expect(awake.on, isTrue);
    rig.controller.holdAutoplay(true);
    expect(awake.on, isFalse);
    rig.controller.holdAutoplay(false);
    expect(awake.on, isTrue);
    http.gates[Canned.playUrlPath]!.complete();
    await opening;
    await settle();
    expect(sent, [true, false, true]);
  });

  test('a pause the page asks for before the first frame lets go; its ▶ holds again', () async {
    final rig = make();
    await rig.controller.openVideo(bv, cid: p1, start: 0);
    rig.player.emit(const StatusChanged(PlayerStatus.buffering));
    expect(awake.on, isTrue);
    rig.controller.pauseAsked();
    expect(awake.on, isFalse);
    rig.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(awake.on, isFalse, reason: 'paused before it ever played, it stays let go');
    expect(rig.controller.loadWillPlay, isFalse);
    rig.controller.playAsked();
    expect(awake.on, isTrue);
    rig.player.emit(const StatusChanged(PlayerStatus.buffering));
    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    expect(awake.on, isTrue);
    await settle();
    expect(sent, [true, false, true]);
  });

  test('a pause asked before the load is sent loads it paused, holding nothing', () async {
    final rig = make();
    http.gates[Canned.playUrlPath] = Completer<void>();
    final opening = rig.controller.openVideo(bv, cid: p1, start: 0);
    rig.controller.pauseAsked();
    http.gates[Canned.playUrlPath]!.complete();
    await opening;
    expect(rig.player.loaded?.autoplay, isFalse);
    rig.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(awake.on, isFalse);
    await settle();
    expect(sent, [true, false]);
  });

  test('a player kept off the screen\'s hold holds nothing while it plays, and holds once switched on', () async {
    final rig = make();
    rig.controller.holdsScreen = false;
    await rig.controller.openVideo(bv, cid: p1, start: 0);
    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    expect(awake.on, isFalse);
    rig.controller.holdsScreen = true;
    expect(awake.on, isTrue);
    rig.controller.holdsScreen = false;
    expect(awake.on, isFalse);
    await settle();
    expect(sent, [true, false]);
  });

  test('a reload under the item playing keeps holding through its load', () async {
    final rig = await playing();
    await rig.controller.setQuality(80);
    await settle();
    expect(rig.player.sources, hasLength(2));
    expect(awake.on, isTrue);
    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    await settle();
    expect(sent, [true]);
  });

  test('the end lets go', () async {
    final rig = await playing();
    rig.player.emit(const StatusChanged(PlayerStatus.ended));
    expect(awake.on, isFalse);
    await settle();
    expect(sent, [true, false]);
  });

  test('a failed load lets go', () async {
    final rig = make();
    http.routes[Canned.playUrlPath] = (200, '{"code":-404,"message":"啥都木有","ttl":1}');
    final opening = rig.controller.openVideo(bv, cid: p1, start: 0);
    expect(awake.on, isTrue);
    await opening;
    expect(rig.controller.phase, PlaybackPhase.failed);
    expect(awake.on, isFalse);
    await settle();
    expect(sent, [true, false]);
  });

  test('close and dispose let go', () async {
    final first = await playing();
    first.controller.close();
    expect(awake.on, isFalse);

    final second = await playing(disposeAtEnd: false);
    expect(awake.on, isTrue);
    second.controller.dispose();
    expect(awake.on, isFalse);
    await settle();
    expect(sent, [true, false, true, false]);
  });

  test('one controller pausing leaves the screen on while another plays', () async {
    final page = await playing();
    final card = await playing();
    card.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(awake.on, isTrue, reason: 'the page still plays');
    page.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(awake.on, isFalse);
    await settle();
    expect(sent, [true, false]);
  });
}

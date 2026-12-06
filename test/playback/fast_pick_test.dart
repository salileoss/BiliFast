import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/offline/fake_offline_library.dart';
import 'package:bilifast/offline/page/offline_playback.dart';
import 'package:bilifast/playback/codec_memory.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player/playback_clock.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player.dart';
import 'fakes.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;
const p2 = 137649200;

const handOverCapabilities = PlayerCapabilities(
  pictureInPicture: true,
  frameCapture: true,
  fastNeedsFile: true,
  handOver: true,
);

String queueFile(String token, double at) => 'queue ${FakeEngine.fastOf(token)} at $at';

/// A 3.0X pick on the phone without the wait: the file's index for the stream it would play made once the open is
/// comfortable, the pick timed to the moment the player plays at it, the step's start read at a playback's priority,
/// and no switch under the small window or with the app away.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late CannedHttp http;
  late FakeEngine engine;
  late FakePlayer player;
  late ManualClock time;
  late FakeTimers timers;
  late MemorySink logs;
  late DateTime now;
  late List<PlaybackController> made;

  setUp(() {
    http = Canned.http()..routes[Canned.playUrlPath] = (200, playUrlOf([116, 80]));
    engine = FakeEngine();
    player = FakePlayer(capabilities: handOverCapabilities);
    time = ManualClock(10000);
    timers = FakeTimers();
    logs = MemorySink();
    now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    made = [];
  });

  tearDown(() {
    for (final controller in made) {
      controller.dispose();
    }
  });

  Logger logger() => Logger(session: 'test')..add(logs);

  PlaybackController make({int quality = 120}) {
    final controller = PlaybackController(
      client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger()),
      engine: engine,
      player: player,
      quality: quality,
      codecMemory: CodecMemory(),
      clock: time.clock,
      now: () => now,
      startTimer: timers.start,
      logger: logger(),
    );
    made.add(controller);
    return controller;
  }

  List<Map<String, Object?>> lines(String msg) => [
    for (final event in logs.events)
      if (event.msg == msg) {for (final MapEntry(:key, :value) in event.f.entries) key: value.toJson()},
  ];

  void at(double seconds, {double rate = 1}) {
    time.advance(PlaybackClock.jumpSettleMs);
    player.emit(PositionChanged(seconds: seconds, hostMs: time.clock.nowMs(), rate: rate));
  }

  void playing() => player.emit(const StatusChanged(PlayerStatus.playing));

  void paused() => player.emit(const StatusChanged(PlayerStatus.paused));

  void handOver(double seconds) => player.emit(HandedOver(id: player.queued?.id ?? 0, seconds: seconds, gapMs: 0));

  void pip(bool active) => player.emit(PictureInPictureChanged(active));

  /// 18 s buffered ahead of the playhead at 42 s: comfortable.
  void comfortable() => player.emit(const BufferedChanged([(start: 30, end: 60)]));

  List<int> preparedQualities() => [for (final request in engine.prepared) request.choice.video.id];

  List<int> warmedQualities() => [for (final request in engine.warmedFast) request.choice.video.id];

  Future<PlaybackController> playingAt({int quality = 120, double seconds = 42}) async {
    final controller = make(quality: quality);
    await controller.openVideo(bv, cid: p1);
    playing();
    at(seconds);
    player.calls.clear();
    return controller;
  }

  group('the file\'s index warmed from the open', () {
    test('4K60: once comfortable, the 1080P60 stream a 3.0X pick steps down to, once; the pick\'s file asked as '
        'before', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      expect(engine.warmedFast, isEmpty, reason: 'not before the load is comfortable');

      comfortable();
      expect(controller.comfortable, isTrue);
      expect(warmedQualities(), [116]);
      expect(lines('fast warm'), [
        {'to': 116, 'reason': 'comfortable'},
      ], reason: 'the step\'s stream from the first check: the answer gives the frame rate');
      final request = engine.warmedFast.single;
      expect(request.mode, PlaybackMode.btr);
      expect(request.warm, isFalse);
      expect(engine.prepared, hasLength(1), reason: 'nothing registered for it');
      expect(engine.fastAsked, isEmpty);
      await settle();
      expect(lines('fast warmed'), [
        {'to': 116, 'ms': 0},
      ]);

      at(43);
      comfortable();
      await controller.setRate(1.5);
      await controller.setRate(1.0);
      expect(engine.warmedFast, hasLength(1), reason: 'once a stream');

      await controller.setRate(3.0);
      await settle();
      expect(preparedQualities(), [120, 116]);
      expect(engine.fastAsked, ['tok2'], reason: 'the step asks for its file, which finds the index kept');
      expect(engine.warmedFast, hasLength(1));
    });

    test('1080P60: the stream playing', () async {
      final controller = await playingAt();
      comfortable();
      expect(warmedQualities(), [controller.playing!.quality]);
      expect(engine.warmedFast.single.choice.video.id, 116);
      expect(engine.fastAsked, isEmpty, reason: 'warming asks for no token\'s file');
    });

    test(
      'never on a player that plays 3× from the playlists, for a cached part, or at a rate already on the file',
      () async {
        player = FakePlayer();
        await playingAt();
        comfortable();
        expect(engine.warmedFast, isEmpty);

        player = FakePlayer(capabilities: handOverCapabilities);
        final library = FakeOfflineLibrary.demo();
        final local = make();
        await local.openLocal(() async => localVideoOf((await library.playback(7003))!));
        playing();
        at(42);
        comfortable();
        expect(engine.warmedFast, isEmpty);

        player = FakePlayer(capabilities: handOverCapabilities);
        final fast = make();
        await fast.setRate(3.0);
        await fast.openVideo(bv, cid: p1);
        playing();
        at(42);
        comfortable();
        expect(engine.warmedFast, isEmpty, reason: 'the file itself is being asked for');
        expect(engine.fastAsked, hasLength(1));
      },
    );

    test('a failure is logged once by its type alone and never asked again; closed says nothing', () async {
      engine.warmErrors.add(StateError('https://upos-sz-mirrorcos.bilivideo.com/v/116.m4s?upsig=secret'));
      final controller = await playingAt();
      comfortable();
      await settle();
      expect(lines('fast warm failed'), [
        {'to': 116, 'error': 'StateError'},
      ]);
      await controller.setRate(1.5);
      await controller.setRate(1.0);
      at(50);
      await settle();
      expect(engine.warmedFast, hasLength(1));

      engine.warmErrors.add(const RipperError(RipperErrorKind.closed));
      await controller.openVideo(bv, cid: p2);
      playing();
      at(42);
      comfortable();
      await settle();
      expect(engine.warmedFast, hasLength(2), reason: 'another part warms its own');
      expect(lines('fast warm failed'), hasLength(1));
    });

    test('cancelled by a part change, a new target and dispose', () async {
      engine.warmGate = Completer<void>();
      final controller = await playingAt();
      comfortable();
      await controller.openVideo(bv, cid: p2);
      expect(engine.warmCancels, 1);

      playing();
      at(42);
      comfortable();
      expect(engine.warmedFast, hasLength(2));
      await controller.setQuality(80);
      expect(engine.warmCancels, 2, reason: '1080P30 is what a 3.0X pick plays now');
      playing();
      at(42);
      comfortable();
      expect(warmedQualities(), [116, 116, 80]);

      made.remove(controller);
      controller.dispose();
      expect(engine.warmCancels, 3);
      expect(lines('fast warm cancelled'), [
        {'to': 116, 'why': 'video'},
        {'to': 116, 'why': 'target'},
        {'to': 80, 'why': 'disposed'},
      ]);
      expect(lines('fast warm'), [
        {'to': 116, 'reason': 'comfortable'},
        {'to': 116, 'reason': 'comfortable'},
        {'to': 80, 'reason': 'comfortable'},
      ], reason: 'each reload\'s target once its own load is comfortable, never beside its start');
    });

    test('nothing to cancel once it is done', () async {
      final controller = await playingAt();
      comfortable();
      await settle();
      await controller.openVideo(bv, cid: p2);
      expect(engine.warmCancels, 0);
      expect(lines('fast warm cancelled'), isEmpty);
    });

    test('a target cancelled before its end is warmed again when it is the target once more', () async {
      engine.warmGate = Completer<void>();
      final controller = await playingAt();
      comfortable();
      await controller.setQuality(80);
      expect(lines('fast warm cancelled'), [
        {'to': 116, 'why': 'target'},
      ]);
      await controller.setQuality(120);
      playing();
      at(42);
      comfortable();
      expect(warmedQualities(), [116, 116]);
    });

    test('ended by the engine, not here (readyFast\'s step took it over): asked again at the next check', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final gate = engine.warmGate = Completer<void>();
      final controller = await playingAt();
      comfortable();
      controller.readyFast();
      await settle();
      expect(engine.fastAsked, ['tok2'], reason: 'the step\'s file, which takes the warm over on the phone');
      engine.warmErrors.add(const RipperError(RipperErrorKind.closed));
      gate.complete();
      await settle();
      expect(lines('fast warm cancelled'), isEmpty);
      expect(lines('fast warm failed'), isEmpty);

      engine.warmGate = null;
      await controller.setRate(1.5);
      expect(engine.released, ['tok2'], reason: 'the step dropped, and its file with it');
      expect(lines('fast warm'), [
        {'to': 116, 'reason': 'comfortable'},
        {'to': 116, 'reason': 'rate'},
      ]);
      await settle();
      await controller.setRate(1.0);
      expect(engine.warmedFast, hasLength(2), reason: 'warmed to its end: once');
    });
  });

  group('rate picked and rate reached', () {
    test('a rate in place: picked at once, reached when the player plays at it', () async {
      final controller = await playingAt();
      await controller.setRate(1.5);
      expect(lines('rate picked'), [
        {'rate': 1.5, 'from': 1.0},
      ]);
      expect(lines('rate reached'), isEmpty);
      time.advance(120);
      player.emit(const RateChanged(1.5));
      expect(lines('rate reached'), [
        {'rate': 1.5, 'ms': 120},
      ]);
      player.emit(const RateChanged(1.5));
      expect(lines('rate reached'), hasLength(1));

      await controller.setRate(1.5);
      expect(lines('rate picked'), hasLength(1), reason: 'the same rate is no pick');
    });

    test('3.0X: reached only once the file the hand-over put in plays at it', () async {
      final controller = await playingAt();
      final pickedAt = time.clock.nowMs();
      await controller.setRate(3.0);
      await settle();
      expect(player.calls.last, queueFile('tok1', 44));
      at(43, rate: 2);
      player.emit(const RateChanged(3.0));
      expect(lines('rate reached'), isEmpty, reason: 'the queued player, before the hand-over');

      handOver(44);
      at(44.5, rate: 3);
      expect(controller.playerRate, 3.0);
      expect(lines('rate reached'), [
        {'rate': 3.0, 'ms': (time.clock.nowMs() - pickedAt).round()},
      ]);
    });

    test('4K60 at 3.0X: not while 4K plays on at 2.0, reached after the step\'s hand-over', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      at(44, rate: 2);
      expect(lines('rate reached'), isEmpty);
      handOver(45.2);
      at(45.7, rate: 3);
      expect(lines('rate reached').single['rate'], 3.0);
    });

    test('4K60 with the panel\'s step ready: 1.0 held, picked at once, reached at the hand-over with no 2.0 between, '
        'as the phone\'s 1.3 s frozen 4K at 2.0 asked', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      controller.readyFast();
      await settle();
      final pickedAt = time.clock.nowMs();
      await controller.setRate(3.0);
      expect(lines('rate picked'), [
        {'rate': 3.0, 'from': 1.0},
      ]);
      expect(player.calls, [queueFile('tok2', 43.1)]);
      expect(player.queued!.rate, 3.0);
      at(42.6);
      expect(lines('rate reached'), isEmpty);

      time.advance(300);
      handOver(43.1);
      at(43.4, rate: 3);
      expect(player.calls, [queueFile('tok2', 43.1), 'rate 3.0']);
      expect(lines('rate reached'), [
        {'rate': 3.0, 'ms': (time.clock.nowMs() - pickedAt).round()},
      ]);
    });

    test(
      '4K60 with the step\'s file index still being made: 2.0 in place at once, reached after the hand-over',
      () async {
        http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
        final controller = await playingAt();
        final gate = engine.fastGate = Completer<void>();
        controller.readyFast();
        await settle();
        await controller.setRate(3.0);
        expect(player.calls, ['rate 2.0']);
        expect(lines('rate picked'), hasLength(1));
        at(43, rate: 2);
        gate.complete();
        await settle();
        expect(lines('rate reached'), isEmpty);
        handOver(player.queued!.at);
        at(45.5, rate: 3);
        expect(lines('rate reached').single['rate'], 3.0);
      },
    );

    test('a newer pick takes over the wait', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      await controller.setRate(1.0);
      await settle();
      expect(lines('rate picked'), [
        {'rate': 3.0, 'from': 1.0},
        {'rate': 1.0, 'from': 3.0},
      ]);
      at(43);
      expect(lines('rate reached'), [
        {'rate': 1.0, 'ms': 3000},
      ]);
    });

    test('a held finger: picked as it goes down and as it lets go', () async {
      final controller = await playingAt();
      controller.speedUp(2.0);
      expect(lines('rate picked'), [
        {'rate': 2.0, 'from': 1.0},
      ]);
      time.advance(80);
      player.emit(const RateChanged(2.0));
      expect(lines('rate reached'), [
        {'rate': 2.0, 'ms': 80},
      ]);
      controller.speedUp(null);
      controller.speedUp(null);
      expect(lines('rate picked'), [
        {'rate': 2.0, 'from': 1.0},
        {'rate': 1.0, 'from': 2.0},
      ]);
      player.emit(const RateChanged(1.0));
      expect(lines('rate reached').last, {'rate': 1.0, 'ms': 0});
    });
  });

  test('a step queued tells the engine its token\'s second and rate first, so its start is read at once', () async {
    http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
    final controller = await playingAt();
    await controller.setRate(3.0);
    await settle();
    expect(player.calls.last, queueFile('tok2', 45.2));
    expect(engine.playheads.where((playhead) => playhead.token == 'tok2').toList(), [
      (token: 'tok2', seconds: 45.2, rate: 3.0),
    ]);
    expect(engine.hints, [(token: 'tok2', seconds: 45.2)]);
  });

  group('no switch under the small window or with the app away', () {
    test('the file failing under the small window loads the playlists at once: nothing else would', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      handOver(44);
      expect(controller.playerRate, 3.0);
      pip(true);
      player.sources.clear();
      player.emit(const PlayerFailed('网络连接失败', domain: 'NSURLErrorDomain', code: -1005));
      await settle();
      expect(player.sources, hasLength(1));
      expect(controller.playerRate, 2.0);
    });

    test('a rate switch the player drops for the small window waits for it to close: no held load', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      pip(true);
      player.emit(QueueDropped(player.queued!.id, 'pip'));
      await settle();
      expect(player.sources, hasLength(1), reason: 'a load blinks in the small window');
      expect(controller.playerRate, 2.0);

      at(50);
      await settle();
      expect(player.sources, hasLength(1));
      pip(false);
      await settle();
      expect(player.calls.last, queueFile('tok1', 52));
      handOver(52);
      expect(controller.playerRate, 3.0);
      expect(player.sources, hasLength(1));
    });

    test('a pick under the small window changes the rate at once and starts no step until it closes', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      pip(true);
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, ['rate 2.0']);
      expect(preparedQualities(), [120]);

      pip(false);
      await settle();
      expect(preparedQualities(), [120, 116]);
      expect(player.calls, ['rate 2.0', queueFile('tok2', 45.2)]);
      expect(controller.playing!.quality, 120);
    });

    test('a step dropped for the small window is queued from the playhead when it closes, not readied again', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      pip(true);
      player.emit(QueueDropped(player.queued!.id, 'pip'));
      await settle();
      expect(timers.active.where((timer) => timer.delay < const Duration(minutes: 1)), isEmpty);
      expect(engine.released, isEmpty, reason: 'the step is kept');

      at(60);
      await settle();
      expect(player.sources, hasLength(1));
      pip(false);
      await settle();
      expect(player.calls.last, queueFile('tok2', 62.2), reason: 'from 60, 1.1 s at 2.0');
      expect(preparedQualities(), [120, 116]);
      handOver(62.2);
      expect(controller.playing!.quality, 116);
    });

    test('paused under the small window: no held load until it closes', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      pip(true);
      paused();
      timers.pauseLasts();
      await settle();
      expect(player.sources, hasLength(1));
      pip(false);
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      expect(player.loaded!.holdFrame, isTrue);
      expect(controller.playerRate, 3.0);
    });

    test('in the background: the rate at once, its switch once the app is back', () async {
      final controller = await playingAt();
      controller.inBackground = true;
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, ['rate 2.0']);
      expect(engine.fastAsked, ['tok1'], reason: 'the file is still made meanwhile');

      controller.inBackground = false;
      await controller.appResumed();
      await settle();
      expect(player.calls, ['rate 2.0', queueFile('tok1', 44)]);
    });

    test('a queue the player drops as the app leaves runs again when it is back', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      player.calls.clear();
      player.emit(QueueDropped(player.queued!.id, 'background'));
      await settle();
      expect(player.calls, isEmpty);
      expect(lines('hand over dropped'), [
        {'why': 'background', 'kind': 'rate'},
      ]);
      await controller.appResumed();
      await settle();
      expect(player.calls, [queueFile('tok1', 44)]);
    });
  });
}

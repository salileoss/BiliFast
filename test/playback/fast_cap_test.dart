import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/playback/codec_memory.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player/playback_clock.dart';
import 'package:bilifast/video/page_session.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player.dart';
import 'fakes.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;
const p2 = 137649200;

const iosCapabilities = PlayerCapabilities(pictureInPicture: true, frameCapture: true, fastNeedsFile: true);

String master(String token) => 'load ${FakeEngine.masterOf(token)}';
String fast(String token) => 'load ${FakeEngine.fastOf(token)}';

/// On iOS a stream the decoder can't keep up with from the file above 2.0× (4K60 at 3×) plays the best one it can
/// there (1080P60 here), and the user's quality again at 2.0× and below. Each way is one step: what plays goes on while
/// the other stream is readied ahead of the playhead, then one load with the frame held switches to it there (a player
/// that hands over: hand_over_test). Windows and cached parts play what they play.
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
    http = Canned.http()..routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
    engine = FakeEngine();
    player = FakePlayer(capabilities: iosCapabilities);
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

  BiliClient client() =>
      BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger());

  PlaybackController make({int quality = 120}) {
    final controller = PlaybackController(
      client: client(),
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

  void at(double seconds) {
    time.advance(PlaybackClock.jumpSettleMs);
    player.emit(PositionChanged(seconds: seconds, hostMs: time.clock.nowMs(), rate: 1));
  }

  void playing() => player.emit(const StatusChanged(PlayerStatus.playing));

  void paused() => player.emit(const StatusChanged(PlayerStatus.paused));

  List<int> preparedQualities() => [for (final request in engine.prepared) request.choice.video.id];

  /// The step's wait for the playhead; the URL refresh's is minutes away.
  FakeTimer? stepTimer() => timers.active.where((timer) => timer.delay < const Duration(minutes: 1)).singleOrNull;

  /// The playhead at [seconds]: a reading at or past the step's second switches by itself, an earlier one when the
  /// step's wait fires.
  Future<void> reach(double seconds) async {
    at(seconds);
    stepTimer()?.fire();
    await settle();
  }

  /// Part 1 playing at [seconds] at the controller's quality, 1.0X.
  Future<PlaybackController> playingAt({int quality = 120, double seconds = 42}) async {
    final controller = make(quality: quality);
    await controller.openVideo(bv, cid: p1);
    playing();
    at(seconds);
    player.calls.clear();
    return controller;
  }

  /// Part 1 from 4K at 1.0X at 42 s to 3.0X, switched to the 1080P60 file at 50 s and playing there.
  Future<PlaybackController> capped() async {
    final controller = await playingAt();
    await controller.setRate(3.0);
    await settle();
    await reach(50);
    expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
    playing();
    at(50);
    player.calls.clear();
    return controller;
  }

  test('4K at 1.0X to 3.0X: 4K plays on at 2.0 while 1080P60 is readied 8 s ahead, then one held load of its file '
      'there; nothing of 4K asked', () async {
    final controller = await playingAt();
    final primed = engine.primeGates['tok2'] = Completer<void>();

    await controller.setRate(3.0);
    await settle();
    expect(player.calls, ['rate 2.0']);
    expect(controller.playerRate, 2.0);
    expect(controller.playing!.quality, 120, reason: 'the label names what plays until the switch');
    expect(preparedQualities(), [120, 116]);
    expect(engine.prepared.last.startSeconds, 50, reason: '4 s of the playhead at 2.0');
    expect(engine.primedAsked, ['tok2']);
    expect(engine.fastAsked, ['tok2'], reason: 'never a file of the 4K token');
    expect(stepTimer(), isNull);
    expect(lines('fast cap'), isEmpty);

    primed.complete();
    await settle();
    expect(player.calls, ['rate 2.0'], reason: 'no load before the playhead reaches its second');
    expect(stepTimer()!.delay, const Duration(seconds: 4));

    at(49);
    stepTimer()!.fire();
    await settle();
    expect(player.calls, ['rate 2.0'], reason: 'the wait checks the playhead when it fires');
    expect(stepTimer()!.delay, const Duration(milliseconds: 500));

    await reach(50);
    expect(player.calls, ['rate 2.0', fast('tok2'), 'rate 3.0']);
    final load = player.loaded!;
    expect(load.holdFrame, isTrue);
    expect(load.startSeconds, closeTo(50, 1e-9));
    expect(load.autoplay, isTrue);
    expect(engine.released, ['tok1']);
    expect(engine.fastAsked, ['tok2']);
    expect(controller.playing!.quality, 116);
    expect(controller.selectedQuality, 120);
    expect(controller.playerRate, 3.0);
    expect(controller.phase, PlaybackPhase.playing, reason: 'a switch: the picture plays on');
    expect(http.to(Canned.playUrlPath), hasLength(1), reason: 'chosen from the answer in hand');
    expect(lines('fast cap'), [
      {'on': true, 'from': 120, 'to': 116},
    ]);
    expect(lines('fast cap step'), [
      {'from': 120, 'to': 116, 'at': 50.0, 'prepareMs': 0, 'fastMs': 0, 'primedMs': 0, 'waitedMs': 6000, 'retry': 0},
    ]);
    expect(lines('fast cap step dropped'), isEmpty);
  });

  test('back to 1.0X: the 1080P60 file plays on at 1.0 while 4K is readied 8 s ahead, then one held load of its '
      'playlists there', () async {
    final controller = await capped();
    final primed = engine.primeGates['tok3'] = Completer<void>();

    await controller.setRate(1.0);
    await settle();
    expect(player.calls, ['rate 1.0'], reason: 'the file takes the rate; nothing goes back to its playlists');
    expect(controller.playerRate, 1.0);
    expect(preparedQualities(), [120, 116, 120]);
    expect(engine.prepared.last.startSeconds, 58, reason: 'twice the lead going down');
    expect(engine.primedAsked.last, 'tok3');
    expect(controller.playing!.quality, 116);

    primed.complete();
    await settle();
    expect(player.calls, ['rate 1.0']);
    expect(stepTimer()!.delay, const Duration(seconds: 8));

    await reach(58);
    expect(player.calls, ['rate 1.0', master('tok3')]);
    expect(player.loaded!.holdFrame, isTrue);
    expect(player.loaded!.startSeconds, closeTo(58, 1e-9));
    expect(player.loaded!.autoplay, isTrue);
    expect(engine.released, ['tok1', 'tok2']);
    expect(engine.fastAsked, ['tok2'], reason: 'the 4K token is never asked for a file');
    expect(controller.playing!.quality, 120);
    expect(http.to(Canned.playUrlPath), hasLength(1));
    expect(lines('fast cap').last, {'on': false, 'from': 116, 'to': 120});
    expect(lines('fast cap step').last, {
      'from': 116,
      'to': 120,
      'at': 58.0,
      'prepareMs': 0,
      'primedMs': 0,
      'waitedMs': 3000,
      'retry': 0,
    });
  });

  test('2.0X from the cap is the user\'s quality too', () async {
    final controller = await capped();
    await controller.setRate(2.0);
    await settle();
    expect(player.calls, ['rate 2.0']);
    expect(engine.prepared.last.choice.video.id, 120);
    expect(engine.prepared.last.startSeconds, 66, reason: 'twice 4 s of the playhead at 2.0 going down');
    await reach(66);
    expect(player.loaded!.master, FakeEngine.masterOf('tok3'));
    expect(controller.playing!.quality, 120);
  });

  test('rates above 2.0 on the capped file are only setRates', () async {
    final controller = await capped();
    await controller.setRate(2.5);
    await controller.setRate(3.0);
    await settle();
    expect(player.calls, ['rate 2.5', 'rate 3.0']);
    expect(engine.prepared, hasLength(2));
    expect(lines('fast cap'), hasLength(1));
    expect(lines('fast cap step'), hasLength(1));
  });

  test('1080P60 at 3.0X: no step, the file of the token playing', () async {
    http.routes[Canned.playUrlPath] = (200, playUrlOf([116, 80]));
    final controller = await playingAt();
    await controller.setRate(3.0);
    await settle();
    expect(player.calls, ['rate 2.0', fast('tok1'), 'rate 3.0']);
    await controller.setRate(1.0);
    await settle();
    expect(player.calls, ['rate 2.0', fast('tok1'), 'rate 3.0', master('tok1'), 'rate 1.0']);
    expect(engine.prepared, hasLength(1));
    expect(engine.primedAsked, isEmpty);
    expect(lines('fast cap'), isEmpty);
    expect(lines('fast cap step'), isEmpty);
  });

  test('a quality chosen under 1080P60 is never touched', () async {
    final controller = await playingAt(quality: 80);
    await controller.setRate(3.0);
    await settle();
    expect(player.calls, ['rate 2.0', fast('tok1'), 'rate 3.0']);
    expect(preparedQualities(), [80]);
  });

  for (final (qn, name) in [(127, '8K'), (126, '杜比视界'), (125, '真彩 HDR')]) {
    test('$name steps to 1080P60 and back', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([qn, 120, 116, 80]));
      final controller = await playingAt(quality: qn);
      expect(controller.playing!.quality, qn);
      await controller.setRate(3.0);
      await settle();
      await reach(50);
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      expect(preparedQualities(), [qn, 116]);
      expect(lines('fast cap').single, {'on': true, 'from': qn, 'to': 116});
      playing();
      await controller.setRate(1.0);
      await settle();
      await reach(58);
      expect(player.loaded!.master, FakeEngine.masterOf('tok3'));
      expect(controller.playing!.quality, qn);
      expect(controller.selectedQuality, qn);
    });
  }

  for (final (ids, expected) in [
    ([120, 112, 80], 112),
    ([120, 80, 64], 80),
  ]) {
    test('a part offering ${ids.join('/')} steps to $expected, the next one down', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf(ids));
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      expect(preparedQualities(), [120, expected]);
      await reach(50);
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      expect(lines('fast cap').single, {'on': true, 'from': 120, 'to': expected});
    });
  }

  test(
    'a new part at 3.0X starts capped, and so does an open at 3.0X: the answer still asked at the user\'s quality',
    () async {
      final controller = await capped();
      await controller.openVideo(bv, cid: p2);
      await settle();
      expect(preparedQualities(), [120, 116, 116]);
      expect(engine.fastAsked, ['tok2', 'tok3']);
      expect(player.calls, containsAllInOrder([master('tok3'), 'rate 2.0', fast('tok3'), 'rate 3.0']));
      expect(http.to(Canned.playUrlPath).last.url.queryParameters['qn'], '120');
      expect(lines('fast cap'), hasLength(2), reason: 'one line for each part it holds down');
      expect(lines('fast cap step'), hasLength(1), reason: 'a part that opens at 3.0X picks under the cap: no step');

      final other = make();
      await other.setRate(3.0);
      await other.openVideo(bv, cid: p1);
      await settle();
      expect(preparedQualities().last, 116);
      expect(engine.fastAsked.last, 'tok4');
      expect(player.loaded!.master, FakeEngine.fastOf('tok4'));
    },
  );

  test('a quality picked at 3.0X is saved as picked and plays capped', () async {
    final controller = await capped();
    await controller.setQuality(125);
    await settle();
    expect(controller.selectedQuality, 125);
    expect(preparedQualities().last, 116);
  });

  test('3.0X while the initial 4K prepare is out: nothing plays yet, so the cap\'s pick is prepared instead', () async {
    final controller = make();
    final preparing = engine.prepareGate = Completer<void>();
    unawaited(controller.openVideo(bv, cid: p1));
    await settle();
    expect(preparedQualities(), [120]);
    await controller.setRate(3.0);
    await settle();
    engine.prepareGate = null;
    preparing.complete();
    await settle();
    expect(preparedQualities(), [120, 116]);
    expect(engine.released, ['tok1']);
    expect(engine.fastAsked, ['tok2']);
    expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
    expect(lines('fast cap step'), isEmpty);
  });

  test('URLs about to expire: a fresh start at the cap, as before', () async {
    final controller = await playingAt();
    now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 200) * 1000);
    await controller.setRate(3.0);
    await settle();
    expect(http.to(Canned.playUrlPath), hasLength(2));
    expect(preparedQualities(), [120, 116]);
    expect(engine.primedAsked, isEmpty);
    expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
    expect(lines('fast cap step'), isEmpty);
  });

  group('the step', () {
    test('paused: once ready it switches at the second it stands at, loaded paused, without waiting', () async {
      final controller = await playingAt();
      paused();
      await controller.setRate(3.0);
      await settle();
      expect(engine.prepared.last.startSeconds, 42, reason: 'nothing moves: readied where it stands');
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      expect(player.loaded!.autoplay, isFalse);
      expect(player.loaded!.holdFrame, isTrue);
      expect(player.loaded!.startSeconds, closeTo(42, 1e-9));
      expect(player.calls, isNot(contains('play')));
      expect(stepTimer(), isNull);
      expect(engine.released, ['tok1']);
      expect(controller.playing!.quality, 116);
      expect(lines('fast cap step').single['paused'], isTrue);
    });

    test('paused while it waits for its second: it switches at once', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      expect(stepTimer(), isNotNull);
      at(45);
      paused();
      timers.pauseLasts();
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      expect(player.loaded!.autoplay, isFalse);
      expect(player.loaded!.startSeconds, closeTo(45, 1e-9));
      expect(stepTimer(), isNull);
    });

    test('a reading at its second switches before its timer would: a held 2× moves the playhead faster', () async {
      final controller = await capped();
      await controller.setRate(1.0);
      await settle();
      expect(stepTimer()!.delay, const Duration(seconds: 8));
      at(58);
      await settle();
      expect(player.loaded!.master, FakeEngine.masterOf('tok3'));
      expect(stepTimer(), isNull);
    });

    test('its wait re-arms no sooner than 100 ms', () async {
      final controller = await capped();
      await controller.setRate(1.0);
      await settle();
      at(57.99);
      stepTimer()!.fire();
      await settle();
      expect(stepTimer()!.delay, const Duration(milliseconds: 100));
    });

    test('a server restarted before the switch: dropped, and readied again on the new listener', () async {
      final controller = await capped();
      await controller.setRate(1.0);
      await settle();
      engine.serverGeneration++;
      await reach(58);
      expect(lines('fast cap step dropped').last['why'], 'restarted');
      expect(engine.released, contains('tok3'));
      expect(preparedQualities(), [120, 116, 120, 120]);
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'), reason: 'the file plays on');
    });

    test(
      'the rate back to 2.0 or below before the switch: dropped and released, 4K plays on at the new rate',
      () async {
        final controller = await playingAt();
        await controller.setRate(3.0);
        await settle();
        expect(stepTimer(), isNotNull);
        await controller.setRate(1.0);
        await settle();
        expect(engine.released, ['tok2']);
        expect(stepTimer(), isNull);
        expect(player.calls, ['rate 2.0', 'rate 1.0']);
        expect(player.sources, hasLength(1), reason: 'only the open loaded');
        expect(controller.playing!.quality, 120);
        expect(controller.playerRate, 1.0);
        expect(lines('fast cap step dropped'), [
          {'why': 'rate', 'to': 116, 'retry': 0},
        ]);
        expect(lines('fast cap'), isEmpty);
      },
    );

    test(
      'the rate back above 2.0 before the switch down: dropped and released, the file plays on at the new rate',
      () async {
        final controller = await capped();
        final primed = engine.primeGates['tok3'] = Completer<void>();
        await controller.setRate(1.0);
        await settle();
        await controller.setRate(3.0);
        await settle();
        expect(engine.released, ['tok1', 'tok3']);
        expect(player.calls, ['rate 1.0', 'rate 3.0']);
        primed.complete();
        await settle();
        expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
        expect(player.calls, ['rate 1.0', 'rate 3.0']);
        expect(controller.playing!.quality, 116);
        expect(lines('fast cap step dropped').single['why'], 'rate');
      },
    );

    test('a rate on the same side keeps the step: only the rate changes', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      await controller.setRate(2.5);
      await settle();
      expect(engine.released, isEmpty);
      expect(player.calls, ['rate 2.0', 'rate 2.0']);
      expect(preparedQualities(), [120, 116]);
      await reach(50);
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      expect(player.calls.last, 'rate 2.5');
      expect(lines('fast cap step dropped'), isEmpty);
    });

    test('a rate on the same side going down: its wait follows the new rate', () async {
      final controller = await capped();
      await controller.setRate(1.5);
      await settle();
      expect(engine.prepared.last.startSeconds, 62, reason: 'twice 4 s of the playhead at 1.5 going down');
      expect(stepTimer()!.delay, const Duration(seconds: 8));
      await controller.setRate(1.0);
      await settle();
      expect(stepTimer()!.delay, const Duration(seconds: 12), reason: 'the 12 s left, at 1.0');
      expect(player.calls, ['rate 1.5', 'rate 1.0']);
      expect(engine.prepared, hasLength(3));
      await reach(62);
      expect(player.loaded!.master, FakeEngine.masterOf('tok3'));
    });

    test('a seek readies the step again from the new second', () async {
      final controller = await playingAt();
      engine.primeGates['tok2'] = Completer<void>();
      await controller.setRate(3.0);
      await settle();
      controller.userSeeked(100);
      await settle();
      expect(engine.released, ['tok2']);
      expect(preparedQualities(), [120, 116, 116]);
      expect(engine.prepared.last.startSeconds, 108);
      expect(lines('fast cap step dropped').single['why'], 'seek');
      await reach(108);
      expect(player.loaded!.master, FakeEngine.fastOf('tok3'));
      expect(player.loaded!.startSeconds, closeTo(108, 1e-9));
      expect(engine.released, ['tok2', 'tok1']);
    });

    test('a part change drops it and releases its token; the new part opens capped', () async {
      final controller = await playingAt();
      final primed = engine.primeGates['tok2'] = Completer<void>();
      await controller.setRate(3.0);
      await settle();
      await controller.openVideo(bv, cid: p2);
      await settle();
      expect(engine.released, containsAll(['tok1', 'tok2']));
      expect(lines('fast cap step dropped').single['why'], 'video');
      primed.complete();
      await settle();
      expect(player.calls, isNot(contains(fast('tok2'))));
      expect(preparedQualities(), [120, 116, 116]);
      expect(player.loaded!.master, FakeEngine.fastOf('tok3'));
    });

    test('a reload under it (a mode change) drops it, and the reload readies a new one from where it loads', () async {
      final controller = await playingAt();
      engine.primeGates['tok2'] = Completer<void>();
      await controller.setRate(3.0);
      await settle();
      await controller.setMode(PlaybackMode.direct);
      await settle();
      expect(engine.released, containsAll(['tok1', 'tok2']));
      expect(lines('fast cap step dropped').single['why'], 'reload');
      expect(player.loaded!.master, FakeEngine.masterOf('tok3'), reason: '4K again, direct, at 2.0');
      expect(preparedQualities(), [120, 116, 120, 116]);
      expect(engine.prepared.last.mode, PlaybackMode.direct);
      expect(engine.prepared.last.startSeconds, 50);
      await reach(50);
      expect(player.loaded!.master, FakeEngine.fastOf('tok4'));
      expect(engine.fastAsked, ['tok2', 'tok4'], reason: 'only the 1080P60 tokens');
    });

    test('dispose drops it and releases its token', () async {
      final controller = await playingAt();
      final primed = engine.primeGates['tok2'] = Completer<void>();
      await controller.setRate(3.0);
      await settle();
      made.remove(controller);
      controller.dispose();
      await settle();
      expect(engine.released, containsAll(['tok1', 'tok2']));
      primed.complete();
      await settle();
      expect(player.sources, hasLength(1));
      expect(lines('fast cap step dropped').single['why'], 'disposed');
      expect(lines('fast cap step dropped').single.containsKey('error'), isFalse);
    });

    test('a failure going up stays on 4K at 2.0; the next rate pick tries again', () async {
      final controller = await playingAt();
      engine.primedErrors.add(const PlaybackError(PlaybackErrorKind.noSource));
      await controller.setRate(3.0);
      await settle();
      expect(engine.released, ['tok2']);
      expect(player.calls, ['rate 2.0']);
      expect(player.sources, hasLength(1));
      expect(controller.playing!.quality, 120);
      expect(controller.playerRate, 2.0);
      expect(controller.phase, PlaybackPhase.playing);
      expect(stepTimer(), isNull);
      final dropped = lines('fast cap step dropped').single;
      expect(dropped['why'], 'failed');
      expect(dropped['stage'], 'primed');
      expect(logs.events.where((event) => event.msg == 'fast cap step dropped').single.level, LogLevel.warn);

      await controller.setRate(3.0);
      await settle();
      expect(preparedQualities(), [120, 116, 116]);
      await reach(50);
      expect(player.loaded!.master, FakeEngine.fastOf('tok3'));
    });

    test('a failure going down stays on the file at the new rate', () async {
      final controller = await capped();
      engine.prepareErrors.add(const PlaybackError(PlaybackErrorKind.noSource));
      await controller.setRate(1.0);
      await settle();
      expect(player.calls, ['rate 1.0']);
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      expect(controller.playing!.quality, 116);
      expect(controller.playerRate, 1.0);
      expect(engine.released, ['tok1']);
      expect(lines('fast cap step dropped').single['stage'], 'prepare');
    });

    test('an engine that is gone fails the playback as any load would', () async {
      final controller = await playingAt();
      engine.primedErrors.add(const RipperError(RipperErrorKind.closed));
      await controller.setRate(3.0);
      await settle();
      expect(controller.phase, PlaybackPhase.failed);
      expect(lines('engine closed, a new one starts on the next open'), hasLength(1));
      expect(lines('fast cap step dropped').single['why'], 'engine');
    });

    test(
      'the playhead past its second before it is ready: once more with twice the lead, then the switch anyway',
      () async {
        final controller = await playingAt();
        final first = engine.primeGates['tok2'] = Completer<void>();
        final second = engine.primeGates['tok3'] = Completer<void>();
        await controller.setRate(3.0);
        await settle();
        at(51);
        first.complete();
        await settle();
        expect(engine.released, ['tok2']);
        expect(engine.prepared.last.startSeconds, 67, reason: 'from 51, twice the 8 s lead');
        expect(lines('fast cap step dropped'), [
          {'why': 'overshot', 'to': 116, 'retry': 0},
        ]);
        expect(player.sources, hasLength(1));

        at(70);
        second.complete();
        await settle();
        expect(player.loaded!.master, FakeEngine.fastOf('tok3'));
        expect(player.loaded!.startSeconds, closeTo(70, 1e-9));
        expect(player.loaded!.holdFrame, isTrue);
        expect(engine.prepared, hasLength(3), reason: 'one retry only');
        expect(lines('fast cap step').single['retry'], 1);
        expect(controller.playing!.quality, 116);
      },
    );
  });

  test('Windows plays 4K at 3.0X from the playlists: never capped', () async {
    player = FakePlayer();
    final controller = await playingAt();
    await controller.setRate(3.0);
    await controller.openVideo(bv, cid: p2);
    await settle();
    expect(preparedQualities(), [120, 120]);
    expect(engine.fastAsked, isEmpty);
    expect(engine.primedAsked, isEmpty);
    expect(controller.playing!.quality, 120);
    expect(lines('fast cap'), isEmpty);
    expect(lines('fast cap step'), isEmpty);
    expect(timers.active.where((timer) => timer.delay < const Duration(minutes: 1)), isEmpty);
  });

  test('a 离线缓存 part at 4K is never capped: its one stream, to its file', () async {
    final controller = make();
    final stream = DashStream(
      id: 120,
      baseURL: '',
      backupURLs: [],
      bandwidth: 12000000,
      mimeType: 'video/mp4',
      codecs: 'hvc1.1.6.L153.90',
      codecid: 12,
      width: 3840,
      height: 2160,
      frameRate: null,
      initialization: ByteRange(0, 999),
      indexRange: ByteRange(1000, 1999),
    );
    final audio = DashStream(
      id: 30280,
      baseURL: '',
      backupURLs: [],
      bandwidth: 320000,
      mimeType: 'audio/mp4',
      codecs: 'mp4a.40.2',
      codecid: 0,
      width: 0,
      height: 0,
      frameRate: null,
      initialization: ByteRange(0, 999),
      indexRange: ByteRange(1000, 1999),
    );
    const page = VideoPage(cid: 7001, page: 1, part: '', duration: 300);
    final local = LocalVideo(
      view: const VideoView(bvid: 'BV1fake00001', aid: 9001, title: '缓存', owner: 'UP', pages: [page]),
      page: page,
      files: LocalPlaybackRequest(video: stream, audio: audio, videoPath: 'v.m4s', audioPath: 'a.m4s'),
      qualityName: '超清 4K',
    );
    await controller.openLocal(() async => local);
    playing();
    at(20);
    await controller.setRate(3.0);
    await settle();
    expect(player.calls, containsAllInOrder([master('local1'), 'rate 2.0', fast('local1'), 'rate 3.0']));
    expect(engine.localPrepared, hasLength(1));
    expect(engine.prepared, isEmpty);
    expect(engine.primedAsked, isEmpty);
    expect(controller.playing!.quality, 120);
    expect(controller.choiceCeiling, 120);
    expect(lines('fast cap'), isEmpty);
    expect(lines('fast cap step'), isEmpty);
  });

  group('the page', () {
    late PlayerPrefs prefs;
    late PagePlayerSession session;
    late PlaybackController controller;

    setUp(() {
      http
        ..routes['/x/web-interface/archive/related'] = (200, '{"code":0,"data":[]}')
        ..routes['/x/player/wbi/v2'] = (200, '{"code":0,"data":{}}');
      prefs = PlayerPrefs.memory()..quality = 120;
      controller = make();
      session = PagePlayerSession(
        controller: controller,
        client: client(),
        open: (bvid, {cid, followed = false}) => unawaited(controller.openVideo(bvid, cid: cid)),
        isVip: () => true,
        isLoggedIn: () => true,
        requestLogin: () {},
        prefs: prefs,
        clock: time.clock,
        periodic: FakeTimers().start,
        startTimer: FakeTimers().start,
        logger: logger(),
      );
    });

    tearDown(() => session.dispose());

    test(
      'the label names 4K until the switch, 1080P60 while capped and 4K after; the saved quality stays 4K',
      () async {
        await controller.openVideo(bv, cid: p1);
        playing();
        at(40);
        expect(session.playingQuality, 120);
        await session.setRate(3.0);
        await settle();
        expect(session.playingQuality, 120, reason: '4K plays on at 2.0 until the step switches');
        await reach(48);
        expect(session.playingQuality, 116);
        expect(session.quality, 120);
        expect(prefs.quality, 120);
        playing();
        await session.setRate(1.0);
        await settle();
        expect(session.playingQuality, 116);
        await reach(56);
        expect(session.playingQuality, 120);
        expect(prefs.quality, 120);
      },
    );

    test('a part loading at 3.0X reads the cap, not 4K, until its stream is chosen', () async {
      await session.setRate(3.0);
      final answer = http.gates[Canned.playUrlPath] = Completer<void>();
      unawaited(controller.openVideo(bv, cid: p1));
      await settle();
      expect(controller.playing, isNull);
      expect(session.playingQuality, 116);
      answer.complete();
      await settle();
      expect(session.playingQuality, 116);
      expect(prefs.quality, 120);
    });
  });
}

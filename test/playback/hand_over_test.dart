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
const next = 'BV1Nx411c7mD';
const nextCid = 222;

const handOverCapabilities = PlayerCapabilities(
  pictureInPicture: true,
  frameCapture: true,
  fastNeedsFile: true,
  handOver: true,
);
const heldCapabilities = PlayerCapabilities(pictureInPicture: true, frameCapture: true, fastNeedsFile: true);

String master(String token) => 'load ${FakeEngine.masterOf(token)}';
String fast(String token) => 'load ${FakeEngine.fastOf(token)}';
String queueFile(String token, double at) => 'queue ${FakeEngine.fastOf(token)} at $at';
String queueMaster(String token, double at) => 'queue ${FakeEngine.masterOf(token)} at $at';

VideoDetail nextDetail() => VideoDetail.fromJson({
  'bvid': next,
  'aid': 2,
  'title': '下一个',
  'owner': {'mid': 3, 'name': 'UP'},
  'pages': [
    {'cid': nextCid, 'page': 1, 'part': '', 'duration': 60},
  ],
});

/// Where the player hands over (iOS's queue), every switch between a token's playlists and its file, and every step
/// across the cap, readies the other item behind the one playing and takes it over at an agreed second, so the picture
/// and the sound never stop; the held load stays for a pause, a player that can't, and a dropped queue.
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

  void at(double seconds) {
    time.advance(PlaybackClock.jumpSettleMs);
    player.emit(PositionChanged(seconds: seconds, hostMs: time.clock.nowMs(), rate: 1));
  }

  void playing() => player.emit(const StatusChanged(PlayerStatus.playing));

  void paused() => player.emit(const StatusChanged(PlayerStatus.paused));

  /// The item playing holds 20 s ahead of [seconds]: comfortable.
  void comfortable(double seconds) => player.emit(BufferedChanged([(start: seconds - 5, end: seconds + 20)]));

  void handOver(double seconds, {double gapMs = 0}) =>
      player.emit(HandedOver(id: player.queued?.id ?? 0, seconds: seconds, gapMs: gapMs));

  List<int> preparedQualities() => [for (final request in engine.prepared) request.choice.video.id];

  FakeTimer? stepTimer() => timers.active.where((timer) => timer.delay < const Duration(minutes: 1)).singleOrNull;

  Future<PlaybackController> playingAt({int quality = 120, double seconds = 42}) async {
    final controller = make(quality: quality);
    await controller.openVideo(bv, cid: p1);
    playing();
    at(seconds);
    player.calls.clear();
    return controller;
  }

  /// 4K60 at 1.0X at 42 s to 3.0X: the 1080P60 step queued at 45.2 s, 1.6 s of the playhead at 2.0 (its file's 1.1 s
  /// lead and 0.5 s to get ready).
  Future<PlaybackController> stepQueued() async {
    http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
    final controller = await playingAt();
    await controller.setRate(3.0);
    await settle();
    expect(player.calls, ['rate 2.0', queueFile('tok2', 45.2)]);
    player.calls.clear();
    return controller;
  }

  group('make before break', () {
    test('the rate across 2.0 on one token: the other item queued 1 s ahead, the old one on at its rate, committed '
        'at the hand-over', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, ['rate 2.0', queueFile('tok1', 44)], reason: '2 s of video: 1 s at 2.0');
      expect(player.queued!.source.master, FakeEngine.fastOf('tok1'));
      expect(player.queued!.rate, 3.0, reason: 'the file starts at its own rate');
      expect(player.sources, hasLength(1), reason: 'nothing loaded');
      expect(controller.playerRate, 2.0, reason: 'the playlists stay the controller\'s until the hand-over');

      handOver(44.25, gapMs: 8);
      expect(player.calls, ['rate 2.0', queueFile('tok1', 44), 'rate 3.0']);
      expect(controller.playerRate, 3.0);
      expect(controller.clock.seconds, closeTo(44.25, 1e-9));
      expect(controller.phase, PlaybackPhase.playing);
      expect(engine.prepared, hasLength(1));
      expect(engine.released, isEmpty);
      expect(lines('hand over'), [
        {'kind': 'rate', 'gapMs': 8, 'at': 44.0, 'seconds': 44.25, 'late': 250},
      ]);
      expect(lines('load'), hasLength(1), reason: 'no reload, no first frame again');

      player.calls.clear();
      await controller.setRate(1.0);
      await settle();
      expect(player.calls, ['rate 1.0', queueMaster('tok1', 45.25)], reason: 'the file plays on at 1.0 meanwhile');
      expect(player.queued!.rate, 1.0);
      handOver(45.25);
      expect(player.calls.last, 'rate 1.0');
      expect(controller.playerRate, 1.0);
      expect(player.sources, hasLength(1));
      expect(lines('hand over').last['kind'], 'rate');
    });

    test('a step up and back down: each queued at its own second, committed at the hand-over', () async {
      final controller = await stepQueued();
      expect(stepTimer(), isNull, reason: 'the player waits for the second, not a timer');
      expect(controller.playing!.quality, 120);

      handOver(45.2);
      expect(player.calls, ['rate 3.0']);
      expect(controller.playing!.quality, 116);
      expect(controller.selectedQuality, 120);
      expect(controller.playerRate, 3.0);
      expect(engine.released, ['tok1']);
      expect(player.sources, hasLength(1));
      expect(lines('fast cap step').single['to'], 116);
      expect(lines('hand over').single, {'kind': 'step', 'gapMs': 0, 'at': 45.2, 'seconds': 45.2, 'late': 0});

      at(46);
      player.calls.clear();
      await controller.setRate(1.0);
      await settle();
      expect(player.calls, [
        'rate 1.0',
        queueMaster('tok3', 48.5),
      ], reason: 'the speed at once on the file, 4K 2.5 s of the playhead later');
      expect(controller.playerRate, 1.0);
      expect(player.queued!.rate, 1.0);
      handOver(48.5);
      expect(controller.playing!.quality, 120);
      expect(engine.released, ['tok1', 'tok2']);
      expect(player.calls.last, 'rate 1.0');
      expect(controller.playerRate, 1.0);
      expect(lines('hand over').last['kind'], 'step');
      expect(lines('fast cap').last, {'on': false, 'from': 116, 'to': 120});
    });

    test('an open at a kept 3.0X: the file asked beside the playlists\' load, queued once known', () async {
      final controller = make();
      await controller.setRate(3.0);
      final gate = engine.fastGate = Completer<void>();
      await controller.openVideo(bv, cid: p1);
      expect(engine.fastAsked, ['tok1'], reason: 'asked as the token was prepared');
      expect(player.loaded!.master, FakeEngine.masterOf('tok1'));
      playing();
      at(5);
      gate.complete();
      await settle();
      expect(player.calls.last, queueFile('tok1', 7));
      expect(player.sources, hasLength(1));
      handOver(7);
      expect(player.calls.last, 'rate 3.0');
      expect(lines('hand over').single['kind'], 'open');
    });

    test('a dropped queue on one token: the held load at once', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      player.emit(QueueDropped(player.queued!.id, 'late'));
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      expect(player.loaded!.holdFrame, isTrue);
      expect(player.loaded!.startSeconds, closeTo(42, 1e-9));
      expect(player.calls.last, 'rate 3.0');
      expect(controller.playerRate, 3.0);
      expect(lines('hand over dropped'), [
        {'why': 'late', 'kind': 'rate'},
      ]);
    });

    test('a dropped step queue: the held load at its second', () async {
      final controller = await stepQueued();
      player.emit(QueueDropped(player.queued!.id, 'unsupported'));
      await settle();
      expect(player.sources, hasLength(1));
      expect(stepTimer()!.delay.inMicroseconds, closeTo(1600000, 1), reason: '3.2 s of video at 2.0');
      at(45.2);
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      expect(player.loaded!.holdFrame, isTrue);
      expect(controller.playing!.quality, 116);
      expect(lines('hand over dropped').single['kind'], 'step');
    });

    test('a queue that throws counts as dropped', () async {
      final refusing = RefusingPlayer(player, {'queue'});
      final controller = PlaybackController(
        client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger()),
        engine: engine,
        player: refusing,
        codecMemory: CodecMemory(),
        clock: time.clock,
        now: () => now,
        startTimer: timers.start,
        logger: logger(),
      );
      made.add(controller);
      await controller.openVideo(bv, cid: p1);
      playing();
      at(42);
      await controller.setRate(3.0);
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      expect(player.loaded!.holdFrame, isTrue);
    });
  });

  group('every cancel path calls cancelQueue, and a step\'s token is released', () {
    final paths = <String, Future<void> Function(PlaybackController controller)>{
      'a seek': (controller) async => controller.userSeeked(100),
      'the rate back across 2.0': (controller) => controller.setRate(1.0),
      'a quality pick': (controller) => controller.setQuality(80),
      'a codec pick': (controller) => controller.setCodec(VideoCodec.avc),
      'a part change': (controller) => controller.openVideo(bv, cid: p2),
      'a reload': (controller) => controller.setMode(PlaybackMode.direct),
      'dispose': (controller) async {
        controller.dispose();
      },
    };

    for (final MapEntry(key: name, value: path) in paths.entries) {
      test('$name, under a step', () async {
        final controller = await stepQueued();
        if (name == 'dispose') made.remove(controller);
        await path(controller);
        await settle();
        expect(player.calls.first, 'cancelQueue');
        expect(engine.released, contains('tok2'));
        expect(player.calls, isNot(contains(fast('tok2'))));
      });

      test('$name, on one token', () async {
        final controller = await playingAt();
        await controller.setRate(3.0);
        await settle();
        player.calls.clear();
        if (name == 'dispose') made.remove(controller);
        await path(controller);
        await settle();
        expect(player.calls.first, 'cancelQueue');
      });
    }

    test('a hand-over the player reports after its cancel answered that nothing took over commits nothing', () async {
      final controller = await stepQueued();
      await controller.setRate(1.0);
      handOver(45.2);
      expect(controller.playing!.quality, 120);
      expect(engine.released, ['tok2']);
      expect(lines('hand over'), isEmpty);
      expect(lines('hand over adopted'), isEmpty);
    });

    test('a step\'s token is kept until the cancel answers', () async {
      final controller = await stepQueued();
      final answer = player.cancelAnswer = Completer<bool>();
      await controller.setRate(1.0);
      await settle();
      expect(engine.released, isEmpty, reason: 'the player may be playing it');
      answer.complete(false);
      await settle();
      expect(engine.released, ['tok2']);
    });

    test('a seek queues again from the new second, never the held load', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      player.calls.clear();
      controller.userSeeked(100);
      await settle();
      expect(player.calls, ['cancelQueue', queueFile('tok1', 102)]);
      expect(player.sources, hasLength(1));
      expect(lines('hand over dropped'), isEmpty);
      handOver(102);
      expect(controller.playerRate, 3.0);
      expect(player.sources, hasLength(1));
    });

    test('a seek under a step readies the step again at the new second and queues it, never the held load', () async {
      final controller = await stepQueued();
      controller.userSeeked(100);
      await settle();
      expect(preparedQualities(), [120, 116, 116]);
      expect(engine.prepared.last.startSeconds, 103.2);
      expect(player.calls, ['cancelQueue', queueFile('tok3', 103.2)]);
      expect(engine.released, ['tok2']);
      expect(player.sources, hasLength(1));
      handOver(103.2);
      expect(controller.playing!.quality, 116);
      expect(engine.released, ['tok2', 'tok1']);
    });
  });

  group('a cancel just as the player went over: the item playing is adopted', () {
    test('a step that took over just before a seek: kept, committed, the seek followed from it', () async {
      final controller = await stepQueued();
      player.cancelAdopts = true;
      controller.userSeeked(100);
      await settle();
      expect(controller.playing!.quality, 116);
      expect(controller.playerRate, 3.0);
      expect(engine.released, containsAll(['tok1', 'tok3']), reason: 'the 4K token, and the step the seek began');
      expect(engine.released, isNot(contains('tok2')));
      expect(player.sources, hasLength(1), reason: 'nothing loaded');
      expect(player.calls, ['cancelQueue', 'rate 3.0']);
      expect(controller.clock.seconds, closeTo(100, 1e-9));
      expect(lines('hand over adopted'), [
        {'kind': 'step', 'by': 'cancel', 'why': 'seek'},
      ]);
      expect(lines('fast cap step').single['to'], 116);
    });

    test('its HandedOver before the cancel answers adopts it, and its older second never moves the clock', () async {
      final controller = await stepQueued();
      final id = player.queued!.id;
      final answer = player.cancelAnswer = Completer<bool>();
      controller.userSeeked(20);
      player.emit(HandedOver(id: id, seconds: 44.3, gapMs: 5));
      expect(controller.playing!.quality, 116);
      expect(controller.clock.seconds, closeTo(20, 1e-9));
      answer.complete(true);
      await settle();
      expect(lines('hand over adopted'), [
        {'kind': 'step', 'by': 'event', 'why': 'seek'},
      ]);
      expect(lines('hand over'), isEmpty);
      expect(engine.released, isNot(contains('tok2')));
      expect(player.sources, hasLength(1));
    });

    test('a step adopted after the rate went back: the rate picked plays on it, and the step down follows', () async {
      final controller = await stepQueued();
      final id = player.queued!.id;
      final answer = player.cancelAnswer = Completer<bool>();
      final picked = controller.setRate(1.0);
      player.emit(HandedOver(id: id, seconds: 45.2, gapMs: 0));
      await picked;
      answer.complete(true);
      await settle();
      expect(controller.playing!.quality, 116);
      expect(controller.playerRate, 1.0);
      expect(engine.released, ['tok1']);
      expect(lines('hand over adopted'), [
        {'kind': 'step', 'by': 'event', 'why': 'rate'},
      ]);
      expect(lines('fast cap').last, {'on': true, 'from': 120, 'to': 116});
      expect(player.calls.last, queueMaster('tok3', 44.5));
      handOver(44.5);
      expect(controller.playing!.quality, 120);
      expect(engine.released, ['tok1', 'tok2']);
    });

    test('the playlists that took over before 3.0X was picked again: 2.0 on them, then the file again', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      handOver(44);
      await controller.setRate(1.0);
      await settle();
      expect(player.calls.last, queueMaster('tok1', 45));
      player.calls.clear();
      player.cancelAdopts = true;
      await controller.setRate(3.0);
      await settle();
      expect(controller.playerRate, 2.0, reason: 'the playlists play, which show keyframes only above 2.0');
      expect(player.calls, ['cancelQueue', 'rate 3.0', 'rate 2.0', queueFile('tok1', 46)]);
      expect(lines('hand over adopted'), [
        {'kind': 'rate', 'by': 'cancel', 'why': 'rate'},
      ]);
      handOver(46);
      expect(controller.playerRate, 3.0);
      expect(player.calls.last, 'rate 3.0');
      expect(player.sources, hasLength(1));
    });

    test('a load since the cancel: nothing adopted, the step\'s token let go', () async {
      final controller = await stepQueued();
      final answer = player.cancelAnswer = Completer<bool>();
      await controller.setQuality(80);
      await settle();
      expect(engine.released, contains('tok2'));
      answer.complete(true);
      await settle();
      expect(lines('hand over adopted'), isEmpty);
      expect(controller.playing!.quality, 80);
    });
  });

  group('the step\'s timing', () {
    test('ready only after its second: queued 1.1 s of the playhead ahead, its file never made again', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      final gate = engine.fastGate = Completer<void>();
      await controller.setRate(3.0);
      await settle();
      at(60);
      gate.complete();
      await settle();
      expect(player.calls, ['rate 2.0', queueFile('tok2', 62.2)], reason: 'from 60, 1.1 s at 2.0');
      expect(preparedQualities(), [120, 116]);
      expect(engine.fastAsked, ['tok2']);
      expect(lines('fast cap step dropped'), isEmpty);
      handOver(62.2);
      expect(controller.playing!.quality, 116);
    });

    test('ready with its second nearer than its lead: queued its lead from the playhead', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      final gate = engine.fastGate = Completer<void>();
      await controller.setRate(3.0);
      await settle();
      at(44);
      gate.complete();
      await settle();
      expect(player.calls.last, queueFile('tok2', 46.2), reason: '45.2 is 0.6 s away at 2.0, under the file\'s 1.1 s');
      handOver(46.2);
      expect(controller.playing!.quality, 116);
    });

    test('readyFast\'s step picked after its second: queued from the playhead, nothing prepared again', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      controller.readyFast();
      await settle();
      at(80);
      await controller.setRate(3.0);
      expect(player.calls, [queueFile('tok2', 81.1)], reason: '1.1 s at the 1.0 the pick holds');
      expect(preparedQualities(), [120, 116]);
      expect(engine.fastAsked, ['tok2']);
    });

    /// The wall time from a queue sent with the playhead at [queuedFrom] to its hand-over.
    double wallLead(double queuedFrom, {double rate = 2.0}) => (player.queued!.at - queuedFrom) / rate;

    test('a step onto the file: ready within 0.5 s, queued at the second its start was read for; later, its 1.1 s '
        'lead from the playhead', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      for (final (readyAfter, wall) in [(0.0, 1.6), (0.05, 1.55), (0.3, 1.3), (0.5, 1.1), (0.6, 1.1), (1.5, 1.1)]) {
        player = FakePlayer(capabilities: handOverCapabilities);
        engine = FakeEngine();
        final controller = await playingAt();
        final gate = engine.fastGate = Completer<void>();
        await controller.setRate(3.0);
        await settle();
        expect(engine.prepared.last.startSeconds, 45.2, reason: '1.6 s of the playhead at 2.0');
        final from = 42 + readyAfter * 2;
        at(from);
        gate.complete();
        await settle();
        expect(wallLead(from), closeTo(wall, 1e-9), reason: 'ready after $readyAfter s');
        expect(player.queued!.at, readyAfter <= 0.5 ? closeTo(45.2, 1e-9) : greaterThan(45.2));
      }
    });

    test('readyFast\'s step picked any time after the panel opened: 1.1 s, not the 1.6 s the phone logged', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      for (final pickedAfter in [0.0, 0.1, 0.5, 0.93, 2.0, 30.0]) {
        player = FakePlayer(capabilities: handOverCapabilities);
        engine = FakeEngine();
        final controller = await playingAt();
        controller.readyFast();
        await settle();
        final from = 42 + pickedAfter;
        at(from);
        await controller.setRate(3.0);
        expect(preparedQualities(), [120, 116], reason: 'picked after $pickedAfter s');
        expect(wallLead(from, rate: 1.0), closeTo(1.1, 1e-9), reason: 'picked after $pickedAfter s');
      }
    });

    test('a step onto the playlists at 1.0X: 2.5 s, their 2.0 s lead and 0.5 s to get ready', () async {
      final controller = await stepQueued();
      handOver(45.2);
      at(50);
      await controller.setRate(1.0);
      await settle();
      expect(player.calls.last, queueMaster('tok3', 52.5));
      expect(wallLead(50, rate: 1.0), closeTo(2.5, 1e-9));
    });

    test('a step onto the playlists ready late: their 2.0 s lead from the playhead', () async {
      final controller = await stepQueued();
      handOver(45.2);
      at(50);
      final gate = engine.primeGates['tok3'] = Completer<void>();
      await controller.setRate(1.0);
      await settle();
      expect(player.calls.last, 'rate 1.0');
      at(53);
      gate.complete();
      await settle();
      expect(player.calls.last, queueMaster('tok3', 55.0));
    });

    test('a step started under a held finger: planned at the finger\'s rate, which the playhead moves at', () async {
      final controller = await stepQueued();
      handOver(45.2);
      at(46);
      controller.speedUp(2.0);
      await controller.setRate(1.0);
      await settle();
      expect(player.queued!.at, closeTo(51, 1e-9), reason: '2.5 s of the playhead at 2.0');
      expect(player.queued!.rate, 2.0);
      controller.speedUp(null);
    });
  });

  group('a step the player wasn\'t ready for in time: queued again, never the held load', () {
    /// 1080P60 on its file at 3.0X after the step up, back to 1.0X at 46 s: 4K queued on its playlists at 48.5 s.
    Future<PlaybackController> stepDownQueued() async {
      final controller = await stepQueued();
      handOver(45.2);
      at(46);
      player.calls.clear();
      await controller.setRate(1.0);
      await settle();
      expect(player.calls, ['rate 1.0', queueMaster('tok3', 48.5)]);
      player.calls.clear();
      return controller;
    }

    void notReady() => player.emit(QueueDropped(player.queued!.id, 'notReady'));

    test('the phone\'s 3.0X to 1.0X on 4K60: queued again from the playhead with twice the lead while 1080P60 plays '
        'on, with no load and no frame held', () async {
      final controller = await stepDownQueued();
      final loads = lines('load').length;
      at(48);
      notReady();
      await settle();
      expect(player.calls, [queueMaster('tok3', 52.0)], reason: 'from 48, twice the playlists\' 2.0 s at 1.0');
      expect(player.queued!.rate, 1.0);
      expect(player.sources, hasLength(1), reason: 'nothing loaded');
      expect(lines('load'), hasLength(loads));
      expect(stepTimer(), isNull, reason: 'no wait for a held load');
      expect(preparedQualities(), [120, 116, 120], reason: 'its token kept, nothing prepared again');
      expect(engine.released, ['tok1']);
      expect(controller.playing!.quality, 116);
      expect(controller.playerRate, 1.0);
      expect(lines('hand over dropped').single, {'why': 'notReady', 'kind': 'step'});

      handOver(52);
      expect(controller.playing!.quality, 120);
      expect(engine.released, ['tok1', 'tok2']);
      expect(player.sources, hasLength(1));
      expect(lines('fast cap step').last['requeued'], isTrue);
    });

    test('a step onto the file too: twice its 1.1 s lead', () async {
      final controller = await stepQueued();
      at(45);
      notReady();
      await settle();
      expect(player.queued!.at, closeTo(49.4, 1e-9), reason: 'from 45, twice 1.1 s at 2.0');
      expect(player.queued!.rate, 3.0);
      expect(player.sources, hasLength(1));
      expect(controller.playerRate, 2.0, reason: '4K plays on at 2.0 meanwhile');
      handOver(49.4);
      expect(controller.playing!.quality, 116);
      expect(controller.playerRate, 3.0);
    });

    test('dropped again: given up with the item playing on, started again once the item playing is comfortable, then '
        'only by a pick or a seek', () async {
      final controller = await stepDownQueued();
      at(48);
      notReady();
      await settle();
      at(51.5);
      notReady();
      await settle();
      expect(player.calls, [queueMaster('tok3', 52.0)], reason: 'nothing after the second drop');
      expect(player.sources, hasLength(1));
      expect(engine.released, ['tok1', 'tok3']);
      expect(controller.playing!.quality, 116);
      expect(lines('fast cap step dropped').single, {'why': 'notReady', 'to': 120, 'retry': 0});
      expect(timers.active.where((timer) => timer.delay < const Duration(minutes: 1)), isEmpty);

      at(52);
      await settle();
      expect(preparedQualities(), [120, 116, 120], reason: 'not before the item playing is comfortable');
      comfortable(52);
      await settle();
      expect(preparedQualities(), [120, 116, 120, 120]);
      expect(player.calls.last, queueMaster('tok4', 54.5));

      at(54);
      notReady();
      await settle();
      expect(player.calls.last, queueMaster('tok4', 58.0));
      at(57.5);
      notReady();
      await settle();
      comfortable(57.5);
      at(60);
      comfortable(60);
      await settle();
      expect(preparedQualities(), hasLength(4), reason: 'once a give-up: no loop');
      expect(player.sources, hasLength(1));
      expect(controller.playing!.quality, 116);

      await controller.setRate(1.0);
      await settle();
      expect(preparedQualities(), hasLength(5), reason: 'a pick');
      expect(player.calls.last, queueMaster('tok5', 62.5));
      controller.userSeeked(100);
      await settle();
      expect(preparedQualities(), hasLength(6), reason: 'a seek');
      expect(player.calls.last, queueMaster('tok6', 102.5));
    });

    test('queued again within the player\'s 1 s end margin: given up, no load and no frame held', () async {
      final controller = await stepDownQueued();
      player.emit(const DurationChanged(52.5));
      at(48);
      notReady();
      await settle();
      expect(player.calls, isEmpty, reason: '52.0 is past 51.5, which the player refuses');
      expect(stepTimer(), isNull, reason: 'no wait for a held load');
      expect(engine.released, ['tok1', 'tok3']);
      expect(lines('fast cap step dropped').single, {'why': 'end', 'to': 120, 'retry': 0});
      at(52);
      comfortable(52);
      await settle();
      expect(player.sources, hasLength(1));
      expect(preparedQualities(), [120, 116, 120], reason: 'not started again so near the end');
      expect(controller.playing!.quality, 116);
    });

    test('dropped by the player for the end: given up, no held load at its second', () async {
      final controller = await stepDownQueued();
      at(48);
      player.emit(QueueDropped(player.queued!.id, 'end'));
      await settle();
      expect(stepTimer(), isNull);
      at(48.5);
      await settle();
      expect(player.calls, isEmpty);
      expect(player.sources, hasLength(1));
      expect(engine.released, ['tok1', 'tok3']);
      expect(controller.playing!.quality, 116);
      expect(lines('fast cap step dropped').single['why'], 'end');
    });

    test('a step up given up after the comfort check\'s try too: one held load, and 3.0X plays as picked', () async {
      final controller = await stepQueued();
      final fellBack = <String>[];
      final sub = controller.fastFellBack.listen(fellBack.add);
      addTearDown(sub.cancel);
      at(45);
      notReady();
      await settle();
      expect(player.queued!.at, closeTo(49.4, 1e-9));
      at(49);
      notReady();
      await settle();
      expect(controller.playerRate, 2.0, reason: 'given up once, it waits for the item playing to be comfortable');
      comfortable(49);
      await settle();
      expect(preparedQualities(), [120, 116, 116]);
      expect(player.queued!.source.master, FakeEngine.fastOf('tok3'));
      expect(player.queued!.at, closeTo(52.2, 1e-9));
      at(52);
      notReady();
      await settle();
      expect(player.queued!.at, closeTo(56.4, 1e-9));
      expect(player.sources, hasLength(1));
      player.calls.clear();

      at(56);
      notReady();
      await settle();
      expect(player.sources, hasLength(2), reason: 'exactly one load');
      expect(player.loaded!.master, FakeEngine.fastOf('tok3'));
      expect(player.loaded!.holdFrame, isTrue);
      expect(player.loaded!.startSeconds, closeTo(56, 1e-9));
      expect(player.calls.last, 'rate 3.0');
      expect(controller.playerRate, 3.0);
      expect(controller.playing!.quality, 116);
      expect(lines('fast cap step').last['requeued'], isTrue);
      expect(fellBack, isEmpty);

      comfortable(60);
      at(60);
      await settle();
      expect(player.sources, hasLength(2), reason: 'no loop');
      expect(preparedQualities(), hasLength(3));
    });

    test('a step up given up after the comfort check\'s try too, in the last seconds: no held load, the last frames '
        'play on', () async {
      final controller = await stepQueued();
      player.emit(const DurationChanged(57.5));
      at(45);
      notReady();
      await settle();
      at(49);
      notReady();
      await settle();
      comfortable(49);
      await settle();
      at(52);
      notReady();
      await settle();
      expect(player.queued!.at, closeTo(56.4, 1e-9), reason: 'before the player\'s 56.5');
      player.calls.clear();

      at(56.55);
      notReady();
      await settle();
      expect(player.sources, hasLength(1), reason: 'a load here would draw after the end');
      expect(player.calls, isEmpty);
      expect(stepTimer(), isNull);
      expect(lines('fast cap step dropped').last, {'why': 'end', 'to': 116, 'retry': 0});
      expect(engine.released, ['tok2', 'tok3']);
      expect(controller.playing!.quality, 120);
      expect(controller.playerRate, 2.0);
    });

    test('a step down given up after the comfort check\'s try too: nothing loaded, the picture plays on', () async {
      final controller = await stepDownQueued();
      at(48);
      notReady();
      await settle();
      at(51.5);
      notReady();
      await settle();
      comfortable(51.5);
      await settle();
      expect(player.calls.last, queueMaster('tok4', 54.0));
      at(53.5);
      notReady();
      await settle();
      at(57);
      notReady();
      await settle();
      expect(player.sources, hasLength(1));
      expect(player.loaded!.holdFrame, isFalse);
      expect(stepTimer(), isNull);
      expect(controller.playing!.quality, 116);
      expect(controller.playerRate, 1.0);
      expect(lines('fast cap step dropped').map((line) => line['why']), ['notReady', 'notReady']);
    });

    test('the held load stays where the item playing can\'t go on: it ended', () async {
      final controller = await stepDownQueued();
      at(48);
      player.emit(const StatusChanged(PlayerStatus.ended));
      notReady();
      await settle();
      expect(player.loaded!.master, FakeEngine.masterOf('tok3'));
      expect(player.loaded!.holdFrame, isTrue);
      expect(controller.playing!.quality, 120);
    });

    test('a drop for another reason keeps the held load at its second', () async {
      final controller = await stepDownQueued();
      at(48);
      player.emit(QueueDropped(player.queued!.id, 'late'));
      await settle();
      expect(player.calls, isEmpty);
      at(48.5);
      await settle();
      expect(player.loaded!.master, FakeEngine.masterOf('tok3'));
      expect(player.loaded!.holdFrame, isTrue);
      expect(controller.playing!.quality, 120);
    });
  });

  group('a held 2.0X through a switch', () {
    test('a switch queued under the finger starts and commits at it', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      handOver(44);
      controller.speedUp(2.0);
      player.calls.clear();
      await controller.setRate(1.0);
      await settle();
      expect(player.queued!.rate, 2.0, reason: 'the playlists start at the rate of the finger');
      handOver(45.25);
      expect(player.calls.last, 'rate 2.0');
      expect(controller.playerRate, 1.0);
      controller.speedUp(null);
    });

    test('a finger down after the queue: the queue and its readied player stay, the commit puts 2.0', () async {
      final controller = await stepQueued();
      handOver(45.2);
      at(46);
      await controller.setRate(1.0);
      await settle();
      final id = player.queued!.id;
      controller.speedUp(2.0);
      expect(player.queued!.id, id);
      expect(player.calls, isNot(contains('cancelQueue')));
      handOver(48.5);
      expect(player.calls.last, 'rate 2.0');
      expect(controller.playerRate, 1.0);
      controller.speedUp(null);
    });

    test('a switch under 1 s away is left as queued', () async {
      final controller = await stepQueued();
      handOver(45.2);
      await controller.setRate(1.0);
      await settle();
      expect(player.queued!.at, closeTo(47.7, 1e-9));
      at(47);
      final id = player.queued!.id;
      controller.speedUp(2.0);
      expect(player.queued!.id, id);
      handOver(47.7);
      expect(player.calls.last, 'rate 2.0', reason: 'the commit puts the finger\'s rate');
    });
  });

  group('ids', () {
    test('a stale QueueDropped for a cancelled queue neither drops the next nor loads', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      final first = player.queued!.id;
      controller.userSeeked(100);
      await settle();
      final second = player.queued!.id;
      expect(second, isNot(first));
      player.calls.clear();
      player.emit(QueueDropped(first, 'late'));
      await settle();
      expect(player.calls, isEmpty);
      expect(player.sources, hasLength(1));
      expect(lines('hand over dropped'), isEmpty);
      handOver(102);
      expect(controller.playerRate, 3.0);
      expect(lines('hand over').single['kind'], 'rate');
    });

    test('a stale HandedOver for a queue whose cancel answered is ignored', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      final first = player.queued!.id;
      controller.userSeeked(100);
      await settle();
      player.emit(HandedOver(id: first, seconds: 44, gapMs: 0));
      expect(controller.playerRate, 2.0);
      expect(lines('hand over'), isEmpty);
      expect(lines('hand over adopted'), isEmpty);
    });
  });

  group('the clock at the hand-over', () {
    test('a playhead behind the clock never moves it back; the new rate is taken', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      player.emit(PositionChanged(seconds: 43.9, hostMs: time.clock.nowMs(), rate: 2));
      time.advance(100);
      expect(controller.clock.seconds, closeTo(44.1, 1e-9));
      handOver(44.0);
      expect(controller.clock.seconds, closeTo(44.1, 1e-9));
      expect(controller.clock.rate, 3.0);
      time.advance(100);
      expect(controller.clock.seconds, closeTo(44.4, 1e-9));
    });
  });

  group('the held load stays', () {
    test('paused: no queue', () async {
      final controller = await playingAt();
      paused();
      await controller.setRate(3.0);
      await settle();
      expect(player.calls.where((call) => call.startsWith('queue')), isEmpty);
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      expect(player.loaded!.holdFrame, isTrue);
      expect(player.loaded!.autoplay, isFalse);
    });

    test('paused while queued: cancelled, then the held load', () async {
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      at(43);
      paused();
      await settle();
      expect(player.calls, isNot(contains('cancelQueue')), reason: 'not before the pause has lasted');
      timers.pauseLasts();
      await settle();
      expect(player.calls, containsAllInOrder(['cancelQueue', fast('tok1')]));
      expect(player.loaded!.holdFrame, isTrue);
      expect(player.loaded!.autoplay, isFalse);
      expect(controller.playerRate, 3.0);
    });

    test('a step paused while queued: cancelled, then its held load where it stands', () async {
      final controller = await stepQueued();
      at(45);
      paused();
      await settle();
      expect(player.calls, isEmpty, reason: 'not before the pause has lasted');
      timers.pauseLasts();
      await settle();
      expect(player.calls, containsAllInOrder(['cancelQueue', fast('tok2')]));
      expect(player.loaded!.startSeconds, closeTo(45, 1e-9));
      expect(controller.playing!.quality, 116);
      expect(engine.released, ['tok1']);
    });

    test('a player that can\'t hand over never queues', () async {
      player = FakePlayer(capabilities: heldCapabilities);
      final controller = await playingAt();
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, ['rate 2.0', fast('tok1'), 'rate 3.0']);
      expect(player.loaded!.holdFrame, isTrue);
      expect(controller.playerRate, 3.0);
    });
  });

  group('readyFast: no wait before the switch', () {
    test('the file of the token playing, asked once per token; the pick then queues at once', () async {
      final controller = await playingAt();
      final gate = engine.fastGate = Completer<void>();
      controller.readyFast();
      controller.readyFast();
      expect(engine.fastAsked, ['tok1']);
      gate.complete();
      await settle();
      expect(player.calls, isEmpty, reason: 'nothing switches at 1.0');
      engine.fastGate = null;
      await controller.setRate(3.0);
      expect(player.calls, ['rate 2.0', queueFile('tok1', 44)]);
      expect(engine.fastAsked, ['tok1']);

      await controller.setRate(1.0);
      await settle();
      controller.readyFast();
      expect(engine.fastAsked, ['tok1']);
    });

    test('a stream 3.0X caps: its step prepared, primed and its file made, switching only on the pick', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      controller.readyFast();
      await settle();
      expect(preparedQualities(), [120, 116]);
      expect(engine.prepared.last.startSeconds, 43.1, reason: '1.1 s of the playhead at 1.0, which the pick holds');
      expect(engine.primedAsked, ['tok2']);
      expect(engine.fastAsked, ['tok2'], reason: 'never a file of the 4K token');
      expect(player.calls, isEmpty);
      expect(stepTimer(), isNull);
      expect(controller.playing!.quality, 120);

      at(42);
      await controller.setRate(3.0);
      expect(player.calls, [queueFile('tok2', 43.1)], reason: 'its own second, 1.1 s away at 1.0');
      expect(preparedQualities(), [120, 116], reason: 'nothing prepared again');
      handOver(43.1);
      expect(controller.playing!.quality, 116);
    });

    test('never picked, the step is kept 60 s past its second, then let go', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      controller.readyFast();
      await settle();
      at(100);
      expect(engine.released, isEmpty);
      at(108);
      expect(engine.released, ['tok2']);
      expect(lines('fast cap step dropped').single['why'], 'unused');
      expect(controller.playing!.quality, 120);
    });

    test('a pick other than 3.0X drops it', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      controller.readyFast();
      await settle();
      await controller.setRate(1.5);
      expect(engine.released, ['tok2']);
      expect(player.calls, ['rate 1.5']);
    });

    test('never for a cached part', () async {
      final library = FakeOfflineLibrary.demo();
      final controller = make();
      await controller.openLocal(() async => localVideoOf((await library.playback(7003))!));
      playing();
      controller.readyFast();
      await settle();
      expect(engine.fastAsked, isEmpty);
      expect(engine.prepared, isEmpty);
    });

    test('nothing on a player that plays 3× from the playlists', () async {
      player = FakePlayer();
      final controller = await playingAt();
      controller.readyFast();
      await settle();
      expect(engine.fastAsked, isEmpty);
    });
  });

  group('the cap by what the decoder is asked for', () {
    Future<PlaybackController> at3x(List<int> ids, {int quality = 120, Map<int, String?> fps = const {}}) async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf(ids, fps: fps));
      player = FakePlayer(capabilities: heldCapabilities);
      final controller = await playingAt(quality: quality);
      await controller.setRate(3.0);
      await settle();
      return controller;
    }

    test('4K60 at 3.0X caps', () async {
      await at3x([120, 116, 80]);
      expect(preparedQualities(), [120, 116]);
      expect(lines('fast cap rule'), [
        {'w': 3840, 'h': 2160, 'fps': 59.94, 'rate': 3.0, 'capped': true},
      ]);
    });

    test('4K with no frame rate counts as 60: it caps', () async {
      await at3x([120, 116, 80], fps: {120: null});
      expect(preparedQualities(), [120, 116]);
      expect(lines('fast cap rule').single['fps'], 60.0);
    });

    test('4K30 at 3.0X plays as it is, from its own file', () async {
      final controller = await at3x([120, 116, 80], fps: {120: '29.970'});
      expect(preparedQualities(), [120]);
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      expect(controller.playing!.quality, 120);
      expect(lines('fast cap rule').single['capped'], isFalse);
      expect(lines('fast cap'), isEmpty);
    });

    test('4K60 at 2.0X is within the load', () {
      final stream = DashStream.fromJson({
        'id': 120,
        'baseUrl': '',
        'width': 3840,
        'height': 2160,
        'frameRate': '60',
        'SegmentBase': {'Initialization': '0-1', 'indexRange': '2-3'},
      });
      expect(PlaybackController.decodeLoad(stream, 2.0), PlaybackController.fileDecodeMax);
      expect(PlaybackController.decodeLoad(stream, 3.0), greaterThan(PlaybackController.fileDecodeMax));
      expect(
        PlaybackController.frameRateOf(
          DashStream.fromJson({
            'id': 120,
            'baseUrl': '',
            'frameRate': '30000/1001',
            'SegmentBase': {'Initialization': '0-1', 'indexRange': '2-3'},
          }),
        ),
        closeTo(29.97, 0.01),
      );
    });

    test('4K60 at 2.0X: no step, nothing but the rate', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      await controller.setRate(2.0);
      await settle();
      expect(player.calls, ['rate 2.0']);
      expect(preparedQualities(), [120]);
      expect(controller.playing!.quality, 120);
    });

    test('1080P60 never caps', () async {
      final controller = await at3x([116, 80], quality: 116);
      expect(preparedQualities(), [116]);
      expect(controller.playing!.quality, 116);
      expect(lines('fast cap rule').single['capped'], isFalse);
    });

    for (final (qn, name) in [(125, '真彩 HDR'), (126, '杜比视界')]) {
      test('$name 4K30 at 3.0X plays as it is', () async {
        final controller = await at3x([126, 125, 120, 116], quality: qn, fps: {126: '29.970', 125: '29.970'});
        expect(preparedQualities(), [qn]);
        expect(controller.playing!.quality, qn);
        expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      });
    }

    test('the label while loading at 3.0X reads the usual 4K60 capped, the answer\'s own once in', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80], fps: {120: '29.970'}));
      final controller = make();
      await controller.setRate(3.0);
      expect(controller.choiceCeiling, 116);
      await controller.openVideo(bv, cid: p1);
      expect(controller.choiceCeiling, 120);
    });
  });

  group('a pick up across the cap with its step ready: 4K keeps 1.0 until the hand-over', () {
    FakeTimer? holdTimer() => stepTimer();

    /// 4K60 at 1.0X at 42 s, the panel's step ready, 3.0X picked: the 1080P60 file queued 1.1 s ahead at 1.0.
    Future<PlaybackController> held() async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      controller.readyFast();
      await settle();
      await controller.setRate(3.0);
      expect(player.calls, [queueFile('tok2', 43.1)], reason: 'no rate in place');
      expect(controller.playerRate, 1.0);
      expect(controller.rate, 3.0);
      player.calls.clear();
      return controller;
    }

    void ended(String why) => expect(lines('rate hold ended'), [
      {'why': why},
    ]);

    test('one change: the step\'s item starts at 3.0, which the hand-over puts', () async {
      final controller = await held();
      expect(player.queued!.rate, 3.0);
      expect(lines('rate held'), [
        {'rate': 1.0, 'to': 116},
      ]);
      expect(holdTimer()!.delay, const Duration(milliseconds: 2100), reason: '1.1 s to its second, then 1 s spare');
      at(43);
      await settle();
      expect(player.calls, isEmpty);

      handOver(43.1);
      expect(player.calls, ['rate 3.0']);
      expect(controller.playerRate, 3.0);
      expect(controller.playing!.quality, 116);
      expect(holdTimer(), isNull);
      ended('handOver');
    });

    test('a step not ready yet: 2.0 in place at once, and its queue later changes nothing more', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      final gate = engine.fastGate = Completer<void>();
      controller.readyFast();
      await settle();
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, ['rate 2.0']);
      expect(controller.playerRate, 2.0);
      gate.complete();
      await settle();
      expect(player.calls, ['rate 2.0', queueFile('tok2', 44.2)]);
      expect(lines('rate held'), isEmpty);
    });

    test('from 2.0X nothing is held: the rate already plays', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      await controller.setRate(2.0);
      controller.readyFast();
      await settle();
      expect(engine.prepared.last.startSeconds, 44.2);
      player.calls.clear();
      await controller.setRate(3.0);
      expect(player.calls, [queueFile('tok2', 44.2), 'rate 2.0']);
      expect(lines('rate held'), isEmpty);
    });

    test('a hand-over that never comes: 2.0 in place once it is late, the queue kept', () async {
      final controller = await held();
      holdTimer()!.fire();
      expect(player.calls, ['rate 2.0']);
      expect(controller.playerRate, 2.0);
      ended('late');
      handOver(43.1);
      expect(player.calls, ['rate 2.0', 'rate 3.0']);
      expect(controller.playing!.quality, 116);
    });

    test('dropped as not ready: 2.0 in place, and the step queued again from the playhead at 2.0', () async {
      final controller = await held();
      at(43);
      player.emit(QueueDropped(player.queued!.id, 'notReady'));
      await settle();
      expect(player.calls, ['rate 2.0', queueFile('tok2', 47.4)], reason: 'from 43, twice 1.1 s at 2.0');
      expect(holdTimer(), isNull);
      ended('notReady');
      handOver(47.4);
      expect(controller.playerRate, 3.0);
    });

    test('dropped for the end: 2.0 in place, the step given up', () async {
      final controller = await held();
      player.emit(QueueDropped(player.queued!.id, 'end'));
      await settle();
      expect(player.calls, ['rate 2.0']);
      expect(controller.playerRate, 2.0);
      expect(lines('fast cap step dropped').single['why'], 'end');
      ended('end');
    });

    test('a seek: 2.0 in place, the step readied again from the new second', () async {
      final controller = await held();
      controller.userSeeked(100);
      await settle();
      expect(player.calls, ['rate 2.0', 'cancelQueue', queueFile('tok3', 103.2)]);
      expect(controller.playerRate, 2.0);
      expect(holdTimer(), isNull);
      ended('seek');
    });

    test('the small window: 2.0 at once, the switch after it closes', () async {
      final controller = await held();
      player.emit(const PictureInPictureChanged(true));
      expect(player.calls, ['rate 2.0']);
      player.emit(QueueDropped(player.queued!.id, 'pip'));
      await settle();
      expect(player.calls, ['rate 2.0']);
      ended('pip');
      at(50);
      player.emit(const PictureInPictureChanged(false));
      await settle();
      expect(player.calls.last, queueFile('tok2', 52.2));
      handOver(52.2);
      expect(controller.playerRate, 3.0);
    });

    test('the app going away: 2.0 at once', () async {
      final controller = await held();
      controller.inBackground = true;
      expect(player.calls, ['rate 2.0']);
      expect(controller.playerRate, 2.0);
      ended('background');
    });

    test('a held finger: the page puts its rate, and 2.0 at its let-go; the hand-over still puts 3.0', () async {
      final controller = await held();
      controller.speedUp(2.0);
      expect(player.calls, isEmpty, reason: 'the page puts the finger\'s rate');
      expect(controller.playerRate, 2.0, reason: 'what the page puts at the let-go');
      ended('finger');
      controller.speedUp(null);
      expect(holdTimer(), isNull);
      handOver(43.1);
      expect(player.calls, ['rate 3.0']);
    });

    test('a pick back under the cap: the queue cancelled, the new rate put once', () async {
      final controller = await held();
      await controller.setRate(1.5);
      await settle();
      expect(player.calls, ['cancelQueue', 'rate 1.5']);
      expect(controller.playerRate, 1.5);
      expect(holdTimer(), isNull);
      ended('rate');
    });

    test('a second pick that still wants the step: the hold, queue and timer kept, the hand-over puts it', () async {
      final controller = await held();
      final timer = holdTimer();
      await controller.setRate(2.5);
      await settle();
      expect(player.calls, isEmpty, reason: 'no 2.0 on the 4K playing');
      expect(controller.playerRate, 1.0);
      expect(controller.rate, 2.5);
      expect(player.queued!.at, 43.1);
      expect(holdTimer(), same(timer));
      expect(lines('rate hold ended'), isEmpty);

      handOver(43.1);
      expect(player.calls, ['rate 2.5']);
      expect(controller.playerRate, 2.5);
      expect(controller.playing!.quality, 116);
      ended('handOver');
    });

    test('a second pick at 2.0X no longer wants the step: the queue cancelled, 2.0 put once', () async {
      final controller = await held();
      await controller.setRate(2.0);
      await settle();
      expect(player.calls, ['cancelQueue', 'rate 2.0']);
      expect(controller.playerRate, 2.0);
      expect(holdTimer(), isNull);
      ended('rate');
    });

    test('paused while held: the step\'s held load at 3.0, never 2.0 in place', () async {
      final controller = await held();
      at(42.5);
      paused();
      timers.pauseLasts();
      await settle();
      expect(player.calls, containsAllInOrder(['cancelQueue', fast('tok2'), 'rate 3.0']));
      expect(player.calls, isNot(contains('rate 2.0')));
      expect(controller.playerRate, 3.0);
      ended('held');
    });
  });

  group('review findings', () {
    /// 4K60 capped at 3.0X, then back at 1.0X with the 4K prepare failing once: the part stays at 1080P60.
    Future<PlaybackController> stuck() async {
      final controller = await stepQueued();
      handOver(45.2);
      playing();
      at(46);
      engine.prepareErrors.add(const PlaybackError(PlaybackErrorKind.noSource));
      await controller.setRate(1.0);
      await settle();
      expect(lines('fast cap step dropped').single['why'], 'failed');
      expect(controller.playing!.quality, 116);
      player.calls.clear();
      return controller;
    }

    test('4a: a dropped step is started again by the same quality picked', () async {
      final controller = await stuck();
      await controller.setQuality(120);
      await settle();
      expect(preparedQualities(), [120, 116, 120, 120]);
      expect(player.calls, [queueMaster('tok3', 48.5)]);
      handOver(48.5);
      expect(controller.playing!.quality, 120);
    });

    test('4a: and by a seek', () async {
      final controller = await stuck();
      controller.userSeeked(100);
      await settle();
      expect(engine.prepared.last.startSeconds, 102.5);
      expect(player.calls, [queueMaster('tok3', 102.5)]);
      handOver(102.5);
      expect(controller.playing!.quality, 120);
    });

    test('4a: never by itself', () async {
      await stuck();
      at(60);
      await settle();
      expect(engine.prepared, hasLength(3));
    });

    test('4b: fastFellBack fires once per token with the reason', () async {
      player = FakePlayer(capabilities: heldCapabilities);
      engine.fastErrors.addAll(const [
        PlaybackError(PlaybackErrorKind.noSidx),
        PlaybackError(PlaybackErrorKind.noSidx),
      ]);
      final controller = await playingAt();
      final fell = <String>[];
      controller.fastFellBack.listen(fell.add);
      await controller.setRate(3.0);
      await settle();
      expect(fell, ['noSidx']);
      await controller.setRate(1.0);
      await controller.setRate(3.0);
      await settle();
      expect(fell, ['noSidx'], reason: 'the same token');
      await controller.setQuality(80);
      await settle();
      expect(fell, ['noSidx', 'noSidx'], reason: 'a new token');
    });

    test('4b: the file failing in the player fires too', () async {
      player = FakePlayer(capabilities: heldCapabilities);
      final controller = await playingAt();
      final fell = <String>[];
      controller.fastFellBack.listen(fell.add);
      await controller.setRate(3.0);
      await settle();
      player.emit(const PlayerFailed('解码失败', formatRejected: true));
      await settle();
      expect(fell, ['player']);
    });

    test('4b: so does a step up that fails, leaving 4K at 2.0', () async {
      http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
      final controller = await playingAt();
      final fell = <String>[];
      controller.fastFellBack.listen(fell.add);
      engine.primedErrors.add(const PlaybackError(PlaybackErrorKind.noSource));
      await controller.setRate(3.0);
      await settle();
      expect(controller.playerRate, 2.0);
      expect(fell, ['failed']);
    });

    test('4b: nothing at 2.0X or below, nor while the file is still being made', () async {
      final controller = await playingAt();
      final fell = <String>[];
      controller.fastFellBack.listen(fell.add);
      engine.fastGate = Completer<void>();
      await controller.setRate(3.0);
      await settle();
      expect(fell, isEmpty);
    });

    test(
      '4c: a 竖屏 warm made at 1.0X is picked again under the cap after the rate crosses, from the same answer',
      () async {
        http.routes[Canned.playUrlPath] = (200, playUrlOf([120, 116, 80]));
        player = FakePlayer(capabilities: heldCapabilities);
        final controller = await playingAt();
        await controller.warm(next, cid: nextCid, detail: nextDetail());
        expect([for (final request in engine.warmed) request.choice.video.id], [120]);
        final calls = http.to(Canned.playUrlPath).length;

        await controller.setRate(3.0);
        await settle();
        await controller.warm(next, cid: nextCid, detail: nextDetail());
        expect([for (final request in engine.warmed) request.choice.video.id], [120, 116]);
        expect(http.to(Canned.playUrlPath), hasLength(calls), reason: 'no second call');

        await controller.warm(next, cid: nextCid, detail: nextDetail());
        expect(engine.warmed, hasLength(2), reason: 'held as it is while the ceiling stands');

        await controller.openVideo(next, cid: nextCid);
        await settle();
        expect(lines('load').where((line) => line['warm'] == 'hit'), hasLength(1));
        expect(controller.playing!.quality, 116);
      },
    );
  });

  group('a stall during a pending switch', () {
    test('read as paused for an instant, then buffering: the step stays queued and plays on', () async {
      final controller = await stepQueued();
      at(45);
      paused();
      player.emit(const StatusChanged(PlayerStatus.buffering));
      await settle();
      expect(player.calls, isEmpty, reason: 'no cancel, no held load');
      expect(timers.activeWith(const Duration(milliseconds: PlaybackController.pauseSettleMs)), isNull);
      expect(lines('hand over cancelled'), isEmpty);
      expect(controller.loadWillPlay, isFalse, reason: 'not loading');
      expect(player.queued!.at, 45.2);

      playing();
      handOver(45.2);
      expect(controller.playing!.quality, 116);
      expect(player.calls, ['rate 3.0']);
      expect(lines('fast cap step').single['paused'], isNull, reason: 'committed as playing');
    });

    test('read as paused, then playing: nothing is cut', () async {
      final controller = await stepQueued();
      at(45);
      paused();
      playing();
      await settle();
      expect(player.calls, isEmpty);
      handOver(45.2);
      expect(controller.playing!.quality, 116);
    });

    test('buffering: the step stays queued, the playlists\' switch too', () async {
      final controller = await stepQueued();
      at(45);
      player.emit(const StatusChanged(PlayerStatus.buffering));
      await settle();
      expect(player.calls, isEmpty);
      expect(timers.activeWith(const Duration(milliseconds: PlaybackController.pauseSettleMs)), isNull);
      handOver(45.2);
      expect(controller.playing!.quality, 116);

      at(46);
      player.calls.clear();
      await controller.setRate(1.0);
      await settle();
      expect(player.calls.last, startsWith('queue'));
      player.emit(const StatusChanged(PlayerStatus.buffering));
      await settle();
      expect(player.calls.last, startsWith('queue'), reason: 'still queued');
      expect(lines('hand over cancelled'), isEmpty);
    });

    test(
      'a stall read as paused keeps the play state: a dropped queue after it requeues, never a paused load',
      () async {
        await stepQueued();
        at(45);
        paused();
        player.emit(const StatusChanged(PlayerStatus.buffering));
        player.emit(QueueDropped(player.queued!.id, 'notReady'));
        await settle();
        expect(player.calls.single, startsWith('queue'), reason: 'queued again, nothing loaded');
        expect(player.sources, hasLength(1));
      },
    );
  });
}

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/playback/codec_memory.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/playback/playback_tuning.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player/playback_clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player.dart';
import 'fakes.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;

const handOverCapabilities = PlayerCapabilities(
  pictureInPicture: true,
  frameCapture: true,
  fastNeedsFile: true,
  handOver: true,
);

String queueFile(String token, double at) => 'queue ${FakeEngine.fastOf(token)} at $at';
String queueMaster(String token, double at) => 'queue ${FakeEngine.masterOf(token)} at $at';

/// The measuring runs' variants of a 3.0X switch across the cap, and the decision trace they read.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('reading the environment', () {
    test('the defaults are today\'s constants, and an empty environment gives them', () {
      const tuning = PlaybackTuning();
      expect(tuning.trace, isFalse);
      expect(tuning.hold, isTrue);
      expect(tuning.fileStepLeadSeconds, 1.1);
      expect(tuning.playlistsStepLeadSeconds, 2.0);
      expect(tuning.stepReadySeconds, 0.5);
      expect(tuning.fileStepLeadSeconds, PlaybackController.fileStepLeadSeconds);
      expect(tuning.playlistsStepLeadSeconds, PlaybackController.playlistsStepLeadSeconds);
      expect(tuning.stepReadySeconds, PlaybackController.stepReadySeconds);
      expect(PlaybackTuning.fromEnvironment(const {}), tuning);
      expect(PlaybackTuning.fromEnvironment(const {'HOME': '/home'}), tuning);
    });

    test('each variable sets its own variant', () {
      final tuning = PlaybackTuning.fromEnvironment(const {
        'BILIFAST_TRACE': '1',
        'BILIFAST_HOLD': '0',
        'BILIFAST_STEP_LEAD_FILE': '0.8',
        'BILIFAST_STEP_LEAD_PLAYLIST': ' 1.5 ',
        'BILIFAST_STEP_READY': '0',
      });
      expect(tuning.trace, isTrue);
      expect(tuning.hold, isFalse);
      expect(tuning.fileStepLeadSeconds, 0.8);
      expect(tuning.playlistsStepLeadSeconds, 1.5);
      expect(tuning.stepReadySeconds, 0.0);
      expect(PlaybackTuning.fromEnvironment(const {'BILIFAST_HOLD': '1'}).hold, isTrue);
    });

    test('a value it can\'t take keeps the default', () {
      final tuning = PlaybackTuning.fromEnvironment(const {
        'BILIFAST_TRACE': 'yes',
        'BILIFAST_HOLD': 'off',
        'BILIFAST_STEP_LEAD_FILE': '-1',
        'BILIFAST_STEP_LEAD_PLAYLIST': 'NaN',
        'BILIFAST_STEP_READY': 'soon',
      });
      expect(tuning, const PlaybackTuning());
    });

    test('the variants are logged only when the trace is on or one differs', () {
      final logs = MemorySink();
      final logger = Logger(session: 'test')..add(logs);
      const PlaybackTuning().logVariants(logger);
      expect(logs.events, isEmpty, reason: 'a normal launch logs nothing new');

      const PlaybackTuning(hold: false, fileStepLeadSeconds: 0.8).logVariants(logger);
      expect(logs.events.single.msg, 'trace variants');
      expect(
        {for (final MapEntry(:key, :value) in logs.events.single.f.entries) key: value.toJson()},
        {'trace': false, 'hold': 0, 'leadFile': 0.8, 'leadPlaylist': 2.0, 'ready': 0.5},
      );
    });
  });

  group('the launch\'s variables on iOS', () {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late MemorySink logs;
    late List<MethodCall> calls;

    setUp(() {
      logs = MemorySink();
      calls = [];
    });

    tearDown(() => messenger.setMockMethodCallHandler(PlaybackTuning.launchChannel, null));

    Logger logger() => Logger(session: 'test')..add(logs);

    test('come from Swift\'s channel, become the launch\'s tuning and are logged', () async {
      messenger.setMockMethodCallHandler(PlaybackTuning.launchChannel, (call) async {
        calls.add(call);
        return {'BILIFAST_TRACE': '1', 'BILIFAST_HOLD': '0', 'BILIFAST_STEP_LEAD_FILE': '0.8'};
      });
      final tuning = await PlaybackTuning.load(isIOS: true, logger: logger());
      expect(calls.single.method, 'env');
      expect(tuning, const PlaybackTuning(trace: true, hold: false, fileStepLeadSeconds: 0.8));
      expect(PlaybackTuning.launch, same(tuning), reason: 'what the first controller is made with');
      expect(logs.events.single.msg, 'trace variants');
    });

    test('none set: the defaults, and nothing logged', () async {
      messenger.setMockMethodCallHandler(PlaybackTuning.launchChannel, (call) async => <String, String>{});
      final tuning = await PlaybackTuning.load(isIOS: true, logger: logger());
      expect(tuning, const PlaybackTuning());
      expect(PlaybackTuning.launch, same(tuning));
      expect(logs.events, isEmpty);
    });

    test('a channel that fails leaves the defaults, and says so without its text', () async {
      messenger.setMockMethodCallHandler(PlaybackTuning.launchChannel, (call) async {
        throw PlatformException(code: 'broken', message: 'not for the log');
      });
      final tuning = await PlaybackTuning.load(isIOS: true, logger: logger());
      expect(tuning, const PlaybackTuning());
      expect(logs.events.single.msg, 'launch variables unread');
      expect(logs.events.single.f['error']!.toJson(), 'broken');
    });

    test('elsewhere the process environment is read, and the channel never asked', () async {
      messenger.setMockMethodCallHandler(PlaybackTuning.launchChannel, (call) async {
        calls.add(call);
        return null;
      });
      final tuning = await PlaybackTuning.load(isIOS: false, logger: logger());
      expect(calls, isEmpty);
      expect(PlaybackTuning.launch, same(tuning));
    });
  });

  group('the controller', () {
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

    List<Map<String, Object?>> lines(String msg) => [
      for (final event in logs.events)
        if (event.msg == msg) {for (final MapEntry(:key, :value) in event.f.entries) key: value.toJson()},
    ];

    List<Map<String, Object?>> decisions(String d) => [
      for (final line in lines('trace decision'))
        if (line['d'] == d) line,
    ];

    void at(double seconds) {
      time.advance(PlaybackClock.jumpSettleMs);
      player.emit(PositionChanged(seconds: seconds, hostMs: time.clock.nowMs(), rate: 1));
    }

    void handOver(double seconds) => player.emit(HandedOver(id: player.queued?.id ?? 0, seconds: seconds, gapMs: 0));

    FakeTimer? holdTimer() => timers.active.where((timer) => timer.delay < const Duration(minutes: 1)).singleOrNull;

    /// 4K60 at 1.0X playing at 42 s.
    Future<PlaybackController> playingAt([PlaybackTuning tuning = const PlaybackTuning()]) async {
      final controller = PlaybackController(
        client: BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger()),
        engine: engine,
        player: player,
        quality: 120,
        codecMemory: CodecMemory(),
        clock: time.clock,
        now: () => now,
        startTimer: timers.start,
        logger: logger(),
        tuning: tuning,
      );
      made.add(controller);
      await controller.openVideo(bv, cid: p1);
      player.emit(const StatusChanged(PlayerStatus.playing));
      at(42);
      player.calls.clear();
      return controller;
    }

    /// The speed panel readies the 1080P60 step, then 3.0X is picked.
    Future<PlaybackController> pickedReady([PlaybackTuning tuning = const PlaybackTuning()]) async {
      final controller = await playingAt(tuning);
      controller.readyFast();
      await settle();
      await controller.setRate(3.0);
      return controller;
    }

    group('the hold', () {
      test('on, as today: 4K keeps 1.0 until the hand-over', () async {
        final controller = await pickedReady();
        expect(engine.prepared.last.startSeconds, 43.1);
        expect(player.calls, [queueFile('tok2', 43.1)]);
        expect(controller.playerRate, 1.0);
        expect(lines('rate held'), hasLength(1));
      });

      test('off: 2.0 in place at once, the panel\'s step planned at 2.0, as before the hold', () async {
        final controller = await pickedReady(const PlaybackTuning(hold: false));
        expect(engine.prepared.last.startSeconds, 44.2, reason: '1.1 s of the playhead at 2.0');
        expect(player.calls, [queueFile('tok2', 44.2), 'rate 2.0']);
        expect(controller.playerRate, 2.0);
        expect(lines('rate held'), isEmpty);
        expect(holdTimer(), isNull);
        handOver(44.2);
        expect(player.calls.last, 'rate 3.0');
        expect(controller.playing!.quality, 116);
      });
    });

    group('the leads', () {
      test('the file\'s lead plans the panel\'s step and times the hold\'s let-go', () async {
        await pickedReady(const PlaybackTuning(fileStepLeadSeconds: 0.8));
        expect(engine.prepared.last.startSeconds, 42.8);
        expect(player.calls, [queueFile('tok2', 42.8)]);
        expect(holdTimer()!.delay, const Duration(milliseconds: 1800), reason: '0.8 s to its second, then 1 s spare');
      });

      test('the ready time plans a step a pick starts', () async {
        final controller = await playingAt(const PlaybackTuning(stepReadySeconds: 0.2));
        await controller.setRate(3.0);
        await settle();
        expect(player.calls.first, 'rate 2.0');
        expect(player.queued!.at, closeTo(44.6, 1e-9), reason: '42 + 2.0 x (1.1 + 0.2)');
      });

      test('the playlists\' lead plans a step down, and a requeue takes twice it', () async {
        final controller = await playingAt(const PlaybackTuning(playlistsStepLeadSeconds: 1.5));
        await controller.setRate(3.0);
        await settle();
        handOver(45.2);
        at(46);
        player.calls.clear();
        await controller.setRate(1.0);
        await settle();
        expect(player.calls, ['rate 1.0', queueMaster('tok3', 48.0)], reason: '46 + 1.0 x (1.5 + 0.5)');
        at(47);
        player.emit(QueueDropped(player.queued!.id, 'notReady'));
        await settle();
        expect(player.calls.last, queueMaster('tok3', 50.0), reason: 'from 47, twice 1.5 s at 1.0');
      });
    });

    group('the trace', () {
      test('off: no trace lines, and the lines a decision already has stay as they are', () async {
        await pickedReady();
        player.emit(QueueDropped(player.queued!.id, 'notReady'));
        await settle();
        expect(lines('trace decision'), isEmpty);
        expect(lines('rate picked').single, {'rate': 3.0, 'from': 1.0});
        expect(lines('rate held').single, {'rate': 1.0, 'to': 116});
        expect(lines('hand over dropped').single, {'why': 'notReady', 'kind': 'step'});
        expect(lines('rate hold ended').single, {'why': 'notReady'});
      });

      test('on: the panel\'s step planned, its lead, the queue, the hold and the pick', () async {
        final controller = await playingAt(const PlaybackTuning(trace: true));
        controller.readyFast();
        await settle();
        expect(decisions('step').single, {
          'ms': isA<int>(),
          'd': 'step',
          'way': 'up',
          'kind': 'file',
          'lead': 1.1,
          'at': 43.1,
          'pos': 42.0,
          'rate': 1.0,
          'armed': false,
        });

        at(42.5);
        await controller.setRate(3.0);
        expect(lines('rate picked').single, {'rate': 3.0, 'from': 1.0, 'ms': isA<int>()});
        final lead = decisions('lead').single;
        expect(lead, containsPair('kind', 'file'));
        expect(lead, containsPair('lead', 1.1));
        expect(lead, containsPair('at', 43.6));
        expect(lead, containsPair('plan', 43.1));
        expect(lead, containsPair('pos', 42.5));
        expect(lead, containsPair('rate', 1.0));
        expect(lead, containsPair('ahead', 1.1));
        expect(lead, containsPair('why', 'picked'), reason: 'its planned second was nearer than its lead at the pick');
        expect(lead.keys, containsAll(['ms', 'prepMs', 'waitedMs']));
        expect(decisions('queue').single, {
          'ms': isA<int>(),
          'd': 'queue',
          'kind': 'step',
          'item': 'file',
          'at': 43.6,
          'rate': 3.0,
          'pos': 42.5,
          'ahead': 1.1,
        });
        expect(lines('rate held').single, {
          'rate': 1.0,
          'to': 116,
          'why': 'ready',
          'at': 43.6,
          'dueMs': 2100,
          'ms': isA<int>(),
        });
        expect(decisions('pick').single, {'ms': isA<int>(), 'd': 'pick', 'rate': 3.0, 'how': 'hold'});
      });

      test('on: a planned second still a lead ahead is on time', () async {
        final controller = await playingAt(const PlaybackTuning(trace: true));
        controller.readyFast();
        await settle();
        await controller.setRate(3.0);
        expect(decisions('lead').single['why'], 'ahead');
      });

      test('on: the drop, the hold\'s end with the rate it put, the requeue, then the give-up', () async {
        await pickedReady(const PlaybackTuning(trace: true));
        at(43);
        player.emit(QueueDropped(player.queued!.id, 'notReady'));
        await settle();
        expect(lines('hand over dropped').single, {'why': 'notReady', 'kind': 'step', 'ms': isA<int>()});
        expect(lines('rate hold ended').single, {'why': 'notReady', 'put': 2.0, 'ms': isA<int>()});
        final requeue = decisions('lead').last;
        expect(requeue, containsPair('why', 'requeue'));
        expect(requeue, containsPair('at', 47.4));
        expect(requeue, containsPair('ahead', 2.2));
        expect(requeue, containsPair('rate', 2.0));
        expect(decisions('queue').last, containsPair('at', 47.4));

        at(45);
        player.emit(QueueDropped(player.queued!.id, 'notReady'));
        await settle();
        expect(decisions('giveUp').single, containsPair('how', 'park'));
        expect(lines('fast cap step dropped').single, {'why': 'notReady', 'to': 116, 'retry': 0, 'ms': isA<int>()});
      });

      test('on: each pick says what it chose', () async {
        final controller = await playingAt(const PlaybackTuning(trace: true, hold: false));
        controller.readyFast();
        await settle();
        await controller.setRate(3.0);
        expect(decisions('pick').last, containsPair('how', 'ready'));
        expect(decisions('pick').last, containsPair('put', 2.0));
        handOver(44.2);

        at(46);
        await controller.setRate(1.0);
        await settle();
        expect(decisions('pick').last, containsPair('how', 'step'), reason: 'back down to 4K');
        expect(decisions('step').last, containsPair('way', 'down'));
        expect(decisions('step').last, containsPair('kind', 'playlist'));

        controller.speedUp(2.0);
        expect(decisions('pick').last, containsPair('how', 'finger'));
      });

      test('on: a pick on one token asks for its file, then queues it', () async {
        http.routes[Canned.playUrlPath] = (200, playUrlOf([116, 80]));
        final controller = await playingAt(const PlaybackTuning(trace: true));
        await controller.setRate(3.0);
        expect(decisions('pick').single, {'ms': isA<int>(), 'd': 'pick', 'rate': 3.0, 'how': 'askFile', 'put': 2.0});
        await settle();
        expect(decisions('queue').single, containsPair('kind', 'rate'));
        expect(decisions('queue').single, containsPair('item', 'file'));
        expect(decisions('queue').single, containsPair('at', 44.0));
      });
    });
  });
}

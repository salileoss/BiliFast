import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/offline/fake_offline_library.dart';
import 'package:bilifast/offline/page/offline_playback.dart';
import 'package:bilifast/playback/codec_memory.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/playback/shared_engine.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player/playback_clock.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player.dart';
import 'fakes.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;
const p2 = 137649200;
const next = 'BV1Nx411c7mD';
const nextCid = 222;

const iosCapabilities = PlayerCapabilities(pictureInPicture: true, frameCapture: true, fastNeedsFile: true);

String master(String token) => 'load ${FakeEngine.masterOf(token)}';
String fast(String token) => 'load ${FakeEngine.fastOf(token)}';

/// [inner], whose loads hold until [gate] (as it stood when the load was sent) completes: natively the item is in the
/// player at once, and the call returns later.
final class GatedPlayer implements BiliPlayer {
  GatedPlayer(this.inner);

  final FakePlayer inner;
  Completer<void>? gate;

  @override
  PlayerCapabilities get capabilities => inner.capabilities;

  @override
  Stream<PlayerEvent> get events => inner.events;

  @override
  Widget buildView() => inner.buildView();

  @override
  Future<void> load(PlayerSource source) async {
    final held = gate;
    await inner.load(source);
    if (held != null) await held.future;
  }

  @override
  Future<void> unload() => inner.unload();

  @override
  Future<void> queue(PlayerSource source, {required double at, required double rate, required int id}) =>
      inner.queue(source, at: at, rate: rate, id: id);

  @override
  Future<bool> cancelQueue() => inner.cancelQueue();

  @override
  Future<void> play() => inner.play();

  @override
  Future<void> pause() => inner.pause();

  @override
  Future<void> seek(double seconds, {bool precise = false}) => inner.seek(seconds, precise: precise);

  @override
  Future<void> setRate(double rate) => inner.setRate(rate);

  @override
  Future<void> setMuted(bool muted) => inner.setMuted(muted);

  @override
  bool get muted => inner.muted;

  @override
  Future<void> setKeepAwake(bool on) => inner.setKeepAwake(on);

  @override
  Future<void> setFit(FitMode fit) => inner.setFit(fit);

  @override
  Future<void> setMirrored(bool mirrored) => inner.setMirrored(mirrored);

  @override
  Future<void> setForwardBuffer(Duration ahead) => inner.setForwardBuffer(ahead);

  @override
  Future<void> startPictureInPicture() => inner.startPictureInPicture();

  @override
  Future<void> stopPictureInPicture() => inner.stopPictureInPicture();

  @override
  Future<void> setAutoPictureInPicture(bool enabled) => inner.setAutoPictureInPicture(enabled);

  @override
  Future<void> setRestorable(bool restorable) => inner.setRestorable(restorable);

  @override
  Future<void> setBackgroundPlayback(bool enabled) => inner.setBackgroundPlayback(enabled);

  @override
  Future<void> setNowPlaying(NowPlayingInfo? info) => inner.setNowPlaying(info);

  @override
  Future<bool> captureFrame() => inner.captureFrame();

  @override
  Future<void> dispose() => inner.dispose();
}

VideoDetail nextDetail() => VideoDetail.fromJson({
  'bvid': next,
  'aid': 2,
  'title': '下一个',
  'owner': {'mid': 3, 'name': 'UP'},
  'pages': [
    {'cid': nextCid, 'page': 1, 'part': '', 'duration': 60},
  ],
});

/// Above 2.0× a player that needs the file (iOS) plays `prepareFast`'s plain file, and the playlists at 2.0× and
/// below; Windows plays every rate from the playlists.
void main() {
  late CannedHttp http;
  late FakeEngine engine;
  late FakePlayer player;
  late GatedPlayer gated;
  late ManualClock time;
  late CodecMemory memory;
  late MemorySink logs;
  late DateTime now;
  late List<PlaybackController> made;

  setUp(() {
    // 1080P60, which 3× plays as it is; fast_cap_test holds the streams above it down.
    http = Canned.http()..routes[Canned.playUrlPath] = (200, Canned.playUrl().replaceAll('"id":120', '"id":116'));
    engine = FakeEngine();
    player = FakePlayer(capabilities: iosCapabilities);
    time = ManualClock(10000);
    memory = CodecMemory();
    logs = MemorySink();
    now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    made = [];
  });

  tearDown(() {
    for (final controller in made) {
      controller.dispose();
    }
  });

  PlaybackController make({
    PlaybackEngine? on,
    Future<PlaybackEngine> Function()? startEngine,
    PlaybackMode mode = PlaybackMode.btr,
  }) {
    final logger = Logger(session: 'test')..add(logs);
    final client = BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger);
    gated = GatedPlayer(player);
    final controller = PlaybackController(
      client: client,
      engine: on ?? engine,
      startEngine: startEngine,
      player: gated,
      mode: mode,
      codecMemory: memory,
      clock: time.clock,
      now: () => now,
      startTimer: FakeTimers().start,
      logger: logger,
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

  /// Playing part 1 at [seconds], from its file at 3.0×.
  Future<PlaybackController> onFile({double seconds = 42}) async {
    final controller = make();
    await controller.openVideo(bv, cid: p1);
    playing();
    at(seconds);
    await controller.setRate(3.0);
    await settle();
    expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
    playing();
    at(seconds);
    player.calls.clear();
    return controller;
  }

  group('the switch', () {
    test('3.0X on the playlists: 2.0 at once and the file asked, then the same second on the file at 3.0', () async {
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      at(42);
      player.calls.clear();
      final gate = engine.fastGate = Completer<void>();

      await controller.setRate(3.0);
      expect(player.calls, ['rate 2.0']);
      expect(engine.fastAsked, ['tok1']);
      expect(controller.rate, 3.0, reason: 'the panel shows the rate chosen');
      expect(controller.playerRate, 2.0);

      gate.complete();
      await settle();
      expect(player.calls, ['rate 2.0', fast('tok1'), 'rate 3.0']);
      expect(player.loaded!.startSeconds, closeTo(42, 1e-9));
      expect(player.loaded!.autoplay, isTrue);
      expect(controller.playerRate, 3.0);
      expect(engine.prepared, hasLength(1), reason: 'the same source: nothing is prepared again');
      expect(engine.released, isEmpty);
      expect(lines('load').last['file'], isTrue);
      expect(lines('fast file').single['switch'], isTrue);
    });

    test('a rate above 2.0 on the file is only a setRate', () async {
      final controller = await onFile();
      await controller.setRate(2.5);
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, ['rate 2.5', 'rate 3.0']);
      expect(engine.fastAsked, ['tok1']);
    });

    for (final rate in [1.0, 2.0]) {
      test('${rate}X from the file: the playlists at the same second and that rate, put on the player', () async {
        final controller = await onFile(seconds: 50);
        await controller.setRate(rate);
        await settle();
        expect(player.calls, [master('tok1'), 'rate $rate'], reason: 'AVPlayer would keep 3.0 for the playlists');
        expect(player.loaded!.startSeconds, closeTo(50, 1e-9));
        expect(player.loaded!.autoplay, isTrue);
        expect(controller.playerRate, rate);
        expect(lines('load').last['file'], isFalse);
        expect(engine.prepared, hasLength(1));
      });
    }

    test('the next load at 1.0X puts nothing more: the player is back at 1.0', () async {
      final controller = await onFile();
      await controller.setRate(1.0);
      await settle();
      player.calls.clear();
      await controller.setQuality(80);
      await settle();
      expect(player.calls.last, master('tok2'));
    });

    test('a paused video stays paused through a switch either way', () async {
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      player.emit(const StatusChanged(PlayerStatus.paused));
      at(30);
      await controller.setRate(3.0);
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      expect(player.loaded!.autoplay, isFalse);
      expect(player.loaded!.startSeconds, closeTo(30, 1e-9));
      player.emit(const StatusChanged(PlayerStatus.paused));
      await controller.setRate(1.0);
      await settle();
      expect(player.loaded!.master, FakeEngine.masterOf('tok1'));
      expect(player.loaded!.autoplay, isFalse);
      expect(player.calls, isNot(contains('play')));
    });

    test('a switch is a reload: no new first frame, and the danmaku clock starts at the second', () async {
      final marks = <PlaybackMark>[];
      final controller = make();
      controller.marks.listen(marks.add);
      await controller.openVideo(bv, cid: p1);
      playing();
      at(42);
      await controller.setRate(3.0);
      await settle();
      expect(controller.clock.seconds, closeTo(42, 1e-9));
      playing();
      expect(controller.hasPlayed, isTrue);
      expect(lines('first frame').single['timed'], isTrue);
      expect(marks.whereType<FirstFrame>(), hasLength(1));
      expect(controller.phase, PlaybackPhase.playing);
    });

    test('the file landing before the first frame: that first frame is not timed', () async {
      final marks = <PlaybackMark>[];
      final controller = make();
      controller.marks.listen(marks.add);
      await controller.setRate(3.0);
      await controller.openVideo(bv, cid: p1);
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      playing();
      await settle();
      expect(lines('first frame').single['timed'], isFalse, reason: 'it would cover two loads and the index');
      expect(controller.stats.value.firstFrameMs, isNull);
      expect(marks.whereType<FirstFrame>().single.timed, isFalse);
    });

    test('a pause while the switch loads is kept: the next loads start paused, and its start is no stall', () async {
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      at(42);
      await controller.setRate(3.0);
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      expect(player.loaded!.autoplay, isTrue);
      player.emit(const StatusChanged(PlayerStatus.buffering));
      player.emit(const StatusChanged(PlayerStatus.paused));
      expect(engine.stalls, isEmpty);

      await controller.setRate(1.0);
      await settle();
      expect(player.loaded!.master, FakeEngine.masterOf('tok1'));
      expect(player.loaded!.autoplay, isFalse);
      await controller.setQuality(80);
      await settle();
      expect(player.loaded!.master, FakeEngine.masterOf('tok2'));
      expect(player.loaded!.autoplay, isFalse);
      expect(player.calls, isNot(contains('play')));
    });

    test('a pause on the way back to the playlists is kept too', () async {
      final controller = await onFile();
      final loading = gated.gate = Completer<void>();
      unawaited(controller.setRate(1.0));
      await settle();
      unawaited(controller.setRate(3.0));
      await settle();
      gated.gate = null;
      loading.complete();
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      player.emit(const StatusChanged(PlayerStatus.paused));
      await controller.setQuality(80);
      await settle();
      expect(player.loaded!.autoplay, isFalse);
    });

    test('once the switched item plays, a later reload starts as any other', () async {
      final controller = await onFile();
      await controller.setRate(1.0);
      await settle();
      playing();
      player.emit(const StatusChanged(PlayerStatus.buffering));
      expect(engine.stalls, ['tok1'], reason: 'played, so a wait is a stall');
      playing();
      await controller.setMode(PlaybackMode.direct);
      await settle();
      expect(player.loaded!.master, FakeEngine.masterOf('tok2'));
      player.emit(const StatusChanged(PlayerStatus.paused));
      await controller.setMode(PlaybackMode.btr);
      await settle();
      expect(player.loaded!.master, FakeEngine.masterOf('tok3'));
      expect(player.loaded!.autoplay, isTrue);
    });

    test('before anything played, the paused a start seek reports leaves the load to play', () async {
      final controller = make();
      await controller.setRate(3.0);
      await controller.openVideo(bv, cid: p1, start: 42);
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      player.emit(const StatusChanged(PlayerStatus.paused));
      await controller.setQuality(80);
      await settle();
      expect(player.loaded!.autoplay, isTrue);
    });

    test('a known address loads the file directly, asked once for the token', () async {
      final controller = await onFile();
      await controller.setRate(1.0);
      await settle();
      player.calls.clear();
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, [fast('tok1'), 'rate 3.0']);
      expect(engine.fastAsked, ['tok1']);
    });
  });

  group('the held frame: only a switch keeps the picture up while its item loads', () {
    List<(Uri, bool)> loads() => [for (final source in player.sources) (source.master, source.holdFrame)];

    test('onto the file and back to the playlists', () async {
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      at(42);
      await controller.setRate(3.0);
      await settle();
      playing();
      at(50);
      await controller.setRate(1.0);
      await settle();
      expect(loads(), [
        (FakeEngine.masterOf('tok1'), false),
        (FakeEngine.fastOf('tok1'), true),
        (FakeEngine.masterOf('tok1'), true),
      ]);
    });

    test('the file failing in the player: the way back to the playlists is a switch too', () async {
      await onFile(seconds: 60);
      player.emit(const PlayerFailed('解码失败', formatRejected: true));
      await settle();
      expect(loads().last, (FakeEngine.masterOf('tok1'), true));
    });

    test('the open, a quality change, a new part, a mode change, a reload and a fallback hold nothing', () async {
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      await controller.setQuality(80);
      await settle();
      await controller.openVideo(bv, cid: p2);
      await settle();
      await controller.setMode(PlaybackMode.direct);
      await settle();
      engine.restartOnEnsure = true;
      await controller.appResumed();
      await settle();
      await controller.setMode(PlaybackMode.btr);
      await settle();
      playing();
      player.emit(const PlayerFailed('网络连接失败', domain: 'NSURLErrorDomain', code: -1005));
      await settle();
      expect(controller.fellBack, isTrue);
      expect(player.sources, hasLength(7));
      expect(loads().map((load) => load.$2), everyElement(isFalse));
    });

    test('at 3.0X a quality change loads the playlists as it always did; only the switch after it holds', () async {
      final controller = await onFile();
      player.sources.clear();
      await controller.setQuality(80);
      await settle();
      expect(loads(), [(FakeEngine.masterOf('tok2'), false), (FakeEngine.fastOf('tok2'), true)]);
    });
  });

  group('the file not to be had', () {
    test('an index it cannot make: one warn line, 2.0 for the token, never asked again, and each pick above 2.0 '
        'says why', () async {
      engine.fastErrors.add(const PlaybackError(PlaybackErrorKind.noSidx));
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      player.calls.clear();
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, ['rate 2.0']);
      expect(lines('fast file failed, staying at 2x').single['retry'], isFalse);
      expect(lines('fast file unavailable'), isEmpty, reason: 'the first pick only learns it now');
      expect(controller.playerRate, 2.0);
      expect(controller.rate, 3.0);

      await controller.setRate(1.0);
      expect(lines('fast file unavailable'), isEmpty, reason: '1.0 needs no file');
      await controller.setRate(3.0);
      await controller.setRate(2.5);
      await settle();
      expect(player.calls, ['rate 2.0', 'rate 1.0', 'rate 2.0', 'rate 2.0']);
      expect(engine.fastAsked, ['tok1']);
      expect(lines('fast file failed, staying at 2x'), hasLength(1));
      expect(lines('fast file unavailable'), [
        {'why': 'noSidx'},
        {'why': 'noSidx'},
      ]);
      expect(logs.events.where((event) => event.msg == 'fast file unavailable').map((event) => event.level).toSet(), {
        LogLevel.info,
      });
    });

    test('a failed read: the next pick above 2.0 asks once more, and the file plays when it comes', () async {
      engine.fastErrors.add(const PlaybackError(PlaybackErrorKind.noSource));
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      at(42);
      player.calls.clear();
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, ['rate 2.0']);
      expect(lines('fast file failed, staying at 2x').single['retry'], isTrue);
      expect(engine.fastAsked, ['tok1'], reason: 'nothing asks again by itself');

      await controller.setRate(1.0);
      await controller.setRate(3.0);
      await settle();
      expect(engine.fastAsked, ['tok1', 'tok1']);
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      expect(player.calls.last, 'rate 3.0');
      expect(lines('fast file unavailable'), isEmpty);
    });

    test('the file failing in the player: back to the playlists at 2.0, no codec blamed, not asked again', () async {
      final controller = await onFile(seconds: 60);
      player.emit(const PlayerFailed('解码失败', formatRejected: true));
      await settle();
      expect(player.calls, [master('tok1'), 'rate 2.0']);
      expect(player.loaded!.startSeconds, closeTo(60, 1e-9));
      expect(memory.failedKinds, isEmpty);
      expect(controller.phase, isNot(PlaybackPhase.failed));
      expect(lines('fast file failed, back to the playlists'), hasLength(1));
      expect(lines('codec failed'), isEmpty);

      await controller.setRate(1.0);
      await controller.setRate(3.0);
      await settle();
      expect(player.calls.last, 'rate 2.0');
      expect(engine.fastAsked, ['tok1']);
      expect(lines('fast file unavailable'), [
        {'why': 'player'},
      ]);
    });

    test('a new token asks again whatever the last one could not have', () async {
      engine.fastErrors.add(const PlaybackError(PlaybackErrorKind.noSidx));
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      await controller.setRate(3.0);
      await settle();
      await controller.setQuality(80);
      await settle();
      expect(engine.fastAsked, ['tok1', 'tok2']);
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
    });
  });

  group('a stale answer', () {
    test('after the part changed: the old file is never loaded, the new part asks its own', () async {
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      final gate = engine.fastGate = Completer<void>();
      await controller.setRate(3.0);
      await controller.openVideo(bv, cid: p2);
      expect(engine.fastAsked, ['tok1', 'tok2']);
      gate.complete();
      await settle();
      expect(player.calls, isNot(contains(fast('tok1'))));
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      expect(lines('fast file failed, staying at 2x'), isEmpty, reason: 'the released token\'s answer is no one\'s');
    });

    test('after the rate came down: nothing loads, and the address serves the next 3.0X', () async {
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      final gate = engine.fastGate = Completer<void>();
      await controller.setRate(3.0);
      await controller.setRate(1.0);
      player.calls.clear();
      gate.complete();
      await settle();
      expect(player.calls, isEmpty);
      expect(lines('fast file').single['switch'], isFalse);
      await controller.setRate(3.0);
      await settle();
      expect(player.calls, [fast('tok1'), 'rate 3.0']);
    });
  });

  group('a load still on its way: the player holds its item from the moment it is sent', () {
    test('a rate above 2.0 while the switch to the file loads is only a setRate: one load of the file', () async {
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      at(42);
      final asked = engine.fastGate = Completer<void>();
      await controller.setRate(3.0);
      player.calls.clear();
      final loading = gated.gate = Completer<void>();
      asked.complete();
      await settle();
      unawaited(controller.setRate(2.5));
      await settle();
      gated.gate = null;
      loading.complete();
      await settle();
      expect(player.calls.where((call) => call == fast('tok1')), hasLength(1));
      expect(player.calls.last, 'rate 2.5');
    });

    test('2.0 or below while a reload from the file loads is only a setRate: one load of the playlists', () async {
      final controller = await onFile();
      final loading = gated.gate = Completer<void>();
      unawaited(controller.setMode(PlaybackMode.direct));
      await settle();
      unawaited(controller.setRate(1.0));
      await settle();
      gated.gate = null;
      loading.complete();
      await settle();
      expect(player.calls.where((call) => call == master('tok2')), hasLength(1));
      expect(player.calls, isNot(contains(master('tok1'))));
      expect(player.calls.last, 'rate 1.0');
    });

    test(
      'back above 2.0 while the switch to the playlists loads: the file again, never 3.0 on the playlists',
      () async {
        final controller = await onFile();
        final loading = gated.gate = Completer<void>();
        unawaited(controller.setRate(1.0));
        await settle();
        unawaited(controller.setRate(3.0));
        await settle();
        gated.gate = null;
        loading.complete();
        await settle();
        final from = player.calls.indexOf(master('tok1'));
        final to = player.calls.indexOf(fast('tok1'), from);
        expect(to, greaterThan(from));
        expect(player.calls.sublist(from, to), isNot(contains('rate 3.0')));
        expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
        expect(player.calls.last, 'rate 3.0');
      },
    );

    test(
      '3.0X while a fallback to direct prepares: the failing source is never switched, the new one asks its own',
      () async {
        final controller = make();
        await controller.openVideo(bv, cid: p1);
        playing();
        at(42);
        await controller.setRate(3.0);
        await settle();
        await controller.setRate(1.0);
        await settle();
        expect(player.loaded!.master, FakeEngine.masterOf('tok1'));
        playing();
        final preparing = engine.prepareGate = Completer<void>();
        player.calls.clear();
        player.emit(const PlayerFailed('网络连接失败', domain: 'NSURLErrorDomain', code: -1005));
        await settle();
        await controller.setRate(3.0);
        await settle();
        expect(player.calls, ['rate 2.0'], reason: 'the address known for the failing token is not used');
        expect(engine.fastAsked, ['tok1']);

        engine.prepareGate = null;
        preparing.complete();
        await settle();
        expect(controller.fellBack, isTrue);
        expect(player.calls, ['rate 2.0', master('tok2'), 'rate 2.0', fast('tok2'), 'rate 3.0']);
        expect(engine.fastAsked, ['tok1', 'tok2']);
        expect(engine.prepared, hasLength(2));
      },
    );

    test('2.0 or below while a reload from the file prepares: the source being replaced is left as it is', () async {
      final controller = await onFile();
      final preparing = engine.prepareGate = Completer<void>();
      unawaited(controller.setMode(PlaybackMode.direct));
      await settle();
      await controller.setRate(1.0);
      await settle();
      expect(player.calls, ['rate 1.0']);
      engine.prepareGate = null;
      preparing.complete();
      await settle();
      expect(player.calls, ['rate 1.0', master('tok2')]);
      expect(engine.fastAsked, ['tok1']);
    });

    test(
      'the file failing while a reload prepares: the reload replaces it, nothing goes back to its playlists',
      () async {
        final controller = await onFile();
        final preparing = engine.prepareGate = Completer<void>();
        unawaited(controller.setMode(PlaybackMode.direct));
        await settle();
        player.emit(const PlayerFailed('解码失败', formatRejected: true));
        await settle();
        expect(player.calls, isEmpty);
        engine.prepareGate = null;
        preparing.complete();
        await settle();
        expect(player.calls, isNot(contains(master('tok1'))));
        expect(player.calls, [master('tok2'), 'rate 2.0', fast('tok2'), 'rate 3.0']);
      },
    );

    test('direct mode: the load onto the file tells the engine its second', () async {
      final controller = make(mode: PlaybackMode.direct);
      await controller.openVideo(bv, cid: p1);
      playing();
      at(42);
      engine.playheads.clear();
      await controller.setRate(3.0);
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok1'));
      expect(engine.playheads.map((reading) => (reading.token, reading.seconds)), contains(('tok1', 42.0)));
    });
  });

  group('every load path at 3.0X: the playlists at 2.0, then the file', () {
    test('a new part', () async {
      final controller = await onFile();
      final gate = engine.fastGate = Completer<void>();
      await controller.openVideo(bv, cid: p2);
      expect(player.calls, containsAllInOrder([master('tok2'), 'rate 2.0']));
      expect(player.calls, isNot(contains('rate 3.0')));
      expect(engine.released, contains('tok1'));
      expect(controller.playerRate, 2.0);
      gate.complete();
      await settle();
      expect(player.calls.sublist(player.calls.length - 2), [fast('tok2'), 'rate 3.0']);
    });

    test('a quality change', () async {
      final controller = await onFile();
      await controller.setQuality(80);
      await settle();
      expect(player.calls, containsAllInOrder([master('tok2'), 'rate 2.0', fast('tok2'), 'rate 3.0']));
      expect(engine.fastAsked, ['tok1', 'tok2']);
    });

    test('a mode change', () async {
      final controller = await onFile();
      await controller.setMode(PlaybackMode.direct);
      await settle();
      expect(engine.prepared.last.mode, PlaybackMode.direct);
      expect(player.calls, containsAllInOrder([master('tok2'), 'rate 2.0', fast('tok2'), 'rate 3.0']));
    });

    test('a direct source hears its playhead only while its file plays: the engine paces the file by it', () async {
      final controller = await onFile();
      await controller.setMode(PlaybackMode.direct);
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      engine.playheads.clear();
      time.advance(PlaybackController.engineFeedMs);
      at(50);
      expect(engine.playheads.map((reading) => (reading.token, reading.seconds)), [('tok2', 50.0)]);
      expect(engine.buffers.where((report) => report.token == 'tok2'), isEmpty);
      await controller.setRate(1.0);
      await settle();
      expect(player.loaded!.master, FakeEngine.masterOf('tok2'));
      engine.playheads.clear();
      time.advance(PlaybackController.engineFeedMs);
      at(55);
      expect(engine.playheads, isEmpty);
    });

    test('the local server restarted', () async {
      final controller = await onFile();
      engine.restartOnEnsure = true;
      await controller.appResumed();
      await settle();
      expect(player.calls, containsAllInOrder([master('tok2'), 'rate 2.0', fast('tok2'), 'rate 3.0']));
    });

    test('BTR failing on the playlists goes direct, and the direct source is asked for its file', () async {
      final controller = make();
      await controller.openVideo(bv, cid: p1);
      playing();
      final gate = engine.fastGate = Completer<void>();
      await controller.setRate(3.0);
      player.emit(const PlayerFailed('网络连接失败', domain: 'NSURLErrorDomain', code: -1005));
      await settle();
      expect(controller.fellBack, isTrue);
      expect(player.loaded!.master, FakeEngine.masterOf('tok2'));
      expect(engine.fastAsked, ['tok1', 'tok2']);
      gate.complete();
      await settle();
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
      expect(player.calls.last, 'rate 3.0');
    });

    test('a story warm taken by its open', () async {
      now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 3 * 3600) * 1000);
      final controller = await onFile();
      await controller.warm(next, cid: nextCid, detail: nextDetail());
      await controller.openVideo(next, cid: nextCid);
      await settle();
      expect(lines('load').where((line) => line['warm'] == 'hit'), hasLength(1));
      expect(player.calls, containsAllInOrder([master('tok2'), 'rate 2.0', fast('tok2'), 'rate 3.0']));
    });

    test('a 离线缓存 part', () async {
      final library = FakeOfflineLibrary.demo();
      final controller = make();
      await controller.setRate(3.0);
      await controller.openLocal(() async => localVideoOf((await library.playback(7003))!));
      await settle();
      expect(player.calls, containsAllInOrder([master('local1'), 'rate 2.0', fast('local1'), 'rate 3.0']));
    });
  });

  test('a player that plays 3× from the playlists (Windows) never asks for the file', () async {
    player = FakePlayer();
    final controller = make();
    await controller.openVideo(bv, cid: p1);
    playing();
    await controller.setRate(3.0);
    await controller.openVideo(bv, cid: p2);
    await settle();
    expect(player.calls, containsAllInOrder(['rate 3.0', master('tok2'), 'rate 3.0']));
    expect(player.calls, isNot(contains('rate 2.0')));
    expect(engine.fastAsked, isEmpty);
    expect(controller.playerRate, 3.0);
    expect(lines('load').last.containsKey('file'), isFalse);
  });

  group('on the shared engine', () {
    late SharedEngine shared;

    setUp(() {
      shared = SharedEngine(() async => engine, logger: Logger(session: 'test')..add(logs));
    });

    test('a token released while its file is made leaves the engine running for the other pages', () async {
      final controller = make(on: await shared.lease(), startEngine: shared.lease);
      await controller.openVideo(bv, cid: p1);
      playing();
      final gate = engine.fastGate = Completer<void>();
      await controller.setRate(3.0);
      await controller.openVideo(bv, cid: p2);
      expect(engine.released, contains('tok1'));
      gate.complete();
      await settle();
      expect(shared.running, same(engine));
      expect(engine.disposed, isFalse);
      expect(player.loaded!.master, FakeEngine.fastOf('tok2'));
    });

    test('a lease let go while its file is made leaves the engine running', () async {
      final controller = make(on: await shared.lease(), startEngine: shared.lease);
      await controller.openVideo(bv, cid: p1);
      playing();
      final gate = engine.fastGate = Completer<void>();
      await controller.setRate(3.0);
      made.remove(controller);
      controller.dispose();
      await settle();
      gate.complete();
      await settle();
      expect(shared.running, same(engine));
      expect(engine.disposed, isFalse);
    });

    test('an engine that is gone is still taken for gone', () async {
      final controller = make(on: await shared.lease(), startEngine: shared.lease);
      await controller.openVideo(bv, cid: p1);
      playing();
      engine.closed = true;
      await controller.setRate(3.0);
      await settle();
      expect(shared.running, isNull);
    });
  });
}

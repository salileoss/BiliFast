import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player/playback_clock.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player.dart';
import 'fakes.dart';

const bv = 'BV1GJ411x7h7';
const playerInfoPath = '/x/player/wbi/v2';

/// The canned playurl answer with Bilibili's saved progress for this account.
String playUrlSaved({required int seconds, required int cid}) => Canned.playUrl().replaceFirst(
  '"quality":120,',
  '"quality":120,"last_play_time":${seconds * 1000},"last_play_cid":$cid,',
);

/// A view of [bv] in one part.
const onePartView =
    '{"code":0,"data":{"bvid":"$bv","aid":1,"title":"单P","owner":{"mid":1,"name":"UP"},'
    '"pages":[{"cid":137649199,"page":1,"part":"","duration":712}]}}';

/// [onePartView] in a 合集 of one episode.
final seasonView = onePartView.replaceFirst(
  '"pages"',
  '"ugc_season":{"id":1,"title":"合集","sections":[{"id":1,"title":"正片","episodes":['
      '{"aid":1,"cid":137649199,"title":"单P","bvid":"$bv"}]}]},"pages"',
);

void main() {
  late CannedHttp http;
  late FakeEngine engine;
  late FakePlayer player;
  late ManualClock time;
  late MemorySink logs;

  setUp(() {
    http = Canned.http();
    engine = FakeEngine();
    player = FakePlayer();
    time = ManualClock(10000);
    logs = MemorySink();
  });

  PlaybackController make({BiliPlayer? using}) {
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    final logger = Logger(session: 'test')..add(logs);
    final client = BiliClient(transport: http, cookies: CookieJar(Canned.cookies), now: () => now, logger: logger);
    return PlaybackController(
      client: client,
      engine: engine,
      player: using ?? player,
      clock: time.clock,
      now: () => now,
      startTimer: FakeTimers().start,
      logger: logger,
    );
  }

  Map<String, Object> fieldsOf(String msg) => {
    for (final MapEntry(:key, :value) in logs.events.singleWhere((event) => event.msg == msg).f.entries)
      key: switch (value) {
        LogInt(:final value) => value,
        LogString(:final value) => value,
        _ => '$value',
      },
  };

  /// Playing at 45 s of 712.
  void playAt45() {
    player.emit(const StatusChanged(PlayerStatus.playing));
    time.advance(PlaybackClock.jumpSettleMs);
    player.emit(PositionChanged(seconds: 45, hostMs: time.clock.nowMs(), rate: 1));
    player.emit(const DurationChanged(712));
  }

  test('without a part, a video in parts plays the one Bilibili saw last, from where it saw it', () async {
    http.routes[playerInfoPath] = (200, '{"code":0,"data":{"last_play_cid":137649200,"view_points":[]}}');
    http.routes[Canned.playUrlPath] = (200, playUrlSaved(seconds: 30, cid: 137649200));
    final controller = make();
    await controller.openVideo(bv);
    expect(http.to(playerInfoPath).single.url.queryParameters['cid'], '137649199', reason: 'asked with P1');
    expect(controller.page?.page, 2);
    expect(http.to(Canned.playUrlPath).single.url.queryParameters['cid'], '137649200');
    expect(player.loaded?.startSeconds, 30);
  });

  test('a part given plays from its saved position; near the end or saved on another part, from 0', () async {
    http.routes[Canned.playUrlPath] = (200, playUrlSaved(seconds: 300, cid: 137649199));
    final controller = make();
    await controller.openVideo(bv, cid: 137649199);
    expect(http.to(playerInfoPath), isEmpty);
    expect(player.loaded?.startSeconds, 300);

    http.routes[Canned.playUrlPath] = (200, playUrlSaved(seconds: 709, cid: 137649199));
    await controller.openVideo(bv, cid: 137649199);
    expect(player.loaded?.startSeconds, 0, reason: 'finished: the last 5 s start again at 0');

    http.routes[Canned.playUrlPath] = (200, playUrlSaved(seconds: 50, cid: 137649199));
    await controller.openVideo(bv, cid: 137649200);
    expect(player.loaded?.startSeconds, 0, reason: 'the saved position belongs to P1');
  });

  test('a start given wins over the saved position, and a restart keeps the playhead', () async {
    http.routes[Canned.playUrlPath] = (200, playUrlSaved(seconds: 300, cid: 137649199));
    final controller = make();
    await controller.openVideo(bv, cid: 137649199, start: 12);
    expect(player.loaded?.startSeconds, 12);
    await controller.setMode(PlaybackMode.direct);
    expect(player.loaded?.startSeconds, 12, reason: 'the saved position is only for the open');
  });

  test('without the player info, a video in parts plays P1 and logs which', () async {
    final controller = make();
    await controller.openVideo(bv);
    expect(controller.page?.page, 1);
    expect(controller.phase, isNot(PlaybackPhase.failed));
    expect(fieldsOf('player info failed, playing P1'), allOf(containsPair('bvid', bv), containsPair('cid', 137649199)));
  });

  test('a part the video does not have plays P1 and logs which', () async {
    final controller = make();
    await controller.openVideo(bv, cid: 42);
    expect(controller.page?.page, 1);
    expect(fieldsOf('part not in the video, playing P1'), {'bvid': bv, 'cid': 42});
  });

  test('a one-part video does not ask for the player info', () async {
    http.routes[Canned.signedViewPath] = (200, onePartView);
    final controller = make();
    await controller.openVideo(bv);
    expect(http.to(playerInfoPath), isEmpty);
    expect(controller.page?.cid, 137649199);
  });

  test('close stops playback and forgets the video; opens are counted', () async {
    final controller = make();
    await controller.openVideo(bv, cid: 137649199);
    expect(controller.opens, 1);
    controller.close();
    expect(controller.video, isNull);
    expect(controller.page, isNull);
    expect(controller.phase, PlaybackPhase.idle);
    expect(engine.released, isNotEmpty);
    await controller.open(bv);
    expect(controller.opens, 2);
  });

  test('close unloads the player and puts the playhead at 0; the next open still loads', () async {
    final controller = make();
    await controller.openVideo(bv, cid: 137649199, start: 0);
    playAt45();
    expect(controller.currentSeconds, closeTo(45, 1e-6));
    controller.close();
    await settle();
    expect(player.calls.sublist(player.calls.lastIndexOf('pause')), ['pause', 'unload']);
    expect(controller.clock.seconds, 0);
    expect(controller.currentSeconds, 0);
    expect(controller.duration.value, 0);

    await controller.openVideo(bv, cid: 137649199, start: 0);
    expect(player.calls.last, 'load ${FakeEngine.masterOf('tok2')}');
    expect(controller.phase, PlaybackPhase.loading);
  });

  test('a new open reads 0 s from its start, not the last video\'s time until its load', () async {
    final controller = make();
    await controller.openVideo(bv, cid: 137649199, start: 0);
    playAt45();
    final gate = http.gates[Canned.playUrlPath] = Completer<void>();
    final opening = controller.openVideo(bv, cid: 137649200, start: 0);
    await settle();
    expect(controller.page?.page, 2, reason: 'the page shows the player from here');
    expect(controller.clock.seconds, 0);
    expect(controller.currentSeconds, 0);
    expect(controller.duration.value, 0);
    gate.complete();
    await opening;
    expect(player.loaded?.startSeconds, 0);
  });

  test('the rate, fit and mirroring chosen are applied again after every load; the defaults add no calls', () async {
    final controller = make();
    await controller.openVideo(bv, cid: 137649199);
    expect(player.calls.last, startsWith('load'), reason: 'at 1x, fitted and unmirrored nothing more is sent');
    await controller.setRate(1.5);
    await controller.setFit(FitMode.stretch);
    await controller.setMirrored(true);
    expect(player.calls.sublist(player.calls.length - 3), ['rate 1.5', 'fit stretch', 'mirrored true']);
    await controller.openVideo(bv, cid: 137649200);
    await settle();
    final afterLoad = player.calls.sublist(player.calls.lastIndexWhere((call) => call.startsWith('load')));
    expect(afterLoad, containsAll(['rate 1.5', 'fit stretch', 'mirrored true']));
    expect(controller.rate, 1.5);
    expect(controller.fit, FitMode.stretch);
    expect(controller.mirrored, isTrue);
  });

  test('the player info that chose the part is kept for P1 only, and forgotten with the video', () async {
    http.routes[playerInfoPath] = (
      200,
      '{"code":0,"data":{"last_play_cid":137649199,"view_points":[{"type":2,"from":0,"to":10,"content":"开场"}]}}',
    );
    final controller = make();
    await controller.openVideo(bv);
    expect(controller.playerInfoFor(137649199)?.chapters.single.title, '开场');
    expect(controller.playerInfoFor(137649200), isNull);
    await controller.openVideo(bv, cid: 137649200);
    expect(controller.playerInfoFor(137649199), isNull, reason: 'not asked for in this open');
  });

  test('the 合集 comes from the signed view; a view handed in alone gets it once the detail follows', () async {
    http.routes[Canned.signedViewPath] = (200, seasonView);
    final controller = make();
    await controller.openVideo(bv);
    expect(controller.season?.sections.single.episodes.single.bvid, bv);
    const view = VideoView(
      bvid: bv,
      pages: [VideoPage(cid: 137649199, page: 1, part: '', duration: 712)],
    );
    final gate = http.gates[Canned.signedViewPath] = Completer<void>();
    await controller.openVideo(bv, view: view);
    expect(controller.season, isNull);
    gate.complete();
    await settle();
    expect(controller.season?.sections.single.episodes.single.bvid, bv);
  });

  group('a video opened without its detail', () {
    const view = VideoView(
      bvid: bv,
      aid: 1,
      title: '单P',
      pages: [VideoPage(cid: 137649199, page: 1, part: '', duration: 712)],
    );

    test('plays at once, asks for the detail once, and tells its listeners when it lands', () async {
      http.routes[Canned.signedViewPath] = (200, seasonView);
      final gate = http.gates[Canned.signedViewPath] = Completer<void>();
      final controller = make();
      final seen = <VideoDetail?>[];
      controller.addListener(() => seen.add(controller.detail));
      await controller.openVideo(bv, cid: 137649199, view: view);
      expect(player.loaded, isNotNull, reason: 'the stream started while the detail is out');
      expect(http.to(Canned.playUrlPath), hasLength(1));
      expect(controller.detail, isNull);
      gate.complete();
      await settle();
      expect(controller.detail?.bvid, bv);
      expect(seen.last, same(controller.detail));
      expect(http.to(Canned.signedViewPath).single.url.queryParameters['bvid'], bv);
      expect(http.to(Canned.viewPath), isEmpty);
    });

    test('with its detail in the route, asks for nothing', () async {
      http.routes[Canned.signedViewPath] = (200, seasonView);
      final controller = make();
      await controller.openVideo(bv);
      final detail = controller.detail!;
      await controller.openVideo(bv, cid: 137649199, view: view, detail: detail);
      await settle();
      expect(http.to(Canned.signedViewPath), hasLength(1), reason: 'the first open only');
      expect(controller.detail, same(detail));
    });

    test('keeps playing when the detail fails, and asks again on the next open only', () async {
      http.errors[Canned.signedViewPath] = TimeoutException('no answer');
      final controller = make();
      await controller.openVideo(bv, cid: 137649199, view: view);
      await settle();
      expect(controller.phase, isNot(PlaybackPhase.failed));
      expect(player.loaded, isNotNull);
      expect(controller.detail, isNull);
      expect(fieldsOf('detail failed, playing without it'), containsPair('bvid', bv));
      expect(http.to(Canned.signedViewPath), hasLength(1));

      http.errors.remove(Canned.signedViewPath);
      await controller.openVideo(bv, cid: 137649199, view: view);
      await settle();
      expect(http.to(Canned.signedViewPath), hasLength(2));
      expect(controller.detail?.bvid, bv);
    });

    test('drops a detail that lands after another open or a close', () async {
      http.routes[Canned.signedViewPath] = (200, seasonView);
      final controller = make();
      await controller.openVideo(bv);
      final detail = controller.detail!;

      var gate = http.gates[Canned.signedViewPath] = Completer<void>();
      await controller.openVideo(bv, cid: 137649199, view: view);
      await controller.openVideo(bv, cid: 137649199, view: view, detail: detail);
      gate.complete();
      await settle();
      expect(controller.detail, same(detail), reason: "the newer open's own");

      gate = http.gates[Canned.signedViewPath] = Completer<void>();
      await controller.openVideo(bv, cid: 137649199, view: view);
      controller.close();
      gate.complete();
      await settle();
      expect(controller.detail, isNull);
    });

    test('another part opened while the detail is out waits on the same call', () async {
      final gate = http.gates[Canned.signedViewPath] = Completer<void>();
      final controller = make();
      const parts = VideoView(
        bvid: bv,
        pages: [
          VideoPage(cid: 137649199, page: 1, part: '', duration: 712),
          VideoPage(cid: 137649200, page: 2, part: '', duration: 100),
        ],
      );
      await controller.openVideo(bv, cid: 137649199, view: parts);
      await controller.openVideo(bv, cid: 137649200, view: parts);
      gate.complete();
      await settle();
      expect(http.to(Canned.signedViewPath), hasLength(1));
      expect(controller.page?.page, 2);
      expect(controller.detail?.bvid, bv);
    });

    test('a short link resolved through the unsigned view ends with its detail', () async {
      http.routes[Canned.signedViewPath] = (200, seasonView);
      http.redirects['/abc'] = Uri.parse('https://www.bilibili.com/video/$bv');
      final controller = make();
      await controller.open('https://b23.tv/abc');
      await settle();
      expect(http.to(Canned.viewPath), hasLength(1));
      expect(controller.video?.title, '测试视频', reason: 'the unsigned view resolved it');
      expect(http.to(Canned.signedViewPath).single.url.queryParameters['bvid'], bv);
      expect(controller.detail?.bvid, bv);
      expect(controller.season, isNotNull);
    });
  });

  test('a view handed in with its signed detail keeps the 合集, a detail alone gives the view, neither asks', () async {
    http.routes[Canned.signedViewPath] = (200, seasonView);
    final controller = make();
    await controller.openVideo(bv);
    final view = controller.video!;
    final detail = controller.detail!;
    expect(detail.bvid, bv);
    await controller.openVideo(bv, view: view, detail: detail);
    expect(controller.season?.sections.single.episodes.single.bvid, bv);
    expect(controller.detail, same(detail));
    await controller.openVideo(bv, detail: detail);
    expect(controller.video?.title, '单P');
    expect(controller.season, isNotNull);
    expect(http.to(Canned.signedViewPath), hasLength(1));

    await controller.openVideo('BV1AA411a1aa', detail: detail);
    expect(http.to(Canned.signedViewPath), hasLength(2), reason: "another video's detail is no use");
    controller.close();
    expect(controller.detail, isNull);
  });

  test('the shape is forgotten with the video, and kept for another part until its stream gives one', () async {
    final controller = make();
    await controller.openVideo(bv, cid: 137649199);
    player.emit(const SizeChanged(width: 1080, height: 1920));
    expect(controller.videoSize, (width: 1080, height: 1920));

    final playUrl = http.gates[Canned.playUrlPath] = Completer<void>();
    final part = controller.openVideo(bv, cid: 137649200);
    await settle();
    expect(controller.page?.cid, 137649200);
    expect(controller.videoSize, (width: 1080, height: 1920), reason: 'another part of the same video');
    playUrl.complete();
    await part;
    expect(controller.videoSize, (width: 3840, height: 2160), reason: "the chosen stream's");

    final view = http.gates[Canned.signedViewPath] = Completer<void>();
    final other = controller.openVideo('BV1AA411a1aa');
    expect(controller.videoSize, isNull);
    view.complete();
    await other;
  });

  test('a rate, fit or mirroring the player refuses is put back, and the caller hears why', () async {
    final controller = make(using: RefusingPlayer(player, {'rate', 'fit', 'mirrored'}));
    await controller.openVideo(bv, cid: 137649199);
    var notified = 0;
    controller.addListener(() => notified++);
    await expectLater(controller.setRate(1.5), throwsStateError);
    expect(controller.rate, 1);
    await expectLater(controller.setFit(FitMode.fill), throwsStateError);
    expect(controller.fit, FitMode.fit);
    await expectLater(controller.setMirrored(true), throwsStateError);
    expect(controller.mirrored, isFalse);
    expect(notified, 6, reason: 'the new value at once, then the old one back');
  });

  test('the end of the playing item is announced once; a dropped load\'s is not', () async {
    final controller = make();
    var endings = 0;
    controller.endings.listen((_) => endings++);
    await controller.openVideo(bv, cid: 137649199);
    player.emit(const StatusChanged(PlayerStatus.playing));
    player.emit(const StatusChanged(PlayerStatus.ended));
    await settle();
    expect(endings, 1);
    controller.close();
    player.emit(const StatusChanged(PlayerStatus.ended));
    await settle();
    expect(endings, 1);
  });
}

import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player_ui/bar_marks.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/page_session.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter_test/flutter_test.dart';

import '../playback/fakes.dart';
import '../support/fake_player.dart';
import '../support/fake_sponsor_api.dart';

const bv = 'BV1GJ411x7h7';
const p1 = 137649199;
const p2 = 137649200;

SkipSegment sponsorSegment(String uuid, int cid, double start, double end) => SkipSegment(
  uuid: uuid,
  cid: cid,
  category: SponsorCategory.sponsor,
  action: SponsorAction.skip,
  start: start,
  end: end,
);

SkipSegment jumpscareSegment(String uuid, int cid, double start, double end) => SkipSegment(
  uuid: uuid,
  cid: cid,
  category: SponsorCategory.jumpscare,
  action: SponsorAction.mute,
  start: start,
  end: end,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakePlayer player;
  late ManualClock time;
  late PlayerPrefs prefs;
  late FakeSponsorApi sponsor;
  late PlaybackController controller;
  late PagePlayerSession session;
  late BiliClient client;
  late Logger logger;

  PagePlayerSession makeSession() => PagePlayerSession(
    controller: controller,
    client: client,
    open: (bvid, {cid, followed = false}) => unawaited(controller.openVideo(bvid, cid: cid)),
    isVip: () => false,
    isLoggedIn: () => true,
    requestLogin: () {},
    prefs: prefs,
    sponsorApi: sponsor,
    clock: time.clock,
    startTimer: FakeTimers().start,
    logger: logger,
  );

  /// The page's player plays from 0, then reports [seconds] that much later.
  Future<void> playTo(double seconds) async {
    player
      ..emit(const StatusChanged(PlayerStatus.playing))
      ..emit(const DurationChanged(712));
    await settle();
    time.advance(seconds * 1000);
    player.emit(PositionChanged(seconds: seconds, hostMs: time.clock.nowMs(), rate: 1));
    await settle();
  }

  setUp(() {
    player = FakePlayer();
    time = ManualClock(10000);
    prefs = PlayerPrefs.memory()..sponsorOn = true;
    sponsor = FakeSponsorApi(
      byPart: {
        '$bv/$p1': [sponsorSegment('a', p1, 1, 5)],
      },
    );
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    logger = Logger(session: 'test');
    client = BiliClient(transport: Canned.http(), cookies: CookieJar(Canned.cookies), now: () => now, logger: logger);
    controller = PlaybackController(
      client: client,
      engine: FakeEngine(),
      player: player,
      clock: time.clock,
      now: () => now,
      startTimer: FakeTimers().start,
      logger: logger,
    );
    session = makeSession();
  });

  tearDown(() {
    session.dispose();
    controller.dispose();
  });

  test('off, opening a part asks the nodes nothing and marks nothing', () async {
    prefs.sponsorOn = false;
    await controller.openVideo(bv, cid: p1);
    await settle();
    expect(sponsor.lookups, isEmpty);
    expect(session.barMarks.value, isEmpty);
  });

  test('each part opened is looked up once and marked on the bar; the next part drops the marks at once', () async {
    await controller.openVideo(bv, cid: p1);
    await settle();
    expect(sponsor.lookups, ['$bv/$p1']);
    expect(session.barMarks.value, [const BarMark(1, 5, SponsorTheme.sponsor)]);

    session.playEpisode(session.episodes[1]);
    await settle();
    expect(controller.page?.cid, p2);
    expect(sponsor.lookups, ['$bv/$p1', '$bv/$p2']);
    expect(session.barMarks.value, isEmpty);
  });

  test('设置 reaches a page that never goes inactive, as one kept in the small window: off and on again', () async {
    await controller.openVideo(bv, cid: p1);
    await settle();
    expect(session.barMarks.value, hasLength(1));
    prefs.sponsorOn = false;
    expect(session.barMarks.value, isEmpty);
    prefs.sponsorOn = true;
    await settle();
    expect(sponsor.lookups, ['$bv/$p1', '$bv/$p1']);
    expect(session.barMarks.value, hasLength(1));
  });

  test('turned on in 设置 over the page, its part is looked up at once', () async {
    prefs.sponsorOn = false;
    await controller.openVideo(bv, cid: p1);
    await settle();
    session.active = false;
    prefs.sponsorOn = true;
    await settle();
    expect(sponsor.lookups, ['$bv/$p1']);
    expect(session.barMarks.value, hasLength(1));
    session.active = true;
    await settle();
    expect(sponsor.lookups, ['$bv/$p1'], reason: 'shown again, the part is the same');
  });

  test('推荐\'s inline card looks nothing up and acts on nothing until a page takes it over', () async {
    session.dispose();
    // As the card's playback begins: its open first, then its session, held for the card and set inactive at once.
    final opening = controller.openVideo(bv, cid: p1);
    session = makeSession()
      ..holdForCard()
      ..active = false;
    await opening;
    expect(controller.page?.cid, p1);
    await playTo(1.05);
    prefs
      ..sponsorOn = false
      ..sponsorOn = true;
    await settle();
    expect(sponsor.lookups, isEmpty);
    expect(session.barMarks.value, isEmpty);
    expect(player.calls.where((call) => call.startsWith('seek')), isEmpty);

    session.active = true;
    await settle();
    expect(sponsor.lookups, ['$bv/$p1']);
    expect(session.barMarks.value, [const BarMark(1, 5, SponsorTheme.sponsor)]);
  });

  test('playing into an auto segment seeks the page\'s player precisely to its end and says so', () async {
    await controller.openVideo(bv, cid: p1);
    await playTo(1.05);
    expect(player.calls, contains('seek 5.0 precise'));
    expect([for (final note in session.notes.shown) note.text], ['已跳过恰饭广告']);
    expect(sponsor.reported, ['a']);
  });

  test('a page disposed inside a mute gives the sound back', () async {
    sponsor.byPart['$bv/$p1'] = [jumpscareSegment('j', p1, 1, 5)];
    await controller.openVideo(bv, cid: p1);
    await playTo(1.05);
    final mutes = player.calls.where((call) => call.startsWith('muted')).toList();
    expect(mutes.last, 'muted true');
    session.dispose();
    await settle();
    final after = player.calls.where((call) => call.startsWith('muted')).toList();
    expect(after.sublist(mutes.length - 1), ['muted true', 'muted false']);
  });
}

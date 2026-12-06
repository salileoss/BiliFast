import 'dart:async';

import 'package:bili_core/api.dart' show Comment, CommentMember, TextRun, VideoCard, VideoDetail, VideoOwner, VideoStat;
import 'package:bili_core/devlog.dart';
import 'package:bili_core/shared.dart' show ManualClock;
import 'package:bilifast/account/keychain_store.dart';
import 'package:bilifast/account/login_gate.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/app/route_observer.dart';
import 'package:bilifast/app/swipe_back_route.dart';
import 'package:bilifast/comments/comments_tab.dart' show CommentWriteBar, CommentsTab;
import 'package:bilifast/device/device_controls.dart';
import 'package:bilifast/device/orientation.dart';
import 'package:bilifast/device/player_device.dart';
import 'package:bilifast/home/recent_store.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/video/fake_page_api.dart';
import 'package:bilifast/shared/theme.dart' show QueueTheme;
import 'package:bilifast/video/intro/collection_row.dart' show PlayingBars;
import 'package:bilifast/video/intro/intro_tab.dart' show IntroTab;
import 'package:bilifast/video/page_details.dart';
import 'package:bilifast/video/page_session.dart';
import 'package:bilifast/video/player_session.dart';
import 'package:bilifast/video/queue/play_queue.dart';
import 'package:bilifast/video/queue/queue_sheet.dart' show QueueBarRoom;
import 'package:bilifast/video/video_page.dart';
import 'package:bilifast/video/video_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../app/fake_keychain.dart';
import '../../playback/fakes.dart';
import '../../support/fake_player.dart';
import '../../support/fake_player_session.dart';
import '../../support/fake_video_actions.dart';

const _bv = 'BV1GJ411x7h7';
const _portrait = Size(440, 956);
const _landscape = Size(956, 440);
const _portraitInsets = FakeViewPadding(top: 62, bottom: 34);
const _landscapeInsets = FakeViewPadding(left: 62, right: 62, bottom: 21);

/// The queue's sheet on the video page: under the small player, folded by back, gone in full screen and back as it
/// was left, and its rows playing through the page's session.
void main() {
  setUp(() {
    PlayingBars.debugHoldStill = true;
    addTearDown(() => PlayingBars.debugHoldStill = false);
  });

  late GlobalKey<NavigatorState> nav;
  late OrientationController orientation;
  late List<FakePlayerSession> sessions;
  late PlaybackController controller;

  PlayerSession fakeSession({
    required PlaybackController controller,
    required AppServices services,
    required SessionOpen open,
    required void Function(double seconds) onSeeked,
    required VoidCallback requestLogin,
    required VoidCallback willPlay,
  }) {
    final session = FakePlayerSession(player: controller.player as FakePlayer);
    sessions.add(session);
    return session;
  }

  PageDetails fakeDetails({
    required PlayerSession session,
    required AppServices services,
    required void Function(String message) toast,
    required VoidCallback requestLogin,
    required Listenable logins,
  }) => FakePageDetails();

  void screen(WidgetTester tester, Size size, FakeViewPadding insets) {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1
      ..padding = insets
      ..viewPadding = insets;
  }

  Future<void> frames(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  PlayQueue folder() => PlayQueue(
    kind: QueueKind.folder,
    title: '收藏夹',
    creator: 'KaiC5504',
    total: 2,
    items: const [
      QueueItem(bvid: _bv, title: '第一个', ownerName: 'UP', duration: 97),
      QueueItem(bvid: 'BV2', title: '第二个', ownerName: 'UP', duration: 60),
    ],
    playing: _bv,
  );

  Future<void> open(WidgetTester tester, {PlayQueue? queue}) async {
    orientation = OrientationController();
    sessions = [];
    screen(tester, _portrait, _portraitInsets);
    addTearDown(tester.view.reset);
    final time = ManualClock(10000);
    final logger = Logger(session: 'test');
    final environment = await AppEnvironment.load(
      keychain: FakeKeychain(const StoredCookies(Canned.cookies)),
      http: Canned.http(),
      logger: logger,
    );
    await environment.refreshAccount();
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    final playback = AppPlayback(
      () async => controller = PlaybackController(
        client: environment.client,
        engine: FakeEngine(),
        player: FakePlayer(),
        clock: time.clock,
        now: () => now,
        startTimer: FakeTimers().start,
        logger: logger,
      ),
    );
    addTearDown(playback.dispose);
    final services = AppServices(
      environment: environment,
      playback: playback,
      recents: await RecentStore.load(null, logger: logger),
      device: PlayerDevice(orientation: orientation, controls: NoDeviceControls()),
      pageApi: FakePageApi()..commentList = [for (var i = 1; i <= 30; i++) _comment(300 + i)],
      loginGate: _Gate(),
    );
    nav = services.navigator;
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        navigatorObservers: [pageRoutes],
        builder: (context, child) => AppScope(services: services, child: child!),
        home: const SizedBox(),
      ),
    );
    final route = VideoRoute(bvid: _bv, cid: 1, start: 0, queue: queue);
    unawaited(
      nav.currentState!.push(
        SwipeBackPageRoute<void>(
          builder: (_) => VideoPage(route: route, createSession: fakeSession, createDetails: fakeDetails),
        ),
      ),
    );
    await frames(tester, 20);
    sessions.single
      ..video = controller.video
      ..videoShape = (width: 1920, height: 1080)
      ..changed();
    await tester.pump();
  }

  Future<void> back(WidgetTester tester) async {
    unawaited(nav.currentState!.maybePop());
    await frames(tester, 20);
  }

  // The sheet's frame stays mounted folded; what it holds goes offstage.
  final sheet = find.byKey(const ValueKey('queue-sheet-title'));
  final bar = find.byKey(const ValueKey('queue-bar'));

  testWidgets('a page with a queue opens with its sheet under the player; ‹ folds it, then leaves', (tester) async {
    await open(tester, queue: folder());
    expect(tester.getRect(find.byKey(const ValueKey('queue-sheet'))).top, closeTo(62 + 440 * 9 / 16, 0.5));
    expect(bar, findsNothing);

    Future<void> chevron() async {
      await tester.tap(find.byKey(const ValueKey('video-back')));
      await frames(tester, 20);
    }

    await chevron();
    expect(find.byType(VideoPage), findsOneWidget, reason: '‹ folds the sheet first');
    expect(sheet, findsNothing);
    expect(tester.getRect(bar).bottom, 956 - 34);

    await chevron();
    expect(find.byType(VideoPage), findsNothing, reason: 'the folded bar is not closed by ‹');
  });

  testWidgets('a row plays through the page\'s session and the sheet stays', (tester) async {
    await open(tester, queue: folder());
    await tester.tap(find.byKey(const ValueKey('queue-row-BV2')));
    await frames(tester);
    expect(sessions.single.calls, contains('playQueued BV2'));
    expect(sheet, findsOneWidget);
    await back(tester);
    await back(tester);
  });

  testWidgets('full screen draws neither the sheet nor the bar, and the small player gets them back as left', (
    tester,
  ) async {
    await open(tester, queue: folder());
    await tester.tap(find.byKey(const ValueKey('queue-sheet-fold')));
    await frames(tester);
    expect(bar, findsOneWidget);

    screen(tester, _landscape, _landscapeInsets);
    orientation.enterLandscape();
    await frames(tester, 30);
    expect(orientation.presentation, Presentation.landscape);
    expect(bar, findsNothing);
    expect(sheet, findsNothing);

    screen(tester, _portrait, _portraitInsets);
    orientation.exitToInline();
    await frames(tester);
    expect(bar, findsOneWidget, reason: 'still folded');
    expect(sheet, findsNothing);

    orientation.enterVertical();
    await frames(tester, 30);
    expect(orientation.presentation, Presentation.vertical);
    expect(bar, findsNothing, reason: '竖屏');
    orientation.exitToInline();
    await frames(tester, 30);
    expect(bar, findsOneWidget);
    await tester.tap(bar);
    await frames(tester);
    expect(sheet, findsOneWidget);
    await back(tester);
    await back(tester);
  });

  testWidgets('with the sheet up, a swipe from the left edge leaves the page', (tester) async {
    await open(tester, queue: folder());
    expect(sheet, findsOneWidget);
    await tester.timedDragFrom(const Offset(4, 700), const Offset(380, 0), const Duration(milliseconds: 400));
    await frames(tester, 20);
    expect(find.byType(VideoPage), findsNothing);
  });

  testWidgets('the sheet up covers the tab row and the list, for VoiceOver and their tickers; folded, it doesn\'t', (
    tester,
  ) async {
    await open(tester, queue: folder());
    bool covered() {
      final row = find.byKey(const ValueKey('page-tab-row'));
      final excluded = tester.widget<ExcludeSemantics>(
        find.descendant(of: row, matching: find.byType(ExcludeSemantics)).first,
      );
      final ticking = tester.widget<TickerMode>(find.descendant(of: row, matching: find.byType(TickerMode)).at(1));
      expect(ticking.enabled, !excluded.excluding);
      return excluded.excluding;
    }

    expect(covered(), isTrue);
    await tester.tap(find.byKey(const ValueKey('queue-sheet-fold')));
    await frames(tester);
    expect(covered(), isFalse);
    await back(tester);
  });

  /// The video's detail and 20 related videos in, so 简介 and 评论 have lists.
  Future<void> filled(WidgetTester tester) async {
    sessions.single
      ..detail = _detail(controller.video!.aid)
      ..related = [for (var i = 0; i < 20; i++) _card(i)]
      ..changed();
    await frames(tester, 20);
  }

  Future<void> fold(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('queue-sheet-fold')));
    await frames(tester);
    expect(bar, findsOneWidget);
  }

  Future<void> showTab(WidgetTester tester, String tab) async {
    await tester.tap(find.byKey(ValueKey(tab)));
    await frames(tester, 20);
  }

  const onIntro = Rect.fromLTRB(12, 874, 428, 922);

  testWidgets('folded on 评论 the bar stands on the write bar, whose pill opens the composer; on 简介 it is 297\'s', (
    tester,
  ) async {
    await open(tester, queue: folder());
    await filled(tester);
    await fold(tester);
    expect(tester.getRect(bar), onIntro);

    await showTab(tester, 'tab-comments');
    final write = tester.getRect(find.byKey(const ValueKey('comment-bar')));
    final lifted = tester.getRect(bar);
    expect(lifted.bottom, moreOrLessEquals(write.top));
    expect(write.top, moreOrLessEquals(956 - 34 - CommentWriteBar.raised));
    expect((lifted.left, lifted.right, lifted.height), (12, 428, QueueTheme.barHeight));

    await tester.tap(find.byKey(const ValueKey('comment-field')));
    await frames(tester);
    expect(find.byKey(const ValueKey('composer-sheet')), findsOneWidget);
    expect(sheet, findsNothing, reason: 'the pill, not the bar');
    await back(tester);
    expect(find.byKey(const ValueKey('composer-sheet')), findsNothing);

    // The bar rides the tabs' slide back to 简介 rather than jumping at its end.
    await tester.tap(find.byKey(const ValueKey('tab-intro')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    final between = tester.getRect(bar).bottom;
    expect(between, greaterThan(lifted.bottom + 1));
    expect(between, lessThan(onIntro.bottom - 1));
    await frames(tester, 20);
    expect(tester.getRect(bar), onIntro);
    await back(tester);
  });

  testWidgets('folded, the last rows of 简介 and 评论 scroll clear of the bar; up, the lists keep no room for it', (
    tester,
  ) async {
    await open(tester, queue: folder());
    await filled(tester);
    ScrollPosition list(Type tab) => tester
        .state<ScrollableState>(find.descendant(of: find.byType(tab), matching: find.byType(Scrollable)).first)
        .position;
    Future<void> toEnd(Type tab) async {
      for (var i = 0; i < 4; i++) {
        list(tab).jumpTo(list(tab).maxScrollExtent);
        await frames(tester, 4);
      }
    }

    final introUp = list(IntroTab).maxScrollExtent;
    await fold(tester);
    expect(list(IntroTab).maxScrollExtent - introUp, moreOrLessEquals(QueueTheme.barRoom));
    await toEnd(IntroTab);
    final lastCard = find.byWidgetPredicate(
      (widget) => switch (widget.key) {
        ValueKey<(int, String)>(:final value) => value.$2 == 'BV1related19',
        _ => false,
      },
    );
    expect(tester.getRect(lastCard).bottom, lessThanOrEqualTo(tester.getRect(bar).top));

    await showTab(tester, 'tab-comments');
    await toEnd(CommentsTab);
    final lastComment = find.byKey(const ValueKey(330));
    expect(lastComment, findsOneWidget);
    expect(tester.getRect(lastComment).bottom, lessThanOrEqualTo(tester.getRect(bar).top));
    await back(tester);
  });

  testWidgets('a page without a queue has no sheet', (tester) async {
    await open(tester);
    expect(find.byKey(const ValueKey('queue-sheet-layer')), findsNothing);
    expect(tester.widget<QueueBarRoom>(find.byType(QueueBarRoom)).height, 0, reason: 'nor room for the bar');
    await back(tester);
    expect(find.byType(VideoPage), findsNothing);
  });
}

class _Gate implements LoginGate {
  @override
  Future<bool> request(BuildContext context) async => false;
}

VideoDetail _detail(int aid) => VideoDetail(
  bvid: _bv,
  aid: aid,
  title: '测试视频',
  cover: '',
  pubdate: 0,
  duration: 97,
  desc: '',
  descParts: const [],
  copyright: 1,
  owner: const VideoOwner(mid: 9, name: 'UP主', face: ''),
  stat: const VideoStat(view: 0, danmaku: 0, reply: 30, favorite: 0, coin: 0, share: 0, like: 0),
  pages: const [],
  season: null,
  staff: const [],
  width: 1920,
  height: 1080,
  honor: null,
  redirectURL: null,
);

VideoCard _card(int i) => VideoCard(
  aid: 2,
  bvid: 'BV1related$i',
  cid: 3,
  title: '相关视频',
  cover: '',
  duration: 60,
  ownerMid: 4,
  ownerName: 'UP',
  views: 1,
  danmaku: 1,
  likes: 1,
);

Comment _comment(int rpid) => Comment(
  rpid: rpid,
  oid: 1,
  mid: 2001,
  root: 0,
  parent: 0,
  ctime: rpid,
  likes: 10,
  replyCount: 0,
  member: CommentMember(mid: 2001, name: '测试用户$rpid', level: 5),
  message: '第$rpid条评论',
  runs: [TextRun('第$rpid条评论')],
  previewReplies: const [],
);

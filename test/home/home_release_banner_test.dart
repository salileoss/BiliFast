import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/account/keychain_store.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/app/route_observer.dart';
import 'package:bilifast/home/feed_model.dart';
import 'package:bilifast/home/home_page.dart';
import 'package:bilifast/home/main_shell.dart';
import 'package:bilifast/home/recent_store.dart';
import 'package:bilifast/search/fake_search_api.dart';
import 'package:bilifast/shared/loading_tv.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/sideload/fake_sideload.dart';
import 'package:bilifast/sideload/sideload_links.dart';
import 'package:bilifast/sideload/sideload_model.dart';
import 'package:bilifast/sideload/sideload_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../app/fake_keychain.dart';
import '../playback/fakes.dart';
import '../support/look_alike.dart';
import '../video/mixed_lines.dart' show appTheme;
import 'fake_login_gate.dart';
import 'feed_fakes.dart';

/// Answers only when the test says so: the release check still on its way as 首页 is drawn.
final class _HeldFeed implements ReleaseFeed {
  final _answer = Completer<ReleaseInfo?>();

  @override
  Future<ReleaseInfo?> latest() => _answer.future;

  void answer(ReleaseInfo? release) => _answer.complete(release);
}

final _newer = ReleaseInfo(
  version: '1.3.0',
  build: 9,
  page: Uri.parse(releasesPage),
  notes: const ['点一下进度条就能跳转', '修复误触'],
);

/// 首页 with a sideloaded install's release banner over 推荐: the expiry banner's row, a row of the list.
void main() {
  const phoneBannerDrop = ExpiryBannerTheme.height + FeedBigCardTheme.topGap;
  late FeedHttp http;
  late DateTime now;
  late SideloadStore store;
  late List<MethodCall> launcherCalls;

  setUp(() {
    // These follow the swap from the answer, as when it comes after FeedModel.minimumRefresh.
    HomePage.feedMinimumRefresh = Duration.zero;
    addTearDown(() => HomePage.feedMinimumRefresh = FeedModel.minimumRefresh);
    http = FeedHttp()..pages[1] = [for (var i = 0; i < 20; i++) feedItem('BV1c$i')];
    now = DateTime(2026, 11, 4, 9);
    store = SideloadStore.memory()..reminderAnswered = true;
    launcherCalls = [];
  });

  /// Signed until [left] from now, this build 1.3.0 (8), [feed] answering the check (the newer release by default).
  SideloadModel model({Duration left = const Duration(days: 6), ReleaseFeed? feed}) => SideloadModel(
    source: FixedSignature(SignatureInfo(expires: now.add(left).toUtc())),
    feed: feed ?? FixedReleaseFeed(_newer),
    reminders: FakeReminderHost(),
    store: store,
    version: '1.3.0',
    build: '8',
    now: () => now,
  );

  Future<void> settle(WidgetTester tester, [int frames = 10]) async {
    for (var i = 0; i < frames; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// The shell as the phone (or the iPad) draws it, SideStore the one signer on the phone as url_launcher answers.
  Future<void> show(WidgetTester tester, SideloadModel sideload, {bool pad = false}) async {
    if (pad) {
      showAsPad(tester);
    } else {
      showAsPhone(tester);
    }
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final there = {'sidestore://', '$sideStoreAddSource'};
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, (call) async {
      launcherCalls.add(call);
      final url = (call.arguments as Map<Object?, Object?>)['url'];
      return call.method == 'canLaunch' ? there.contains(url) : true;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, null));
    final logger = Logger(session: 'test');
    final environment = await AppEnvironment.load(
      keychain: FakeKeychain(const StoredCookies(Canned.cookies)),
      http: http,
      logger: logger,
    );
    await environment.refreshAccount();
    final playback = AppPlayback(() => throw StateError('no playback here'));
    addTearDown(playback.dispose);
    final services = AppServices(
      environment: environment,
      playback: playback,
      recents: await RecentStore.load(null, logger: logger),
      searchApi: FakeSearchApi(defaultWord: '搜索词'),
      loginGate: FakeLoginGate(),
      sideload: sideload,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        navigatorObservers: [pageRoutes],
        builder: (context, child) => AppScope(services: services, child: child!),
        home: const MainShell(),
      ),
    );
    await settle(tester, 40);
  }

  final banner = find.byKey(const ValueKey('release-banner'));
  final expiry = find.byKey(const ValueKey('expiry-banner'));
  final changeList = find.byKey(const ValueKey('sideload-prompt-release'));
  final feed = find.byKey(const ValueKey('feed'));
  Finder card(String bvid) => find.byKey(ValueKey('feed-card-$bvid'));
  List<Rect> cards(WidgetTester tester, {bool pad = false}) => [
    for (var i = 0; i < (pad ? 4 : 2); i++) tester.getRect(card('BV1c$i')),
  ];

  /// Where the first cards sit on 首页 today, with nothing over them.
  Future<List<Rect>> todays(WidgetTester tester, {bool pad = false}) async {
    await show(tester, SideloadModel.none(), pad: pad);
    final rects = cards(tester, pad: pad);
    await tester.pumpWidget(const SizedBox());
    return rects;
  }

  Future<SideloadModel> started(SideloadModel sideload) async {
    await sideload.start();
    return sideload;
  }

  /// Past the trigger at about 1500 px/s, held.
  Future<TestGesture> pullAndHold(WidgetTester tester) async {
    final finger = await tester.startGesture(tester.getCenter(feed));
    for (var i = 0; i < 12; i++) {
      await finger.moveBy(const Offset(0, 25));
      await tester.pump(const Duration(microseconds: 16667));
    }
    return finger;
  }

  testWidgets("with a newer release the banner is 推荐's first row, the cards one banner and one gap lower", (
    tester,
  ) async {
    final before = await todays(tester);
    await show(tester, await started(model()));
    expect(find.text('有新版本 1.3.0 (9)'), findsOneWidget);
    expect(find.text('更新'), findsOneWidget);
    expect(changeList, findsNothing, reason: 'no alert at launch');
    final row = tester.getRect(banner);
    expect(row.top, before.first.top);
    expect((row.left, row.right, row.height), (before.first.left, before.first.right, ExpiryBannerTheme.height));
    for (var i = 0; i < before.length; i++) {
      expect(tester.getRect(card('BV1c$i')), before[i].shift(const Offset(0, phoneBannerDrop)), reason: 'BV1c$i');
    }
    final box = tester.widget<Container>(banner).decoration! as BoxDecoration;
    expect(box.borderRadius, BorderRadius.circular(FeedBigCardTheme.radius));
  });

  testWidgets("the iPad: the first row of its 推荐, at that list's own margins and gap", (tester) async {
    final before = await todays(tester, pad: true);
    await show(tester, await started(model()), pad: true);
    final row = tester.getRect(banner);
    final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
    expect(row.top, before.first.top);
    expect(row.left, PadHomeTheme.margin);
    expect(row.right, width - PadHomeTheme.rightMargin(width));
    final drop = ExpiryBannerTheme.height + PadHomeTheme.firstRow;
    expect(tester.getRect(card('BV1c0')), before.first.shift(Offset(0, drop)));
    final box = tester.widget<Container>(banner).decoration! as BoxDecoration;
    expect(box.borderRadius, BorderRadius.circular(PadHomeTheme.coverRadius));
  });

  testWidgets("a tap opens the change list with the release's lines; 稍后 and back leave the banner", (tester) async {
    final sideload = await started(model());
    await show(tester, sideload);
    final row = tester.getRect(banner);
    for (final close in ['稍后', 'back']) {
      await tester.tap(find.text('有新版本 1.3.0 (9)'));
      await settle(tester);
      expect(changeList, findsOneWidget, reason: close);
      expect(find.text('点一下进度条就能跳转'), findsOneWidget);
      expect(find.text('修复误触'), findsOneWidget);
      expect(find.byKey(const ValueKey('settings-confirm-更新')), findsOneWidget, reason: 'SideStore is there');
      if (close == 'back') {
        await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
      } else {
        await tester.tap(find.byKey(const ValueKey('settings-confirm-稍后')));
      }
      await settle(tester);
      expect(changeList, findsNothing, reason: close);
      expect(tester.getRect(banner), row, reason: close);
    }
    expect(store.announced, isNull);
    expect(launcherCalls.where((call) => call.method == 'launch'), isEmpty);
  });

  testWidgets("the change list's 更新 hands over to the signer, and the banner stays", (tester) async {
    final sideload = await started(model());
    await show(tester, sideload);
    await tester.tap(find.byKey(const ValueKey('release-banner-action')));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('settings-confirm-更新')));
    await settle(tester);
    expect(changeList, findsNothing);
    final launched = [
      for (final call in launcherCalls)
        if (call.method == 'launch') (call.arguments as Map<Object?, Object?>)['url'],
    ];
    expect(launched, ['$sideStoreAddSource']);
    expect(banner, findsOneWidget);
    expect(store.announced, isNull);
  });

  testWidgets("✕ folds it away for that release: 推荐's cards go back, and a rebuilt shell doesn't show it", (
    tester,
  ) async {
    final before = await todays(tester);
    final sideload = await started(model());
    await show(tester, sideload);
    await tester.tap(find.byKey(const ValueKey('release-banner-close')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getRect(card('BV1c0')).top, inExclusiveRange(before.first.top, before.first.top + phoneBannerDrop));
    await settle(tester);
    expect(banner, findsNothing);
    expect(cards(tester), before);
    expect(store.announced, '1.3.0-9');

    await tester.pumpWidget(const SizedBox());
    await show(tester, sideload);
    expect(banner, findsNothing);
    expect(cards(tester), before);
  });

  testWidgets("the expiry banner goes first; its ✕ brings the release banner into the same place", (tester) async {
    final before = await todays(tester);
    await show(tester, await started(model(left: const Duration(hours: 5))));
    expect(expiry, findsOneWidget);
    expect(banner, findsNothing);
    final row = tester.getRect(expiry);
    await tester.tap(find.byKey(const ValueKey('expiry-banner-close')));
    await settle(tester, 5);
    expect(expiry, findsNothing);
    await settle(tester, 2);
    expect(tester.getRect(card('BV1c0')).top, inExclusiveRange(before.first.top, before.first.top + phoneBannerDrop));
    await settle(tester);
    expect(tester.getRect(banner), row);
    expect(tester.getRect(card('BV1c0')), before.first.shift(const Offset(0, phoneBannerDrop)));
  });

  testWidgets('the check answering after 首页 is drawn, at the top: it folds open and the cards slide down', (
    tester,
  ) async {
    final before = await todays(tester);
    final held = _HeldFeed();
    final sideload = model(feed: held);
    final starting = sideload.start();
    await show(tester, sideload);
    expect(banner, findsNothing);
    expect(cards(tester), before);
    held.answer(_newer);
    await starting;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final sliding = tester.getRect(card('BV1c0')).top;
    expect(sliding, inExclusiveRange(before.first.top, before.first.top + phoneBannerDrop), reason: 'no jump');
    await settle(tester);
    expect(tester.getRect(banner).top, before.first.top);
    expect(tester.getRect(card('BV1c0')), before.first.shift(const Offset(0, phoneBannerDrop)));
  });

  testWidgets('the check answering once the user has scrolled: the cards on screen stay where they are', (
    tester,
  ) async {
    // Long enough that the fling stops mid-list, clear of its footer.
    http.pages[1] = [for (var i = 0; i < 60; i++) feedItem('BV1c$i')];
    final held = _HeldFeed();
    final sideload = model(feed: held);
    final starting = sideload.start();
    await show(tester, sideload);
    // About 1500 px/s.
    await tester.timedDrag(feed, const Offset(0, -450), const Duration(milliseconds: 300));
    final list = tester.state<ScrollableState>(find.descendant(of: feed, matching: find.byType(Scrollable)).first);
    // The fling runs out slowly; the cards are measured once it has stopped.
    for (var i = 0; i < 200 && list.position.activity is! IdleScrollActivity; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(list.position.activity, isA<IdleScrollActivity>());
    final shown = {
      for (var i = 0; i < 60; i++)
        if (card('BV1c$i').evaluate().isNotEmpty) i: tester.getRect(card('BV1c$i')),
    };
    expect(shown, isNotEmpty);
    expect(shown.keys, isNot(contains(0)), reason: 'scrolled past the first row');

    held.answer(_newer);
    await starting;
    await tester.pump();
    for (final MapEntry(key: i, value: rect) in shown.entries) {
      expect(tester.getRect(card('BV1c$i')), rect, reason: 'BV1c$i');
    }
    await settle(tester);
    for (final MapEntry(key: i, value: rect) in shown.entries) {
      expect(tester.getRect(card('BV1c$i')), rect, reason: 'BV1c$i, settled');
    }

    list.position.jumpTo(0);
    await settle(tester);
    expect(banner, findsOneWidget, reason: 'there on the way back up');
  });

  testWidgets('a pull to refresh brings its cards in under the banner, which stays', (tester) async {
    await show(tester, await started(model()));
    final row = tester.getRect(banner);
    final first = tester.getRect(card('BV1c0'));
    http.pages[1] = [for (var i = 0; i < 20; i++) feedItem('BV1n$i')];
    final finger = await pullAndHold(tester);
    await settle(tester, 20);
    await finger.up();
    await settle(tester, 30);
    expect(card('BV1n0'), findsOneWidget);
    expect(tester.getRect(banner), row);
    expect(tester.getRect(card('BV1n0')).top, first.top);
  });

  testWidgets("首页's tap holds its TV above the banner, and the banner stays first", (tester) async {
    await show(tester, await started(model()));
    final row = tester.getRect(banner);
    http
      ..pages[1] = [for (var i = 0; i < 20; i++) feedItem('BV1n$i')]
      ..gates[1] = Completer<void>();
    await tester.tap(find.byKey(const ValueKey('home-tab-home')));
    await settle(tester, 20);
    expect(tester.getRect(banner).top, row.top + LoadingTvTheme.size);
    expect(tester.getRect(find.byType(LoadingTv)).bottom, lessThanOrEqualTo(tester.getRect(banner).top));
    http.gates[1]!.complete();
    await settle(tester, 20);
    expect(card('BV1n0'), findsOneWidget);
    expect(tester.getRect(banner), row);
  });

  testWidgets('the reminder question is still asked at launch with a release out, the banner under it', (tester) async {
    store.reminderAnswered = false;
    await show(tester, await started(model()));
    expect(find.text('签名到期前提醒你？'), findsOneWidget);
    expect(changeList, findsNothing);
    expect(banner, findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('settings-confirm-不用')));
    await settle(tester);
    await tester.tap(banner);
    await settle(tester);
    expect(changeList, findsOneWidget);
  });
}

import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/account/keychain_store.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/home/feed_model.dart';
import 'package:bilifast/home/home_page.dart';
import 'package:bilifast/home/main_shell.dart';
import 'package:bilifast/home/recent_store.dart';
import 'package:bilifast/search/fake_search_api.dart';
import 'package:bilifast/shared/loading_tv.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/sideload/fake_sideload.dart';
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

/// 首页 with a sideloaded install's expiry banner over 推荐: a row of the list, not a card of the feed.
void main() {
  late FeedHttp http;
  late DateTime now;

  setUp(() {
    // These follow the swap from the answer, as when it comes after FeedModel.minimumRefresh.
    HomePage.feedMinimumRefresh = Duration.zero;
    addTearDown(() => HomePage.feedMinimumRefresh = FeedModel.minimumRefresh);
    http = FeedHttp()..pages[1] = [for (var i = 0; i < 20; i++) feedItem('BV1c$i')];
    now = DateTime(2026, 11, 4, 9);
  });

  /// Signed until [left] from now; null, not sideloaded. Its reminder question is answered, so no alert covers 首页.
  Future<SideloadModel> signed(Duration? left) async {
    final store = SideloadStore.memory()..reminderAnswered = true;
    final model = SideloadModel(
      source: FixedSignature(left == null ? null : SignatureInfo(expires: now.add(left).toUtc())),
      feed: FixedReleaseFeed(null),
      reminders: FakeReminderHost(),
      store: store,
      now: () => now,
    );
    await model.start();
    return model;
  }

  Future<void> settle(WidgetTester tester, [int frames = 10]) async {
    for (var i = 0; i < frames; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// The shell as the phone (or the iPad) draws it, SideStore on the phone as url_launcher answers.
  Future<void> show(WidgetTester tester, SideloadModel sideload, {bool pad = false}) async {
    if (pad) {
      showAsPad(tester);
    } else {
      showAsPhone(tester);
    }
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      launcher,
      (call) async => call.method == 'canLaunch' && (call.arguments as Map<Object?, Object?>)['url'] == 'sidestore://',
    );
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
        builder: (context, child) => AppScope(services: services, child: child!),
        home: const MainShell(),
      ),
    );
    await settle(tester, 40);
  }

  final banner = find.byKey(const ValueKey('expiry-banner'));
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

  /// Past the trigger at about 1500 px/s, held.
  Future<TestGesture> pullAndHold(WidgetTester tester) async {
    final finger = await tester.startGesture(tester.getCenter(feed));
    for (var i = 0; i < 12; i++) {
      await finger.moveBy(const Offset(0, 25));
      await tester.pump(const Duration(microseconds: 16667));
    }
    return finger;
  }

  testWidgets("in its 24 hours the banner is 推荐's first row, the cards one banner and one gap lower", (tester) async {
    final before = await todays(tester);
    await show(tester, await signed(const Duration(hours: 5)));
    expect(find.text('签名今天到期'), findsOneWidget);
    expect(find.text('打开 SideStore'), findsOneWidget);
    final row = tester.getRect(banner);
    expect(row.top, before.first.top, reason: 'the gap under the hairline the cards had');
    expect((row.left, row.right, row.height), (before.first.left, before.first.right, ExpiryBannerTheme.height));
    const drop = ExpiryBannerTheme.height + FeedBigCardTheme.topGap;
    for (var i = 0; i < before.length; i++) {
      expect(tester.getRect(card('BV1c$i')), before[i].shift(Offset(0, drop)), reason: 'BV1c$i');
    }
    final box = tester.widget<Container>(banner).decoration! as BoxDecoration;
    expect(box.borderRadius, BorderRadius.circular(FeedBigCardTheme.radius));
  });

  testWidgets("outside its 24 hours, or not sideloaded, 推荐's rects are today's", (tester) async {
    final before = await todays(tester);
    for (final left in [const Duration(hours: 24, minutes: 1), const Duration(days: 6), null]) {
      await show(tester, await signed(left));
      expect(banner, findsNothing, reason: '$left');
      expect(cards(tester), before, reason: '$left');
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets("closed by its ✕, 推荐's cards go back where they are today", (tester) async {
    final before = await todays(tester);
    final sideload = await signed(const Duration(hours: 5));
    await show(tester, sideload);
    await tester.tap(find.byKey(const ValueKey('expiry-banner-close')));
    await settle(tester);
    expect(banner, findsNothing);
    expect(sideload.showsExpiryBanner, isFalse);
    expect(cards(tester), before);
  });

  testWidgets('the banner scrolls away with the list', (tester) async {
    await show(tester, await signed(const Duration(hours: 5)));
    final row = tester.getRect(banner);
    final first = tester.getRect(card('BV1c0'));
    final list = tester.state<ScrollableState>(find.descendant(of: feed, matching: find.byType(Scrollable)).first);
    list.position.jumpTo(30);
    await settle(tester);
    final moved = tester.getRect(banner);
    expect(moved.top, lessThan(row.top - 30));
    expect(tester.getRect(card('BV1c0')).top - moved.top, first.top - row.top, reason: 'it moves with the cards');

    list.position.jumpTo(300);
    await settle(tester);
    expect(banner, findsNothing, reason: 'scrolled out of sight');
    expect(find.byKey(const ValueKey('expiry-banner'), skipOffstage: false), findsOneWidget);
  });

  testWidgets('a pull to refresh brings its cards in under the banner, which stays', (tester) async {
    await show(tester, await signed(const Duration(hours: 5)));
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
    await show(tester, await signed(const Duration(hours: 5)));
    final row = tester.getRect(banner);
    http
      ..pages[1] = [for (var i = 0; i < 20; i++) feedItem('BV1n$i')]
      ..gates[1] = Completer<void>();
    await tester.tap(find.byKey(const ValueKey('home-tab-home')));
    await settle(tester, 20);
    final tv = tester.getRect(find.byType(LoadingTv));
    expect(tester.getRect(banner).top, row.top + LoadingTvTheme.size);
    expect(tv.bottom, lessThanOrEqualTo(tester.getRect(banner).top));
    http.gates[1]!.complete();
    await settle(tester, 20);
    expect(card('BV1n0'), findsOneWidget);
    expect(tester.getRect(banner), row);
  });

  testWidgets("the iPad: the first row of its 推荐, at that list's own margins and gap", (tester) async {
    final before = await todays(tester, pad: true);
    await show(tester, await signed(const Duration(hours: 5)), pad: true);
    final row = tester.getRect(banner);
    final width = tester.view.physicalSize.width / tester.view.devicePixelRatio;
    expect(row.top, before.first.top);
    expect(row.left, PadHomeTheme.margin);
    expect(row.right, width - PadHomeTheme.rightMargin(width));
    expect(row.right, before[2].right, reason: "as wide as the cards' row");
    final drop = ExpiryBannerTheme.height + PadHomeTheme.firstRow;
    expect(tester.getRect(card('BV1c0')), before.first.shift(Offset(0, drop)));
    final box = tester.widget<Container>(banner).decoration! as BoxDecoration;
    expect(box.borderRadius, BorderRadius.circular(PadHomeTheme.coverRadius));
  });
}

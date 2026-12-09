import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/dynamic/follow_tab/follow_parts.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/sideload/fake_sideload.dart';
import 'package:bilifast/sideload/release_banner.dart';
import 'package:bilifast/sideload/sideload_links.dart';
import 'package:bilifast/sideload/sideload_model.dart';
import 'package:bilifast/sideload/sideload_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Answers only when the test says so: the release check still on its way as the list is drawn.
final class _HeldFeed implements ReleaseFeed {
  Completer<ReleaseInfo?> _answer = Completer();

  @override
  Future<ReleaseInfo?> latest() {
    _answer = Completer();
    return _answer.future;
  }

  void answer(ReleaseInfo? release) => _answer.complete(release);
}

ReleaseInfo _release(int build) =>
    ReleaseInfo(version: '1.3.0', build: build, page: Uri.parse(releasesPage), notes: const ['点一下进度条就能跳转']);

final _banner = find.byKey(const ValueKey('release-banner'));
final _body = find.byKey(const ValueKey('release-banner-body'));
final _close = find.byKey(const ValueKey('release-banner-close'));
final _action = find.byKey(const ValueKey('release-banner-action'));
Finder _item(int index) => find.byKey(ValueKey('item-$index'));

void main() {
  late DateTime now;
  late SideloadStore store;
  late MemorySink logs;

  setUp(() {
    now = DateTime(2026, 11, 4, 9);
    store = SideloadStore.memory();
    logs = MemorySink();
    Logger.shared.add(logs);
  });
  tearDown(() => Logger.shared.remove(logs));

  /// Signed until [left] from now, this build 1.3.0 (8), the check answered by [feed].
  SideloadModel signed({Duration left = const Duration(days: 6), ReleaseFeed? feed}) => SideloadModel(
    source: FixedSignature(SignatureInfo(expires: now.add(left).toUtc())),
    feed: feed ?? FixedReleaseFeed(_release(9)),
    reminders: FakeReminderHost(),
    store: store,
    version: '1.3.0',
    build: '8',
    now: () => now,
  );

  /// The banner as the phone's list holds it, over rows of 100 pt, under a sliver of [above] pt (a refresh's gap).
  Future<void> show(WidgetTester tester, SideloadModel model, {double above = 0}) async {
    tester.view
      ..physicalSize = const Size(440, 956)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            key: const ValueKey('list'),
            physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
            slivers: [
              if (above > 0) SliverToBoxAdapter(child: SizedBox(height: above)),
              ReleaseBanner(
                model: model,
                padding: const EdgeInsets.fromLTRB(
                  BiliMetrics.feedSpacing,
                  BiliMetrics.feedSpacing,
                  BiliMetrics.feedSpacing,
                  0,
                ),
                radius: BiliMetrics.cardRadius,
              ),
              SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) => SizedBox(key: ValueKey('item-$index'), height: 100),
                  childCount: 30,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
  }

  List<Object?> events() => [
    for (final event in logs.events)
      if (event.msg == 'sideload release banner') event.f['event']?.toJson(),
  ];

  void reduceMotion(WidgetTester tester) {
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
  }

  testWidgets("有新版本 and its label, a pink 更新 and the ✕, in the expiry banner's row", (tester) async {
    final model = signed();
    await model.start();
    await show(tester, model);
    final banner = tester.getRect(_banner);
    expect(banner, const Rect.fromLTRB(6, 6, 434, 42));
    expect(tester.getRect(find.text('有新版本 1.3.0 (9)')).left, 18);
    final cross = tester.getRect(find.byType(FollowCross));
    expect(cross, Rect.fromCenter(center: Offset(417, banner.center.dy), width: 10, height: 10));
    final action = tester.getRect(_action);
    expect(tester.widget<Text>(_action).data, '更新');
    expect(action.right, cross.left - ExpiryBannerTheme.actionGap);
    expect(action.center.dy, moreOrLessEquals(banner.center.dy, epsilon: 0.5));
    expect(tester.getRect(_close), Rect.fromLTRB(action.right, 6, 434, 42));
    expect(tester.getTopLeft(_item(0)).dy, 42);
    final box = tester.widget<Container>(_banner).decoration! as BoxDecoration;
    expect(box.color, ExpiryBannerTheme.fill);
    expect(box.borderRadius, BorderRadius.circular(BiliMetrics.cardRadius));
    expect(tester.widget<Text>(_action).style!.color, ExpiryBannerTheme.action);
    expect(tester.widget<Text>(find.text('有新版本 1.3.0 (9)')).style!.color, ExpiryBannerTheme.message);
    expect(find.text('点一下进度条就能跳转'), findsNothing, reason: 'the lines are the change list\'s');
  });

  testWidgets('a tap anywhere but the ✕, 更新 included, asks for the change list, and the banner stays', (tester) async {
    final model = signed();
    await model.start();
    await show(tester, model);
    var heard = 0;
    model.addListener(() => heard++);
    for (final target in [find.text('有新版本 1.3.0 (9)'), _action, _body]) {
      await tester.tap(target);
      await tester.pump();
      expect(model.takeReleaseNotesRequest(), isTrue);
    }
    expect(heard, 3);
    expect(_banner, findsOneWidget);
    expect(store.announced, isNull);
  });

  testWidgets('✕ folds it and its gap away over 200 ms, closes it for that release, and it stays closed', (
    tester,
  ) async {
    final model = signed();
    await model.start();
    await show(tester, model);
    await tester.tap(_close);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getTopLeft(_item(0)).dy, inExclusiveRange(0, 42));
    expect(store.announced, isNull);
    await tester.tap(_close, warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(store.announced, '1.3.0-9');
    expect(_banner, findsNothing);
    expect(tester.getTopLeft(_item(0)).dy, 0);
    expect(model.takeReleaseNotesRequest(), isFalse);

    await tester.pumpWidget(const SizedBox());
    await show(tester, model);
    expect(_banner, findsNothing, reason: 'built again, it stays closed');
    expect(tester.getTopLeft(_item(0)).dy, 0);
  });

  testWidgets('a later release, after one was closed, has a banner again', (tester) async {
    final feed = _HeldFeed();
    final model = signed(feed: feed);
    final started = model.start();
    await tester.pump();
    feed.answer(_release(9));
    await started;
    await show(tester, model);
    await tester.tap(_close);
    await tester.pumpAndSettle();
    expect(_banner, findsNothing);

    final again = model.checkNow();
    await tester.pump();
    feed.answer(_release(10));
    await again;
    await tester.pumpAndSettle();
    expect(find.text('有新版本 1.3.0 (10)'), findsOneWidget);
  });

  testWidgets('Reduce Motion: ✕ closes it at once', (tester) async {
    reduceMotion(tester);
    final model = signed();
    await model.start();
    await show(tester, model);
    await tester.tap(_close);
    await tester.pump();
    expect(store.announced, '1.3.0-9');
    expect(_banner, findsNothing);
    expect(tester.getTopLeft(_item(0)).dy, 0);
  });

  testWidgets('the row and its ✕ press through accessibility', (tester) async {
    final semantics = tester.ensureSemantics();
    final model = signed();
    await model.start();
    await show(tester, model);
    expect(tester.getSemantics(_body), isSemantics(label: '有新版本 1.3.0 (9)，更新', isButton: true, hasTapAction: true));
    expect(tester.getSemantics(_close), isSemantics(label: '关闭', isButton: true, hasTapAction: true));
    tester.semantics.tap(find.semantics.byLabel('有新版本 1.3.0 (9)，更新'));
    await tester.pump();
    expect(model.takeReleaseNotesRequest(), isTrue);
    tester.semantics.tap(find.semantics.byLabel('关闭'));
    await tester.pumpAndSettle();
    expect(store.announced, '1.3.0-9');
    expect(_banner, findsNothing);
    semantics.dispose();
  });

  testWidgets('logs shown once a launch, then opened and closed, never the notes', (tester) async {
    final model = signed();
    await model.start();
    await show(tester, model);
    await tester.pumpWidget(const SizedBox());
    await show(tester, model);
    expect(events(), ['shown']);
    await tester.tap(_body);
    await tester.pump();
    await tester.tap(_close);
    await tester.pumpAndSettle();
    expect(events(), ['shown', 'opened', 'closed']);
    final logged = logs.events.map((event) => event.encode()).join();
    expect(logged, isNot(contains('进度条')));
    expect(logged, isNot(contains('://')));
  });

  testWidgets('no newer release, the expiry banner showing, or not sideloaded: no room and no log', (tester) async {
    final none = signed(feed: FixedReleaseFeed(_release(8)));
    final expiring = signed(left: const Duration(hours: 5));
    for (final model in [none, expiring, SideloadModel.none()]) {
      await model.start();
      await show(tester, model);
      expect(_banner, findsNothing);
      expect(tester.getTopLeft(_item(0)).dy, 0);
      await tester.pumpWidget(const SizedBox());
    }
    expect(events(), isEmpty);
  });

  testWidgets("a return to the app inside the expiry banner's 24 hours gives the place to it", (tester) async {
    final model = signed(left: const Duration(hours: 24, minutes: 1));
    await model.start();
    await show(tester, model);
    expect(_banner, findsOneWidget);
    now = now.add(const Duration(minutes: 2));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(model.showsExpiryBanner, isTrue);
    expect(_banner, findsNothing);
    expect(tester.getTopLeft(_item(0)).dy, 0);
  });

  testWidgets('the expiry banner closed, it comes in folding open', (tester) async {
    final model = signed(left: const Duration(hours: 5));
    await model.start();
    await show(tester, model);
    expect(_banner, findsNothing);
    model.expiryBannerClosed();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getTopLeft(_item(0)).dy, inExclusiveRange(0, 42));
    await tester.pumpAndSettle();
    expect(tester.getRect(_banner), const Rect.fromLTRB(6, 6, 434, 42));
    expect(tester.getTopLeft(_item(0)).dy, 42);
  });

  testWidgets('answered after the first frame with the list at its top, it folds open and the rows slide down', (
    tester,
  ) async {
    final feed = _HeldFeed();
    final model = signed(feed: feed);
    final started = model.start();
    await show(tester, model);
    expect(tester.getTopLeft(_item(0)).dy, 0);
    feed.answer(_release(9));
    await started;
    await tester.pump();
    final tops = <double>[];
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 40));
      tops.add(tester.getTopLeft(_item(0)).dy);
    }
    expect(tops.first, inExclusiveRange(0, 42), reason: 'no jump');
    for (var i = 1; i < tops.length; i++) {
      expect(tops[i], greaterThanOrEqualTo(tops[i - 1]));
    }
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(_item(0)).dy, 42);
    expect(tester.getRect(_banner).top, 6);
  });

  testWidgets('answered with a sliver above part scrolled away, its place still on screen, it folds open too', (
    tester,
  ) async {
    final feed = _HeldFeed();
    final model = signed(feed: feed);
    final started = model.start();
    await show(tester, model, above: 60);
    final list = tester.state<ScrollableState>(find.byType(Scrollable));
    list.position.jumpTo(30);
    await tester.pump();
    expect(tester.getTopLeft(_item(0)).dy, 30);
    feed.answer(_release(9));
    await started;
    await tester.pump();
    final tops = <double>[];
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 40));
      tops.add(tester.getTopLeft(_item(0)).dy);
    }
    expect(tops.first, inExclusiveRange(30, 72), reason: 'no jump');
    for (var i = 1; i < tops.length; i++) {
      expect(tops[i], greaterThanOrEqualTo(tops[i - 1]));
    }
    await tester.pumpAndSettle();
    expect(list.position.pixels, 30, reason: 'the rows moved, not the offset');
    expect(tester.getTopLeft(_item(0)).dy, 72);
    expect(tester.getRect(_banner).top, 36);
  });

  testWidgets('Reduce Motion: answered late at the top, it is simply there', (tester) async {
    reduceMotion(tester);
    final feed = _HeldFeed();
    final model = signed(feed: feed);
    final started = model.start();
    await show(tester, model);
    feed.answer(_release(9));
    await started;
    await tester.pump();
    expect(tester.getTopLeft(_item(0)).dy, 42);
  });

  testWidgets('answered after the user has scrolled, nothing on screen moves; it is there on the way back up', (
    tester,
  ) async {
    final feed = _HeldFeed();
    final model = signed(feed: feed);
    final started = model.start();
    await show(tester, model);
    // About 1500 px/s.
    await tester.timedDrag(
      find.byKey(const ValueKey('list')),
      const Offset(0, -300),
      const Duration(milliseconds: 200),
    );
    await tester.pumpAndSettle();
    final list = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(list.position.pixels, greaterThan(300), reason: 'scrolled, and flung on');
    final before = {
      for (var i = 0; i < 30; i++)
        if (_item(i).evaluate().isNotEmpty) i: tester.getRect(_item(i)),
    };
    expect(before.keys, isNot(contains(0)));
    expect(before.length, greaterThan(5));

    feed.answer(_release(9));
    await started;
    await tester.pump();
    for (final entry in before.entries) {
      expect(tester.getRect(_item(entry.key)), entry.value, reason: 'item-${entry.key}');
    }
    await tester.pumpAndSettle();
    for (final entry in before.entries) {
      expect(tester.getRect(_item(entry.key)), entry.value, reason: 'item-${entry.key}, settled');
    }

    list.position.jumpTo(0);
    await tester.pump();
    expect(tester.getRect(_banner), const Rect.fromLTRB(6, 6, 434, 42));
    expect(tester.getTopLeft(_item(0)).dy, 42);
  });
}

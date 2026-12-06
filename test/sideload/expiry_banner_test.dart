import 'package:bili_core/devlog.dart';
import 'package:bilifast/dynamic/follow_tab/follow_parts.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/sideload/expiry_banner.dart';
import 'package:bilifast/sideload/fake_sideload.dart';
import 'package:bilifast/sideload/sideload_links.dart';
import 'package:bilifast/sideload/sideload_model.dart';
import 'package:bilifast/sideload/sideload_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// The real model, counting the banner's closes.
class _Counting extends SideloadModel {
  _Counting({required super.source, required super.store, required super.now})
    : super(feed: FixedReleaseFeed(null), reminders: FakeReminderHost());

  var closes = 0;

  @override
  void expiryBannerClosed() {
    closes++;
    super.expiryBannerClosed();
  }
}

/// SideStore there or not, and what was opened; opening answers [opens].
class _Links {
  _Links({this.sideStore = true});

  final bool sideStore;
  final opened = <Uri>[];
  final asked = <Uri>[];
  bool opens = true;

  Future<bool> open(Uri link) async {
    opened.add(link);
    if (!opens) throw PlatformException(code: 'ACTIVITY_NOT_FOUND', message: 'secret $link');
    return true;
  }

  Future<bool> canOpen(Uri link) async {
    asked.add(link);
    return sideStore && link == sideStoreOpen;
  }
}

const _below = ValueKey('below');
final _banner = find.byKey(const ValueKey('expiry-banner'));
final _body = find.byKey(const ValueKey('expiry-banner-body'));
final _close = find.byKey(const ValueKey('expiry-banner-close'));
final _action = find.byKey(const ValueKey('expiry-banner-action'));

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

  /// Signed until [left] from now (local times, so the calendar day is the same on any machine); null, not sideloaded.
  Future<_Counting> signed({Duration? left = const Duration(hours: 5)}) async {
    final model = _Counting(
      source: FixedSignature(left == null ? null : SignatureInfo(expires: now.add(left).toUtc())),
      store: store,
      now: () => now,
    );
    await model.start();
    return model;
  }

  /// The banner as the phone's list holds it, over a line that shows where the room under it ends.
  Future<void> show(WidgetTester tester, SideloadModel model, _Links links) async {
    tester.view
      ..physicalSize = const Size(440, 956)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExpiryBanner(
                model: model,
                padding: const EdgeInsets.fromLTRB(
                  BiliMetrics.feedSpacing,
                  BiliMetrics.feedSpacing,
                  BiliMetrics.feedSpacing,
                  0,
                ),
                radius: BiliMetrics.cardRadius,
                openLink: links.open,
                canOpenLink: links.canOpen,
              ),
              const SizedBox(key: _below, height: 10),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
  }

  List<Object?> events() => [
    for (final event in logs.events)
      if (event.msg == 'sideload expiry banner') event.f['event']?.toJson(),
  ];

  testWidgets('签名今天到期 on the expiry\'s day, 签名明天到期 the day before', (tester) async {
    await show(tester, await signed(), _Links());
    expect(find.text('签名今天到期'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());

    now = DateTime(2026, 11, 4, 21);
    await show(tester, await signed(left: const Duration(hours: 23)), _Links());
    expect(find.text('签名明天到期'), findsOneWidget);
    expect(find.text('签名今天到期'), findsNothing);
  });

  testWidgets('打开 SideStore only with SideStore on the phone; the words 12 pt in, the ✕ as far from the end', (
    tester,
  ) async {
    final links = _Links();
    await show(tester, await signed(), links);
    expect(links.asked, [sideStoreOpen]);
    final banner = tester.getRect(_banner);
    expect(banner, const Rect.fromLTRB(6, 6, 434, 42));
    expect(tester.getRect(find.text('签名今天到期')).left, 18);
    final cross = tester.getRect(find.byType(FollowCross));
    expect(cross, Rect.fromCenter(center: Offset(417, banner.center.dy), width: 10, height: 10));
    final action = tester.getRect(_action);
    expect(action.right, cross.left - ExpiryBannerTheme.actionGap);
    expect(action.center.dy, moreOrLessEquals(banner.center.dy, epsilon: 0.5));
    expect(tester.getRect(find.text('签名今天到期')).center.dy, moreOrLessEquals(banner.center.dy, epsilon: 0.5));
    // From the action's last word to the banner's end: a tap on the words never closes it.
    expect(tester.getRect(_close), Rect.fromLTRB(action.right, 6, 434, 42));
    expect(tester.getTopLeft(find.byKey(_below)).dy, 42);
    await tester.pumpWidget(const SizedBox());

    final none = _Links(sideStore: false);
    await show(tester, await signed(), none);
    expect(none.asked, [sideStoreOpen]);
    expect(_action, findsNothing);
    expect(find.text('打开 SideStore'), findsNothing);
    expect(find.byType(FollowCross), findsOneWidget);
  });

  testWidgets('a tap anywhere but the ✕ opens SideStore, and the banner stays', (tester) async {
    final links = _Links();
    final model = await signed();
    await show(tester, model, links);
    await tester.tap(find.text('签名今天到期'));
    await tester.pump();
    await tester.tap(_action);
    await tester.pump();
    expect(links.opened, [sideStoreOpen, sideStoreOpen]);
    expect(_banner, findsOneWidget);
    expect(model.closes, 0);
    expect(find.text('打不开链接'), findsNothing);
  });

  testWidgets('SideStore that doesn\'t open toasts 打不开链接', (tester) async {
    final links = _Links()..opens = false;
    await show(tester, await signed(), links);
    await tester.tap(_body);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(links.opened, [sideStoreOpen]);
    expect(find.text('打不开链接'), findsOneWidget);
    expect(_banner, findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });

  testWidgets('without SideStore a tap opens nothing', (tester) async {
    final links = _Links(sideStore: false);
    await show(tester, await signed(), links);
    await tester.tap(_body);
    await tester.pump(const Duration(milliseconds: 200));
    expect(links.opened, isEmpty);
    expect(find.text('打不开链接'), findsNothing);
    expect(_banner, findsOneWidget);
  });

  testWidgets('✕ folds the banner and its gap away over 200 ms, then tells the model once', (tester) async {
    final model = await signed();
    await show(tester, model, _Links());
    await tester.tap(_close);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final folding = tester.getTopLeft(find.byKey(_below)).dy;
    expect(folding, inExclusiveRange(0, 42));
    expect(model.closes, 0);
    await tester.tap(_close, warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    expect(model.closes, 1);
    expect(_banner, findsNothing);
    expect(tester.getTopLeft(find.byKey(_below)).dy, 0);
    expect(store.warnedFor, model.signature!.expires.toUtc().toIso8601String());
    await tester.pumpAndSettle();
    expect(model.closes, 1);
  });

  testWidgets('Reduce Motion: ✕ closes it at once', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final model = await signed();
    await show(tester, model, _Links());
    await tester.tap(_close);
    await tester.pump();
    expect(model.closes, 1);
    expect(_banner, findsNothing);
    expect(tester.getTopLeft(find.byKey(_below)).dy, 0);
  });

  testWidgets('the banner and its ✕ press through accessibility', (tester) async {
    final semantics = tester.ensureSemantics();
    final links = _Links();
    final model = await signed();
    await show(tester, model, links);
    expect(tester.getSemantics(_body), isSemantics(label: '签名今天到期，打开 SideStore', isButton: true, hasTapAction: true));
    expect(tester.getSemantics(_close), isSemantics(label: '关闭', isButton: true, hasTapAction: true));
    tester.semantics.tap(find.semantics.byLabel('签名今天到期，打开 SideStore'));
    await tester.pump();
    expect(links.opened, [sideStoreOpen]);
    tester.semantics.tap(find.semantics.byLabel('关闭'));
    await tester.pumpAndSettle();
    expect(model.closes, 1);
    expect(_banner, findsNothing);
    await tester.pumpWidget(const SizedBox());

    // Without SideStore the banner only reads out: there is nothing for it to do.
    await show(tester, await signed(left: const Duration(hours: 4)), _Links(sideStore: false));
    expect(tester.getSemantics(_body), isSemantics(label: '签名今天到期', isButton: false, hasTapAction: false));
    expect(tester.getSemantics(_close), isSemantics(label: '关闭', isButton: true, hasTapAction: true));
    semantics.dispose();
  });

  testWidgets('logs shown once a launch, then opened and closed, never with an address', (tester) async {
    final links = _Links();
    final model = await signed();
    await show(tester, model, links);
    await tester.pumpWidget(const SizedBox());
    await show(tester, model, links);
    expect(events(), ['shown']);
    await tester.tap(_body);
    await tester.pump();
    links.opens = false;
    await tester.tap(_body);
    await tester.pump();
    await tester.tap(_close);
    await tester.pumpAndSettle();
    expect(events(), ['shown', 'opened', 'opened', 'closed']);
    final logged = logs.events.map((event) => event.encode()).join();
    expect(logged, isNot(contains('://')));
    expect(logged, isNot(contains('secret')));
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });

  testWidgets('outside its 24 hours, closed or not sideloaded it takes no room and asks nothing', (tester) async {
    final closed = await signed();
    closed.expiryBannerClosed();
    for (final model in [await signed(left: const Duration(hours: 24, minutes: 1)), closed, await signed(left: null)]) {
      final links = _Links();
      await show(tester, model, links);
      expect(_banner, findsNothing);
      expect(tester.getSize(find.byType(ExpiryBanner)).height, 0);
      expect(tester.getTopLeft(find.byKey(_below)).dy, 0);
      expect(links.asked, isEmpty);
      await tester.pumpWidget(const SizedBox());
    }
    expect(events(), isEmpty);
  });

  testWidgets('a return to the app reads the rule again', (tester) async {
    final links = _Links();
    final model = await signed(left: const Duration(hours: 24, minutes: 1));
    await show(tester, model, links);
    expect(_banner, findsNothing);
    now = now.add(const Duration(minutes: 2));
    await tester.pump();
    expect(_banner, findsNothing, reason: 'nothing ticks while the app is up');

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect(_banner, findsOneWidget);
    expect(find.text('签名明天到期'), findsOneWidget);
    expect(find.text('打开 SideStore'), findsOneWidget);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(links.asked, [sideStoreOpen, sideStoreOpen], reason: 'SideStore asked again on each return');
  });

  testWidgets('its colours by day and in 深色模式', (tester) async {
    Future<void> expectColours(int fill, int message, int action, int cross) async {
      final box = tester.widget<Container>(_banner).decoration! as BoxDecoration;
      expect(box.color, Color(fill));
      expect(tester.widget<Text>(find.text('签名今天到期')).style!.color, Color(message));
      expect(tester.widget<Text>(_action).style!.color, Color(action));
      expect(tester.widget<FollowCross>(find.byType(FollowCross)).color, Color(cross));
    }

    final model = await signed();
    await show(tester, model, _Links());
    await expectColours(0xFFFFF0F5, 0xFF18191C, 0xFFFF6699, 0xFF9499A0);
    await tester.pumpWidget(const SizedBox());

    BiliTheme.dark = true;
    await show(tester, model, _Links());
    await expectColours(0xFF3A222C, 0xFFE7E9EB, 0xFFD44E7D, 0xFF757A81);
  });
}

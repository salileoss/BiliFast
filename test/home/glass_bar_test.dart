import 'dart:async';
import 'dart:io';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/account/keychain_store.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/dynamic/fake_dynamic_api.dart';
import 'package:bilifast/dynamic/follow_tab/face_sheet.dart';
import 'package:bilifast/dynamic/follow_tab/follow_tab_page.dart';
import 'package:bilifast/home/glass_bar.dart';
import 'package:bilifast/home/home_page.dart';
import 'package:bilifast/home/home_tab_bar.dart';
import 'package:bilifast/home/main_shell.dart';
import 'package:bilifast/home/recent_store.dart';
import 'package:bilifast/home/tab_bar_icons.dart';
import 'package:bilifast/me/fake_me_api.dart';
import 'package:bilifast/me/me_page.dart';
import 'package:bilifast/message/fake_message_api.dart';
import 'package:bilifast/message/message_model.dart';
import 'package:bilifast/message/message_page.dart';
import 'package:bilifast/search/fake_search_api.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/skin/skin.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../app/fake_keychain.dart';
import '../dynamic/follow_tab/follow_fixtures.dart' show BadgeServices, RecordingFollowBadge, faces, posts;
import '../me/me_page_support.dart' show FixedSkinModel;
import '../playback/fakes.dart';
import '../support/look_alike.dart';
import '../support/stand_in_fonts.dart';
import '../video/mixed_lines.dart' show appTheme;
import 'fake_login_gate.dart';
import 'feed_fakes.dart';
import 'skin_fixtures.dart';

const _screen = ValueKey('screen');

/// A place's width in the capsule on a 440 pt screen.
const _place = (440 - 2 * GlassBarTheme.side) / 5;

/// The capsule's top over a 34 pt home indicator: 21 pt up, 62 pt tall.
const _capsuleTop = 956 - 21 - GlassBarTheme.height;

/// The row's 49 pt box, 78 pt over the screen's bottom.
const _rowTop = _capsuleTop + GlassBarTheme.rowTop;

late SkinPictures _pictures;

void main() {
  setUpAll(() async => _pictures = await SkinPictures.draw());
  tearDownAll(() => _pictures.dispose());

  late FeedHttp http;
  late AppServices services;
  late RecordingFollowBadge badge;
  late _Messages messages;

  setUp(() {
    http = FeedHttp()..pages[1] = [for (var i = 0; i < 20; i++) feedItem('BV1g$i')];
  });

  /// The shell at [size] (440×956 unless given) under a 62 pt status bar and a [safeBottom] home indicator, 液态玻璃底栏
  /// set to [glass]; [phone] makes it an iPhone 17 Pro Max at 3× under the system font, [dark] at night. [skin] is
  /// the equipped 装扮, its pictures decoded first; its model is returned.
  Future<FixedSkinModel?> show(
    WidgetTester tester, {
    bool glass = true,
    bool phone = false,
    bool dark = false,
    Size size = const Size(440, 956),
    double safeBottom = 34,
    Skin? skin,
  }) async {
    await tester.pumpWidget(const SizedBox.shrink());
    if (phone) {
      final saved = BiliFonts.family;
      addTearDown(() => BiliFonts.family = saved);
      await tester.runAsync(loadSystemFontStandIns);
      showAsPhone(tester, dark: dark);
    } else {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1
        ..padding = FakeViewPadding(top: 62, bottom: safeBottom)
        ..viewPadding = FakeViewPadding(top: 62, bottom: safeBottom);
      addTearDown(tester.view.reset);
    }
    final logger = Logger(session: 'test');
    final environment = await AppEnvironment.load(
      keychain: FakeKeychain(const StoredCookies(Canned.cookies)),
      http: http,
      logger: logger,
    );
    await environment.refreshAccount();
    final playback = AppPlayback(() => throw StateError('no playback here'));
    addTearDown(playback.dispose);
    badge = RecordingFollowBadge(environment);
    addTearDown(badge.dispose);
    messages = _Messages(environment);
    services = BadgeServices(
      badge: badge,
      environment: environment,
      playback: playback,
      recents: await RecentStore.load(null, logger: logger),
      searchApi: FakeSearchApi(defaultWord: '崩铁新版本即将上线'),
      meApi: FakeMeApi.demo(),
      dynamicApi: FakeDynamicApi(posts: posts(3, mid: 101), upList: faces),
      loginGate: FakeLoginGate(),
      messageApi: FakeMessageApi(),
      messages: messages,
    );
    await services.interfacePrefs.setGlassBar(glass);
    if (skin != null) await SkinPictures.load(tester, skin);
    final skins = skin == null ? null : FixedSkinModel(skin, environment: environment);
    if (skins != null) addTearDown(skins.dispose);
    if (phone) BiliFonts.family = BiliFonts.system;
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        builder: (context, child) => RepaintBoundary(
          key: _screen,
          child: AppScope(services: services, child: child!),
        ),
        home: MainShell(skin: skins),
      ),
    );
    return skins;
  }

  /// Lets requests answer and frames run without waiting on the loading cards' endless sweep.
  Future<void> settle(WidgetTester tester, [int frames = 10]) async {
    for (var i = 0; i < frames; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Finder slot(HomeTab tab) => find.byKey(ValueKey('home-tab-${tab.name}'));
  Finder capsule() => find.byKey(const ValueKey('glass-bar-plain'));
  Finder pill() => find.byKey(const ValueKey('home-tab-pill'));
  Finder count(HomeTab tab) => find.byKey(ValueKey('home-tab-${tab.name}-count'));

  Future<void> tapTab(WidgetTester tester, HomeTab tab) async {
    await tester.tap(slot(tab));
    await tester.pump();
  }

  Offset glyph(WidgetTester tester, HomeTab tab) =>
      tester.getCenter(find.descendant(of: slot(tab), matching: find.byType(HomeTabIcon)));

  Color? labelColour(WidgetTester tester, HomeTab tab) =>
      tester.widget<Text>(find.descendant(of: slot(tab), matching: find.text(tab.label))).style?.color;

  bool plain(WidgetTester tester) => tester.widget<GlassBarSurface>(find.byType(GlassBarSurface)).plain;

  MediaQueryData pageMedia(WidgetTester tester, Type page) =>
      MediaQuery.of(tester.element(find.byType(page, skipOffstage: false)));

  /// The place's box in the capsule over a 34 pt home indicator.
  Rect placeRect(int index) => Rect.fromLTWH(GlassBarTheme.side + _place * index, _capsuleTop, _place, 62);

  void expectSelected(WidgetTester tester, HomeTab selected) {
    for (final tab in HomeTab.values) {
      final on = tab == selected;
      expect(
        tester.getSemantics(slot(tab)),
        isSemantics(label: tab.label, isButton: true, hasTapAction: true, hasSelectedState: true, isSelected: on),
        reason: tab.label,
      );
      final icon = find.descendant(of: slot(tab), matching: find.byType(HomeTabIcon));
      expect(tester.widget<HomeTabIcon>(icon).selected, on, reason: tab.label);
      if (tab == HomeTab.post) continue;
      expect(labelColour(tester, tab), on ? HomeTabBarTheme.selected : HomeTabBarTheme.label, reason: tab.label);
    }
    expect(pill(), findsOneWidget);
    expect(find.descendant(of: slot(selected), matching: pill()), findsOneWidget);
  }

  for (final (safe, lift) in [(34.0, 21.0), (0.0, 8.0)]) {
    testWidgets(
      'over a ${safe.round()} pt home indicator the capsule is 62 pt tall, 21 pt from the sides and ${lift.round()} pt '
      'off the bottom; its surface ${GlassBarTheme.room.round()} pt bigger all round',
      (tester) async {
        await show(tester, safeBottom: safe);
        await settle(tester);
        final rect = Rect.fromLTRB(21, 956 - lift - 62, 419, 956 - lift);
        expect(tester.getRect(capsule()), rect);
        expect(tester.getRect(find.byType(GlassBarSurface)), rect.inflate(GlassBarTheme.room));
        expect(tester.getRect(slot(HomeTab.home)).top, rect.top);
        expect(tester.getRect(slot(HomeTab.mine)).bottomRight, offsetMoreOrLessEquals(rect.bottomRight));
        final shape = tester.widget<DecoratedBox>(capsule()).decoration as ShapeDecoration;
        expect(shape.color, GlassBarTheme.plainFill);
        expect(
          shape.shape,
          StadiumBorder(
            side: BorderSide(color: GlassBarTheme.plainRim, width: GlassBarTheme.plainRimWidth),
          ),
        );
        // The pill and the counts are the row's own; anything else painted would be a fill or a hairline.
        expect(
          find.descendant(of: find.byType(HomeTabBar), matching: find.byType(DecoratedBox)).evaluate().where((box) {
            final widget = box.widget as DecoratedBox;
            if (widget.key == const ValueKey('home-tab-pill')) return false;
            if (box.findAncestorWidgetOfExactType<TabCount>() != null) return false;
            return switch (widget.decoration) {
              BoxDecoration(:final color, :final border) => color != null || border != null,
              ShapeDecoration(:final color) => color != null,
              _ => true,
            };
          }),
          isEmpty,
          reason: 'no fill and no hairline',
        );
        expect(find.descendant(of: find.byType(HomeTabBar), matching: find.byType(ColoredBox)), findsNothing);
      },
    );
  }

  testWidgets("the five places share the capsule's width, centred from 60.8 pt 79.6 apart, the stock row's 49 pt box "
      '78 pt over the bottom; glyphs and labels as the stock bar draws them', (tester) async {
    await show(tester, glass: false);
    await settle(tester);
    final stock = {
      for (final tab in HomeTab.values)
        tab: (
          tester.getSize(find.descendant(of: slot(tab), matching: find.byType(HomeTabIcon))),
          tab == HomeTab.post ? null : tester.widget<Text>(find.text(tab.label)).style,
        ),
    };
    expect(tester.getRect(slot(HomeTab.home)).top, 956 - 83.0, reason: "the stock row's top");

    await show(tester);
    await settle(tester);
    for (final (i, tab) in HomeTab.values.indexed) {
      final centre = 60.8 + 79.6 * i;
      expect(tester.getRect(slot(tab)), rectMoreOrLessEquals(placeRect(i)), reason: tab.label);
      final icon = glyph(tester, tab);
      expect(icon.dx, moreOrLessEquals(centre, epsilon: 0.01), reason: tab.label);
      expect(
        icon.dy,
        moreOrLessEquals(
          _rowTop + (tab == HomeTab.post ? HomeTabBarTheme.postCentre : HomeTabBarTheme.iconCentre),
          epsilon: 0.01,
        ),
        reason: tab.label,
      );
      expect(
        tester.getSize(find.descendant(of: slot(tab), matching: find.byType(HomeTabIcon))),
        stock[tab]!.$1,
        reason: tab.label,
      );
      if (tab == HomeTab.post) {
        expect(find.text(tab.label), findsNothing, reason: 'the + has no label');
        continue;
      }
      final label = tester.getRect(find.text(tab.label));
      expect(label.center.dx, moreOrLessEquals(centre, epsilon: 0.01), reason: tab.label);
      expect(label.top, moreOrLessEquals(_rowTop + HomeTabBarTheme.labelTop, epsilon: 0.01), reason: tab.label);
      expect(tester.widget<Text>(find.text(tab.label)).style, stock[tab]!.$2, reason: tab.label);
    }
    expect(_rowTop, 956 - 78.0);
  });

  testWidgets('every place does what it does on the stock bar: 首页 again reloads 推荐, + says 暂未开放, the others '
      'switch; the whole capsule takes the taps, and beside it the page does', (tester) async {
    await show(tester);
    await settle(tester, 40);
    expectSelected(tester, HomeTab.home);
    final asked = List.of(http.asked);

    http.pages[1] = [for (var i = 0; i < 20; i++) feedItem('BV1fresh$i')];
    await tapTab(tester, HomeTab.home);
    await settle(tester, 20);
    expect(http.asked, [...asked, 1], reason: '首页 on 首页 refreshes 推荐');
    await settle(tester, 40);

    await tapTab(tester, HomeTab.post);
    expect(find.text('暂未开放'), findsOneWidget);
    await settle(tester, 60);
    expectSelected(tester, HomeTab.home);

    for (final (tab, page) in [
      (HomeTab.follow, FollowTabPage),
      (HomeTab.messages, MessagePage),
      (HomeTab.mine, MePage),
    ]) {
      await tapTab(tester, tab);
      await settle(tester);
      expectSelected(tester, tab);
      expect(find.byType(page), findsOneWidget, reason: tab.label);
      expect(find.byType(HomePage), findsNothing, reason: 'offstage');
    }
    expect(tester.widget<MePage>(find.byType(MePage)).active, isTrue);
    expect(messages.refreshes, 1);

    await tapTab(tester, HomeTab.messages);
    await settle(tester);
    final refreshes = messages.refreshes;
    await tapTab(tester, HomeTab.messages);
    await settle(tester);
    expect(messages.refreshes, refreshes + 1, reason: '消息 again reloads it');

    for (final (i, tab) in [(1, HomeTab.follow), (4, HomeTab.mine)]) {
      final place = placeRect(i);
      await tester.tapAt(Offset(place.center.dx, place.top + 1));
      await settle(tester);
      expectSelected(tester, tab);
      await tester.tapAt(Offset(place.center.dx, place.bottom - 1));
      await settle(tester);
      expectSelected(tester, tab);
    }
    final places = {for (final tab in HomeTab.values) tester.renderObject(slot(tab))};
    for (final at in [
      const Offset(10, _capsuleTop + 31),
      const Offset(430, _capsuleTop + 31),
      const Offset(220, _capsuleTop - 1),
      const Offset(220, 956 - 10),
    ]) {
      final path = tester.hitTestOnBinding(at).path;
      expect(path.where((entry) => places.contains(entry.target)), isEmpty, reason: '$at is the page\'s');
    }
    expect(http.asked, [...asked, 1]);
  });

  testWidgets("消息's and 关注's counts sit off their glyphs exactly as on the stock bar", (tester) async {
    Future<Map<HomeTab, (Offset, Size)>> measure() async {
      badge.show(3);
      messages.setBadge(120);
      await tester.pump();
      return {
        for (final tab in [HomeTab.follow, HomeTab.messages])
          tab: (tester.getCenter(count(tab)) - glyph(tester, tab), tester.getSize(count(tab))),
      };
    }

    await show(tester, glass: false);
    await settle(tester);
    final stock = await measure();
    await show(tester);
    await settle(tester);
    final glass = await measure();
    for (final tab in [HomeTab.follow, HomeTab.messages]) {
      expect(glass[tab]!.$1, offsetMoreOrLessEquals(stock[tab]!.$1), reason: tab.label);
      expect(glass[tab]!.$2, stock[tab]!.$2, reason: tab.label);
    }
    expect(
      stock[HomeTab.messages]!.$1,
      offsetMoreOrLessEquals(
        const Offset(MessageTabTheme.countRight, MessageTabTheme.countStockTop - HomeTabBarTheme.iconCentre),
      ),
    );
    expect(find.descendant(of: count(HomeTab.messages), matching: find.text('99+')), findsOneWidget);
    expect(find.descendant(of: count(HomeTab.follow), matching: find.text('3')), findsOneWidget);
    expect(tester.getSemantics(slot(HomeTab.messages)), isSemantics(label: '消息', value: '99+', isButton: true));

    messages.setBadge(0);
    await tester.pump();
    expect(count(HomeTab.messages), findsNothing);
  });

  testWidgets('a pill 4 pt inside the capsule and its place, under the glyph and label, behind the selected place '
      'only; it moves with the selection and never to 发布', (tester) async {
    await show(tester);
    await settle(tester);
    expect(pill(), findsOneWidget);
    expect(tester.getRect(pill()), rectMoreOrLessEquals(placeRect(0).deflate(GlassBarTheme.pillInset)));
    final decoration = tester.widget<DecoratedBox>(pill()).decoration as ShapeDecoration;
    expect(decoration.color, GlassBarTheme.pill);
    expect(decoration.shape, const StadiumBorder());
    final painted = find
        .descendant(
          of: slot(HomeTab.home),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget.key == const ValueKey('home-tab-pill') ||
                widget is HomeTabIcon ||
                (widget is Text && widget.data == HomeTab.home.label),
          ),
        )
        .evaluate()
        .map((element) => element.widget.runtimeType);
    expect(painted, [DecoratedBox, HomeTabIcon, Text], reason: 'painted first, under the glyph and the label');

    for (final (i, tab) in [(4, HomeTab.mine), (1, HomeTab.follow), (3, HomeTab.messages)]) {
      await tapTab(tester, tab);
      await settle(tester);
      expect(pill(), findsOneWidget, reason: tab.label);
      expect(
        find.descendant(of: slot(tab), matching: pill()),
        findsOneWidget,
        reason: tab.label,
      );
      expect(tester.getRect(pill()), rectMoreOrLessEquals(placeRect(i).deflate(GlassBarTheme.pillInset)));
    }

    await tapTab(tester, HomeTab.post);
    await settle(tester, 60);
    expect(find.descendant(of: slot(HomeTab.post), matching: pill()), findsNothing);
    expect(find.descendant(of: slot(HomeTab.messages), matching: pill()), findsOneWidget);
  });

  testWidgets("a dressing 装扮 leaves the glass bar stock (its icons, label colours and counts' place) while the pages "
      'keep theirs', (tester) async {
    final skin = _pictures.skin();
    final skins = await show(tester, skin: skin);
    await settle(tester);
    expect(HomeTabBar.dresses(skin), isTrue);
    expect(find.byKey(const ValueKey('home-tab-art')), findsNothing);
    expect(find.byType(HomeTabIcon), findsNWidgets(HomeTab.values.length));
    expect(find.byType(SkinTabIcon), findsNothing);
    expect(find.descendant(of: find.byType(HomeTabBar), matching: find.byType(SkinPicture)), findsNothing);
    expect(find.byKey(const ValueKey('home-tab-home-rise')), findsNothing);
    expect(tester.getRect(find.byType(HomeTabBar)).top, _capsuleTop, reason: 'nothing rises over the capsule');
    expect(capsule(), findsOneWidget);
    for (final tab in HomeTab.values.where((tab) => tab != HomeTab.post)) {
      expect(labelColour(tester, tab), tab == HomeTab.home ? HomeTabBarTheme.selected : HomeTabBarTheme.label);
    }
    badge.show(3);
    await tester.pump();
    expect(
      tester.getCenter(count(HomeTab.follow)) - glyph(tester, HomeTab.follow),
      offsetMoreOrLessEquals(
        const Offset(MessageTabTheme.countRight, MessageTabTheme.countStockTop - HomeTabBarTheme.iconCentre),
      ),
    );

    expect(tester.widget<HomePage>(find.byType(HomePage)).skin, same(skin));
    expect(tester.widget<FollowTabPage>(find.byType(FollowTabPage, skipOffstage: false)).skin, same(skin));
    expect(tester.widget<MessagePage>(find.byType(MessagePage, skipOffstage: false)).skin, same(skin));
    expect(tester.widget<MePage>(find.byType(MePage, skipOffstage: false)).skin, same(skins));
    expect(find.byKey(const ValueKey('home-head-art')), findsOneWidget, reason: "首页's header stays dressed");
    expect(pageMedia(tester, HomePage).padding.bottom, GlassBarTheme.extent(34));
  });

  testWidgets('turned off while running, a dressing 装扮 has its bar and layout back at once; on again, the glass; '
      'the pages and the layers over the bar keep their state', (tester) async {
    await show(tester, skin: _pictures.skin());
    await settle(tester);
    final home = tester.state(find.byType(HomePage));
    final me = tester.state(find.byType(MePage, skipOffstage: false));
    final sheet = tester.state(find.byType(FaceSheetLayer));

    await services.interfacePrefs.setGlassBar(false);
    await tester.pump();
    expect(find.byType(GlassBarSurface), findsNothing);
    expect(pill(), findsNothing);
    expect(find.byKey(const ValueKey('home-tab-art')), findsOneWidget);
    expect(find.byType(SkinTabIcon), findsNWidgets(4));
    expect(
      tester.getRect(find.byType(HomeTabBar)),
      const Rect.fromLTRB(0, 873 - HomeTabBarTheme.skinIconOverhang, 440, 956),
    );
    expect(tester.getRect(slot(HomeTab.home)), const Rect.fromLTWH(0, 873, 88, HomeTabBarTheme.height));
    expect(tester.getRect(find.byKey(const ValueKey('feed'))).bottom, 956);
    expect(pageMedia(tester, HomePage).padding.bottom, HomeTabBarTheme.height + 34);

    await services.interfacePrefs.setGlassBar(true);
    await tester.pump();
    expect(capsule(), findsOneWidget);
    expect(find.byKey(const ValueKey('home-tab-art')), findsNothing);
    expect(tester.getRect(slot(HomeTab.home)), rectMoreOrLessEquals(placeRect(0)));
    expect(tester.state(find.byType(HomePage)), same(home));
    expect(tester.state(find.byType(MePage, skipOffstage: false)), same(me));
    expect(tester.state(find.byType(FaceSheetLayer)), same(sheet));
  });

  testWidgets('turned on while running over the stock bar, the glass at once; off again, the stock layout exactly', (
    tester,
  ) async {
    await show(tester, glass: false);
    await settle(tester);
    final stockFeed = tester.getRect(find.byKey(const ValueKey('feed')));
    final stockBar = tester.getRect(find.byType(HomeTabBar));
    expect(stockFeed.bottom, 873);
    expect(find.byType(GlassBarSurface), findsNothing);

    await services.interfacePrefs.setGlassBar(true);
    await tester.pump();
    expect(capsule(), findsOneWidget);
    expect(tester.getRect(slot(HomeTab.home)), rectMoreOrLessEquals(placeRect(0)));
    expect(tester.getRect(find.byKey(const ValueKey('feed'))).bottom, 956);
    expect(pageMedia(tester, HomePage).padding.bottom, GlassBarTheme.extent(34));

    await services.interfacePrefs.setGlassBar(false);
    await tester.pump();
    expect(find.byType(GlassBarSurface), findsNothing);
    expect(tester.getRect(find.byKey(const ValueKey('feed'))), stockFeed);
    expect(tester.getRect(find.byType(HomeTabBar)), stockBar);
    expect(pageMedia(tester, HomePage).padding.bottom, 0);
  });

  for (final (safe, extent) in [(34.0, 83.0), (0.0, 70.0)]) {
    testWidgets('over a ${safe.round()} pt home indicator the pages run to the bottom inset ${extent.round()} pt, so '
        "推荐's end comes above the capsule and scrolls on behind it", (tester) async {
      /// The lowest card's bottom with 推荐 scrolled to its end.
      Future<double> end() async {
        final scroll = tester
            .state<ScrollableState>(
              find.descendant(of: find.byKey(const ValueKey('feed')), matching: find.byType(Scrollable)).first,
            )
            .position;
        for (var i = 0; i < 2; i++) {
          scroll.jumpTo(scroll.maxScrollExtent);
          await settle(tester);
        }
        return find
            .byWidgetPredicate((widget) => '${widget.key}'.startsWith("[<'feed-card-"))
            .evaluate()
            .map((card) => tester.getRect(find.byWidget(card.widget)).bottom)
            .reduce((a, b) => a > b ? a : b);
      }

      await show(tester, glass: false, safeBottom: safe);
      await settle(tester);
      final stockEnd = await end();

      await show(tester, safeBottom: safe);
      await settle(tester);
      expect(tester.getRect(find.byType(HomePage)).bottom, 956);
      expect(tester.getRect(find.byKey(const ValueKey('feed'))).bottom, 956);
      for (final page in [HomePage, FollowTabPage, MessagePage, MePage]) {
        expect(pageMedia(tester, page).padding.bottom, extent, reason: '$page');
        expect(pageMedia(tester, page).viewPadding.bottom, extent, reason: '$page');
      }
      final capsuleTop = tester.getRect(capsule()).top;
      expect(capsuleTop, 956 - extent);
      final glassEnd = await end();
      expect(glassEnd, lessThanOrEqualTo(capsuleTop));
      expect(
        capsuleTop - glassEnd,
        moreOrLessEquals(956 - HomeTabBarTheme.height - safe - stockEnd),
        reason: 'as far over the capsule as the stock bar\'s list ends over its row',
      );
    });
  }

  testWidgets('the iPad keeps its stock bar and layout with the switch on', (tester) async {
    const pad = Size(834, 1194);
    await show(tester, glass: false, size: pad);
    await settle(tester);
    final bar = tester.getRect(find.byType(HomeTabBar));
    final home = tester.getRect(find.byType(HomePage));

    await show(tester, size: pad);
    await settle(tester);
    expect(services.interfacePrefs.glassBar, isTrue);
    expect(find.byType(GlassBarSurface), findsNothing);
    expect(pill(), findsNothing);
    expect(tester.widget<HomeTabBar>(find.byType(HomeTabBar)).glass, isFalse);
    expect(tester.getRect(find.byType(HomeTabBar)), bar);
    expect(tester.getRect(find.byType(HomePage)), home);
    expect(pageMedia(tester, HomePage).padding.bottom, 0);
  });

  testWidgets(
    "the surface is plain while 关注's face sheet is up and through its 220 ms close, until its frost is gone",
    (tester) async {
      await show(tester);
      await settle(tester);
      await tapTab(tester, HomeTab.follow);
      await settle(tester);
      expect(plain(tester), isFalse);
      final frost = find.byKey(const ValueKey('face-sheet-frost'));

      await tester.tap(find.byKey(const ValueKey('follow-face-101')));
      await tester.pump();
      expect(plain(tester), isTrue, reason: 'from the frame its frost starts');
      await settle(tester, 12);
      expect(plain(tester), isTrue);

      await tester.tap(find.byKey(const ValueKey('face-sheet-close')));
      await tester.pump();
      expect(plain(tester), isTrue, reason: 'closed, but the frost is still fading');
      await tester.pump(DynamicFeedTheme.sheetOut - const Duration(milliseconds: 20));
      expect(frost, findsOneWidget);
      expect(plain(tester), isTrue);
      await tester.pump(const Duration(milliseconds: 20));
      expect(plain(tester), isTrue, reason: 'the frost, faded out, is let go in the next frame');
      await tester.pump(const Duration(milliseconds: 16));
      expect(frost, findsNothing);
      expect(plain(tester), isFalse, reason: 'in the same frame');

      await tester.tap(find.byKey(const ValueKey('follow-face-101')));
      await settle(tester, 12);
      messages.requestShow();
      await tester.pump();
      expect(find.byType(MessagePage), findsOneWidget);
      expect(plain(tester), isTrue, reason: 'a tapped 私信 notification closes it the same way');
      await settle(tester, 6);
      expect(frost, findsNothing);
      expect(plain(tester), isFalse);
    },
  );

  testWidgets('under Reduce Motion the face sheet closes at once, and the surface is the glass again in that frame', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await show(tester);
    await settle(tester);
    await tester.tap(slot(HomeTab.follow));
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('follow-face-101')));
    await tester.pump();
    expect(plain(tester), isTrue);

    await tester.tap(find.byKey(const ValueKey('face-sheet-close')));
    await tester.pump();
    expect(find.byKey(const ValueKey('face-sheet-frost')), findsNothing);
    expect(plain(tester), isFalse);
  });

  testWidgets('the bar gone as the window stops reading as a phone, then back: the row shows until the new bar '
      'stands', (tester) async {
    await show(tester);
    await settle(tester);
    bool rowHidden() => tester
        .widget<Offstage>(
          find
              .ancestor(
                of: find.byType(HomeTabBar, skipOffstage: false),
                matching: find.byType(Offstage, skipOffstage: false),
              )
              .first,
        )
        .offstage;
    tester.widget<GlassBarSurface>(find.byType(GlassBarSurface)).onNative!();
    await tester.pump();
    expect(rowHidden(), isTrue);

    tester.view.physicalSize = const Size(834, 1194);
    await tester.pump();
    await tester.pump();
    expect(find.byType(GlassBarSurface), findsNothing);
    tester.view.physicalSize = const Size(440, 956);
    await tester.pump();
    expect(find.byType(GlassBarSurface), findsOneWidget);
    expect(rowHidden(), isFalse);
  });

  testWidgets('beside, above and below the capsule the tap reaches 推荐, not only misses the bar', (tester) async {
    await show(tester);
    await settle(tester, 40);
    final feed = tester.renderObject(find.byKey(const ValueKey('feed')));
    for (final at in [
      const Offset(10, _capsuleTop + 31),
      const Offset(430, _capsuleTop + 31),
      const Offset(220, _capsuleTop - 1),
      const Offset(220, 956 - 10),
      // Inside the capsule's box, past its round ends.
      const Offset(24, _capsuleTop + 3),
      const Offset(416, _capsuleTop + 59),
    ]) {
      expect(
        tester.hitTestOnBinding(at).path.any((entry) => entry.target == feed),
        isTrue,
        reason: "$at is the page's",
      );
    }
  });

  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);
  final native = find.byKey(const ValueKey('glass-bar-native'));

  group('the surface', () {
    Widget host({
      bool plain = false,
      HomeTab selected = HomeTab.home,
      int messageBadge = 0,
      int followBadge = 0,
      ValueChanged<HomeTab>? onTap,
      VoidCallback? onNative,
    }) => Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: SizedBox(
          width: 398 + 2 * GlassBarTheme.room,
          height: GlassBarTheme.height + 2 * GlassBarTheme.room,
          child: GlassBarSurface(
            plain: plain,
            selected: selected,
            messageBadge: messageBadge,
            followBadge: followBadge,
            onTap: onTap,
            onNative: onNative,
          ),
        ),
      ),
    );

    testWidgets('off iOS is the plain capsule, its room inside its box, taking no touches', (tester) async {
      await tester.pumpWidget(host());
      expect(find.byType(UiKitView), findsNothing);
      expect(tester.getRect(capsule()), tester.getRect(find.byType(GlassBarSurface)).deflate(GlassBarTheme.room));
      expect(find.ancestor(of: capsule(), matching: find.byType(IgnorePointer)), findsWidgets);
    });

    group('on iOS', () {
      final views = _NativeViews();
      setUp(views.install);
      tearDown(views.uninstall);

      /// What the bar is told of the selection and counts, as it is made and in each `update`.
      Map<String, Object?> state({HomeTab selected = HomeTab.home, List<String?>? badges, int tap = 0}) => {
        'selected': selected.index,
        'badges': badges ?? List<String?>.filled(HomeTab.values.length, null),
        'tint': TabIconTheme.selectedInk.toARGB32(),
        'tap': tap,
      };

      testWidgets("the plain capsule stands in until the places are drawn and iOS has made the view; then the system's "
          'bar fills the whole box and takes the touches on it at once', (tester) async {
        final made = views.hold = Completer<void>();
        var told = 0;
        await tester.pumpWidget(host(onNative: () => told++));
        expect(capsule(), findsOneWidget);
        expect(find.byType(UiKitView), findsNothing, reason: 'the pictures are still being drawn');

        await views.make(tester);
        expect(find.byType(UiKitView), findsOneWidget);
        expect(capsule(), findsOneWidget, reason: 'iOS has not made the view yet');
        expect(told, 0);

        made.complete();
        await tester.pump();
        await tester.pump();
        expect(capsule(), findsNothing);
        expect(told, 1);
        expect(tester.getRect(native), tester.getRect(find.byType(GlassBarSurface)));
        final view = tester.widget<UiKitView>(native);
        expect(view.viewType, GlassBar.viewType);
        expect(view.hitTestBehavior, PlatformViewHitTestBehavior.opaque);
        final recognizer = view.gestureRecognizers!.single.constructor();
        addTearDown(recognizer.dispose);
        expect(recognizer, isA<EagerGestureRecognizer>());
        expect(find.ancestor(of: native, matching: find.byType(IgnorePointer)), findsNothing);
      }, variant: ios);

      testWidgets('made with the room, the margin, the five places as pictures at the screen\'s scale (发布 in its own '
          'colours, selecting nothing), the selection, the counts and the tint', (tester) async {
        await tester.pumpWidget(host(selected: HomeTab.messages, messageBadge: 120, followBadge: 3));
        await views.make(tester);
        final params = tester.widget<UiKitView>(native).creationParams! as Map<String, Object?>;
        expect(params.keys, unorderedEquals(['inset', 'margin', 'items', 'selected', 'badges', 'tint', 'tap']));
        expect(params['inset'], GlassBarTheme.room);
        expect(params['margin'], GlassBarTheme.barMargin);
        expect(params['selected'], HomeTab.messages.index);
        expect(params['badges'], [null, TabCount.label(3), null, '99+', null]);
        expect(params['tint'], TabIconTheme.selectedInk.toARGB32());
        expect(params['tap'], 0);

        final scale = tester.view.devicePixelRatio;
        void expectPng(Object? png, double side, String reason) {
          expect(png, isA<Uint8List>(), reason: reason);
          final bytes = png! as Uint8List;
          expect(bytes.take(8), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], reason: reason);
          expect(ByteData.sublistView(bytes).getUint32(16), (side * scale).ceil(), reason: '$reason: its width');
        }

        final items = (params['items']! as List<Object?>).cast<Map<String, Object?>>();
        expect(items, hasLength(HomeTab.values.length));
        for (final (i, tab) in HomeTab.values.indexed) {
          final item = items[i];
          expect(item['scale'], scale, reason: tab.label);
          if (tab == HomeTab.post) {
            expect(item['label'], isNull);
            expect(item['original'], isTrue);
            expect(item['selects'], isFalse);
            expect(item['selectedIcon'], isNull);
            expectPng(item['icon'], GlassBarTheme.post, tab.label);
            continue;
          }
          expect(item['label'], tab.label);
          expect(item['original'], isFalse, reason: tab.label);
          expect(item['selects'], isTrue, reason: tab.label);
          expectPng(item['icon'], GlassBarTheme.glyph, tab.label);
          expectPng(item['selectedIcon'], GlassBarTheme.glyph, '${tab.label} selected');
          if (tab == HomeTab.home || tab == HomeTab.mine) {
            expect(item['icon'], isNot(item['selectedIcon']), reason: '${tab.label} changes its face when selected');
          }
        }

        final create = views.calls('create').single.arguments as Map<Object?, Object?>;
        expect(create['viewType'], GlassBar.viewType);
        expect(
          const StandardMessageCodec().decodeMessage(ByteData.sublistView(create['params']! as Uint8List)),
          params,
        );
      }, variant: ios);

      testWidgets("a `select` from the bar is that place's tap; a bad index or malformed arguments are let go", (
        tester,
      ) async {
        final taps = <HomeTab>[];
        await tester.pumpWidget(host(onTap: taps.add));
        await views.make(tester);
        for (final (i, _) in HomeTab.values.indexed) {
          await views.send('select', {'index': i, 'tap': i + 1});
        }
        expect(taps, HomeTab.values);

        for (final arguments in <Object?>[
          null,
          3,
          [1, 9],
          {'index': HomeTab.values.length, 'tap': 9},
          {'index': -1, 'tap': 9},
          {'index': '1', 'tap': 9},
          {'index': 1.0, 'tap': 9},
          {'index': 1, 'tap': '9'},
          {'index': 1},
          {'tap': 9},
        ]) {
          await views.send('select', arguments);
        }
        await views.send('selected', {'index': 1, 'tap': 9});
        await tester.pump();
        expect(taps, HomeTab.values, reason: 'nothing more');

        await tester.pumpWidget(host(selected: HomeTab.mine, onTap: taps.add));
        expect(views.updates.last, state(selected: HomeTab.mine, tap: HomeTab.values.length));
      }, variant: ios);

      testWidgets('an `update` tells the bar a new selection or count with the last tap it heard, and only when '
          'something changed', (tester) async {
        await tester.pumpWidget(host());
        await views.make(tester);
        expect(views.updates, [state()], reason: 'once made, what it shows');

        await tester.pumpWidget(host());
        expect(views.updates, hasLength(1));

        await views.send('select', {'index': HomeTab.messages.index, 'tap': 4});
        await tester.pumpWidget(host(selected: HomeTab.messages));
        expect(views.updates.last, state(selected: HomeTab.messages, tap: 4));

        await tester.pumpWidget(host(selected: HomeTab.messages, messageBadge: 120));
        expect(views.updates.last, state(selected: HomeTab.messages, badges: [null, null, null, '99+', null], tap: 4));

        await tester.pumpWidget(host(selected: HomeTab.messages, messageBadge: 120, followBadge: 7));
        final both = state(selected: HomeTab.messages, badges: [null, TabCount.label(7), null, '99+', null], tap: 4);
        expect(views.updates.last, both);
        final sent = views.updates.length;

        await tester.pumpWidget(host(selected: HomeTab.messages, messageBadge: 120, followBadge: 7));
        await tester.pumpWidget(host(plain: true, selected: HomeTab.messages, messageBadge: 120, followBadge: 7));
        expect(views.updates, hasLength(sent), reason: 'nothing it shows changed');

        await tester.pumpWidget(host(selected: HomeTab.messages, followBadge: 7));
        expect(views.updates.last, state(selected: HomeTab.messages, badges: [null, '7', null, null, null], tap: 4));
        expect(views.updates, hasLength(sent + 1));
      }, variant: ios);

      testWidgets('plain, the capsule shows over a view kept out of the frame, which comes back without being made '
          'again', (tester) async {
        await tester.pumpWidget(host());
        await views.make(tester);
        await tester.pumpWidget(host(plain: true));
        expect(capsule(), findsOneWidget);
        expect(native, findsNothing);
        expect(find.byKey(const ValueKey('glass-bar-native'), skipOffstage: false), findsOneWidget);

        await tester.pumpWidget(host());
        expect(capsule(), findsNothing);
        expect(native, findsOneWidget);
        expect(views.calls('create'), hasLength(1));
        expect(views.calls('dispose'), isEmpty);
      }, variant: ios);

      testWidgets("inside the capsule a touch is the bar's; in the room round it and past its round ends, the page's", (
        tester,
      ) async {
        await tester.pumpWidget(host());
        await views.make(tester);
        final bar = tester.renderObject(native);
        final box = tester.getRect(find.byType(GlassBarSurface));
        final shape = box.deflate(GlassBarTheme.room);
        bool hits(Offset at) => tester.hitTestOnBinding(at).path.any((entry) => entry.target == bar);
        for (final at in [
          shape.center,
          shape.centerLeft + const Offset(2, 0),
          shape.centerRight - const Offset(2, 0),
          shape.topCenter + const Offset(0, 1),
          shape.bottomCenter - const Offset(0, 1),
        ]) {
          expect(hits(at), isTrue, reason: '$at is the bar\'s');
        }
        for (final at in [
          box.centerLeft + const Offset(GlassBarTheme.room / 2, 0),
          box.centerRight - const Offset(GlassBarTheme.room / 2, 0),
          box.topCenter + const Offset(0, GlassBarTheme.room / 2),
          box.bottomCenter - const Offset(0, GlassBarTheme.room / 2),
          shape.topLeft + const Offset(3, 3),
          shape.bottomRight - const Offset(3, 3),
        ]) {
          expect(hits(at), isFalse, reason: '$at is the page\'s');
        }
      }, variant: ios);

      testWidgets('at night the pictures are drawn again and sent in an `update` of their own, after the tint', (
        tester,
      ) async {
        await tester.pumpWidget(host());
        await views.make(tester);
        final day = (tester.widget<UiKitView>(native).creationParams! as Map<String, Object?>)['items']! as List;
        final sent = views.updates.length;

        BiliTheme.dark = true;
        await tester.pumpWidget(host());
        await views.until(tester, () => views.updates.any((update) => update.containsKey('items')));
        final updates = views.updates.skip(sent).toList();
        expect(updates, hasLength(2));
        expect(updates.first, state(), reason: "the night's tint at once");
        expect(updates.first['tint'], BiliColors.pink.toARGB32());
        expect(updates.last.keys, ['items']);
        final night = updates.last['items']! as List;
        expect(night, hasLength(HomeTab.values.length));
        final post = HomeTab.post.index;
        expect((night[post]! as Map)['icon'], isNot((day[post]! as Map)['icon']), reason: '发布 keeps its own colours');
        expect(views.calls('create'), hasLength(1), reason: 'the same view');
      }, variant: ios);
    });
  });

  group("on iOS, the system's tab bar in the shell", () {
    final views = _NativeViews();
    setUp(views.install);
    tearDown(views.uninstall);

    testWidgets("once made it takes the row's place: its `select`s switch places, 发布 says 暂未开放; while the face "
        'sheet is up the row is back over the plain capsule', (tester) async {
      await show(tester);
      await settle(tester);
      expect(slot(HomeTab.home), findsOneWidget, reason: "Flutter's row until iOS has made the bar");
      expect(capsule(), findsOneWidget);

      await views.make(tester);
      expect(slot(HomeTab.home), findsNothing);
      expect(find.byKey(const ValueKey('home-tab-home'), skipOffstage: false), findsOneWidget, reason: 'offstage');
      expect(capsule(), findsNothing);
      expect(tester.getRect(native), tester.getRect(find.byType(GlassBarSurface)));
      final bar = tester.renderObject(native);
      for (final (i, _) in HomeTab.values.indexed) {
        expect(tester.hitTestOnBinding(placeRect(i).center).path.any((entry) => entry.target == bar), isTrue);
      }

      await views.send('select', {'index': HomeTab.follow.index, 'tap': 1});
      await settle(tester);
      expect(find.byType(FollowTabPage), findsOneWidget);
      expect(find.byType(HomePage), findsNothing);
      expect(views.updates.last, containsPair('selected', HomeTab.follow.index));
      expect(views.updates.last, containsPair('tap', 1));

      await views.send('select', {'index': HomeTab.post.index, 'tap': 2});
      await tester.pump();
      expect(find.text('暂未开放'), findsOneWidget);
      await settle(tester, 60);
      expect(find.byType(FollowTabPage), findsOneWidget);
      expect(tester.widget<GlassBarSurface>(find.byType(GlassBarSurface)).selected, HomeTab.follow);

      await tester.tap(find.byKey(const ValueKey('follow-face-101')));
      await tester.pump();
      expect(plain(tester), isTrue);
      expect(slot(HomeTab.follow), findsOneWidget);
      expect(capsule(), findsOneWidget);
      expect(native, findsNothing);
      await settle(tester, 12);

      await tester.tap(find.byKey(const ValueKey('face-sheet-close')));
      await settle(tester);
      expect(plain(tester), isFalse);
      expect(slot(HomeTab.follow), findsNothing);
      expect(capsule(), findsNothing);
      expect(native, findsOneWidget);
      expect(views.calls('create'), hasLength(1));
    }, variant: ios);

    testWidgets("inside the capsule the touch is the bar's; beside, above, below and past its round ends, 推荐's", (
      tester,
    ) async {
      await show(tester);
      await settle(tester, 40);
      await views.make(tester);
      final feed = tester.renderObject(find.byKey(const ValueKey('feed')));
      final bar = tester.renderObject(native);
      bool reaches(Offset at, RenderObject target) => tester.hitTestOnBinding(at).path.any((e) => e.target == target);
      for (final at in [const Offset(220, _capsuleTop + 31), const Offset(40, _capsuleTop + 31)]) {
        expect(reaches(at, bar), isTrue, reason: "$at is the bar's");
        expect(reaches(at, feed), isFalse, reason: "$at is the bar's");
      }
      for (final at in [
        const Offset(10, _capsuleTop + 31),
        const Offset(430, _capsuleTop + 31),
        const Offset(220, _capsuleTop - 1),
        const Offset(220, 956 - 10),
        const Offset(24, _capsuleTop + 3),
        const Offset(416, _capsuleTop + 59),
      ]) {
        expect(reaches(at, feed), isTrue, reason: "$at is the page's");
        expect(reaches(at, bar), isFalse, reason: "$at is the page's");
      }
    }, variant: ios);

    testWidgets('switched off and on again, the row shows until the new bar is made', (tester) async {
      await show(tester);
      await settle(tester);
      await views.make(tester);
      expect(slot(HomeTab.home), findsNothing);

      await services.interfacePrefs.setGlassBar(false);
      await tester.pump();
      expect(find.byType(GlassBarSurface), findsNothing);
      expect(slot(HomeTab.home), findsOneWidget);

      await services.interfacePrefs.setGlassBar(true);
      await tester.pump();
      expect(slot(HomeTab.home), findsOneWidget, reason: 'the new bar is not made yet');
      expect(capsule(), findsOneWidget);

      await views.make(tester, count: 2);
      expect(slot(HomeTab.home), findsNothing);
      expect(capsule(), findsNothing);
      expect(native, findsOneWidget);
    }, variant: ios);
  });

  for (final dark in [false, true]) {
    testWidgets("on KaiC's iPhone ${dark ? 'at night' : 'by day'}, the capsule, its rim and the pill in their tokens", (
      tester,
    ) async {
      await show(tester, phone: true, dark: dark);
      await settle(tester, 40);
      messages.setBadge(3);
      await tester.pump();
      expect(tester.getRect(capsule()), const Rect.fromLTRB(21, _capsuleTop, 419, 956 - 21.0));
      final shape = tester.widget<DecoratedBox>(capsule()).decoration as ShapeDecoration;
      expect(shape.color, dark ? const Color(0xF217181A) : const Color(0xF2FFFFFF));
      expect((shape.shape as StadiumBorder).side.color, BiliColors.divider);
      final fill = (tester.widget<DecoratedBox>(pill()).decoration as ShapeDecoration).color;
      expect(fill, dark ? const Color(0x1FFFFFFF) : const Color(0x14000000));
      expect(labelColour(tester, HomeTab.mine), dark ? const Color(0xFFA2A7AE) : const Color(0xFF61666D));

      final shots = Platform.environment['BILIFAST_SHOTS'];
      if (shots != null) await saveShot(tester, find.byKey(_screen), '$shots/glass-bar-${dark ? 'dark' : 'light'}.png');
    });
  }
}

/// iOS's side of the platform views channel and of each glass bar's own channel: `create` answered (or held until
/// [hold] completes), every call recorded.
class _NativeViews {
  final views = <MethodCall>[];
  final bars = <int, List<MethodCall>>{};
  Completer<void>? hold;

  static TestDefaultBinaryMessenger get _messenger => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  static MethodChannel _bar(int id) => MethodChannel('${GlassBar.viewType}/$id');

  void install() {
    views.clear();
    bars.clear();
    hold = null;
    _messenger.setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      views.add(call);
      if (call.method == 'create') {
        final id = (call.arguments as Map<Object?, Object?>)['id']! as int;
        final calls = bars[id] = [];
        _messenger.setMockMethodCallHandler(_bar(id), (call) async {
          calls.add(call);
          return null;
        });
        await hold?.future;
      }
      return null;
    });
  }

  void uninstall() {
    _messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    for (final id in bars.keys) {
      _messenger.setMockMethodCallHandler(_bar(id), null);
    }
  }

  Iterable<MethodCall> calls(String method) => views.where((call) => call.method == method);

  /// The `update`s sent to the newest bar.
  List<Map<Object?, Object?>> get updates => [
    for (final call in bars[bars.keys.last]!)
      if (call.method == 'update') call.arguments as Map<Object?, Object?>,
  ];

  /// Sends a call from the newest bar as iOS would, failing if Dart answers with an error.
  Future<void> send(String method, Object? arguments) async {
    final reply = Completer<ByteData?>();
    await _messenger.handlePlatformMessage(
      _bar(bars.keys.last).name,
      const StandardMethodCodec().encodeMethodCall(MethodCall(method, arguments)),
      reply.complete,
    );
    expect(const StandardMethodCodec().decodeEnvelope((await reply.future)!), isNull);
  }

  /// Gives the engine real time between frames until [done]: the places' pictures are drawn by it.
  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 500 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
      await tester.pump();
    }
    expect(done(), isTrue);
  }

  /// Waits until [count] views have been asked for, then lets iOS's answer land.
  Future<void> make(WidgetTester tester, {int count = 1}) async {
    await until(tester, () => calls('create').length >= count);
    await tester.pump();
    await tester.pump();
  }
}

/// 消息's model with its badge set by the test, counting the page's reloads; it asks Bilibili nothing.
class _Messages extends MessageModel {
  _Messages(AppEnvironment environment) : super(api: FakeMessageApi(), environment: environment);

  int refreshes = 0;
  int _badge = 0;

  void setBadge(int badge) {
    _badge = badge;
    notifyListeners();
  }

  @override
  int get badge => _badge;

  @override
  void start() {}

  @override
  Future<bool> refresh() async {
    refreshes++;
    return true;
  }
}

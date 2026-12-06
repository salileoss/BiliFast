import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bilifast/danmaku/block_rule_store.dart';
import 'package:bilifast/danmaku/danmaku_session.dart';
import 'package:bilifast/danmaku/danmaku_settings.dart';
import 'package:bilifast/danmaku/danmaku_settings_store.dart';
import 'package:bilifast/device/device_controls.dart';
import 'package:bilifast/device/orientation.dart';
import 'package:bilifast/playback/danmaku_feed.dart';
import 'package:bilifast/player_ui/chrome_state.dart';
import 'package:bilifast/player_ui/panels/danmaku_panel_glyphs.dart';
import 'package:bilifast/player_ui/panels/panel_controller.dart';
import 'package:bilifast/player_ui/panels/panel_layer.dart';
import 'package:bilifast/player_ui/player_ui.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/fake_page_api.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../playback/fakes.dart';
import '../../support/fake_player_session.dart';
import 'sheet_rig.dart' show expectPullAtTopOnly;

/// Everything the panel reaches, and what it asked for.
class SettingsRig {
  SettingsRig(this.ui, this.store, this.toasts, this.logins);

  final PlayerUi ui;
  final DanmakuSettingsStore store;
  final List<String> toasts;

  /// One entry per login asked for.
  final List<void> logins;

  PanelController get panels => ui.panels;

  DanmakuSettings get settings => store.value;
}

/// The page under the panel layer, with 弹幕设置 open: landscape (292), the small player's light sheet (293) or
/// 竖屏's (40).
Future<SettingsRig> pumpSettings(
  WidgetTester tester, {
  required bool landscape,
  bool vertical = false,
  DanmakuSettings settings = const DanmakuSettings(),
  bool loggedIn = true,
  double pixelRatio = 1,
  EdgeInsets padding = EdgeInsets.zero,
  double? playerBottom,
  Color background = BiliColors.videoBackground,
  Key? boundary,
}) async {
  final size = landscape ? const Size(956, 440) : const Size(440, 956);
  tester.view.physicalSize = size * pixelRatio;
  tester.view.devicePixelRatio = pixelRatio;
  tester.view.padding = FakeViewPadding(
    left: padding.left * pixelRatio,
    top: padding.top * pixelRatio,
    right: padding.right * pixelRatio,
    bottom: padding.bottom * pixelRatio,
  );
  addTearDown(tester.view.reset);
  final orientation = OrientationController();
  if (landscape) orientation.enterLandscape();
  if (vertical) orientation.enterVertical();
  final chrome = ChromeState();
  final panels = PanelController();
  final session = FakePlayerSession();
  final store = DanmakuSettingsStore.memory(settings);
  final api = FakePageApi();
  final logger = Logger(session: 'test');
  final feed = DanmakuFeed(
    client: BiliClient(transport: Canned.http(), cookies: CookieJar(Canned.cookies), logger: logger),
    logger: logger,
  );
  final rules = BlockRuleStore(api: api, isLoggedIn: () => loggedIn);
  final logins = <void>[];
  final danmaku = DanmakuSession(
    feed: feed,
    settings: store,
    rules: rules,
    api: api,
    target: () => null,
    position: () => 0,
    isLoggedIn: () => loggedIn,
    isVip: () => false,
    accountMid: () => 0,
    requestLogin: () => logins.add(null),
  );
  final ui = PlayerUi(
    session: session,
    chrome: chrome,
    panels: panels,
    orientation: orientation,
    device: NoDeviceControls(),
    onBack: () {},
    danmaku: danmaku,
  );
  final toasts = <String>[];
  await tester.pumpWidget(
    MaterialApp(
      home: RepaintBoundary(
        key: boundary,
        child: Stack(
          children: [
            Positioned.fill(child: ColoredBox(color: background)),
            Positioned.fill(
              child: PanelLayer(ui: ui, playerBottom: playerBottom),
            ),
          ],
        ),
      ),
    ),
  );
  addTearDown(() {
    danmaku.dispose();
    rules.dispose();
    feed.dispose();
    store.dispose();
    chrome.dispose();
    panels.dispose();
    orientation.dispose();
    session.dispose();
  });
  panels.open(PlayerPanel.danmakuSettings);
  await tester.pumpAndSettle();
  return SettingsRig(ui, store, toasts, logins);
}

Finder get panelFrame => find.byKey(const ValueKey('panel-frame'));

Future<void> tapKey(WidgetTester tester, String key) async {
  final target = find.byKey(ValueKey(key));
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Finder slider(String title) => find.byKey(ValueKey('danmaku-slider-$title'));

/// Taps the slider [share] of the way along its thumb's travel.
Future<void> tapSlider(WidgetTester tester, String title, double share) async {
  await tester.ensureVisible(slider(title));
  await tester.pumpAndSettle();
  final box = tester.getRect(slider(title));
  const inset = DanmakuPanelTheme.sliderThumbInset;
  await tester.tapAt(Offset(box.left + inset + share * (box.width - 2 * inset), box.center.dy));
  await tester.pumpAndSettle();
}

/// Lets a toast run out, so no timer is left when the test ends.
Future<void> clearToast(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(seconds: 3));
  await tester.pumpAndSettle();
}

void main() {
  group('landscape', () {
    testWidgets('a hard-edged strip 382 wide with the rows of 07 in order', (tester) async {
      await pumpSettings(tester, landscape: true);
      expect(tester.getRect(panelFrame), const Rect.fromLTWH(574, 0, 382, 440));
      for (final title in [
        '弹幕设置',
        '查看更多',
        '显示区域',
        '不透明度',
        '画面防挡',
        '按弹幕类型屏蔽',
        '重复弹幕隐藏',
        '底部字幕区域防挡',
        '人像防挡',
        '更多工具',
        '弹幕观看屏蔽词',
        '添加屏蔽词',
        '当前弹幕列表',
        '重置弹幕设置',
      ]) {
        expect(find.text(title), findsOneWidget, reason: title);
      }
      expect(find.text('字体大小'), findsNothing);
      expect(find.text('弹幕速度'), findsNothing);
      expect(find.text('互动弹幕列表'), findsNothing);
      final shade = tester.widgetList<ColoredBox>(find.byType(ColoredBox)).map((box) => box.color);
      expect(shade, contains(DanmakuPanelTheme.shade));
    });

    testWidgets('the cards run 16 in from the strip to 16 short of the safe area, the first 48 down', (tester) async {
      await pumpSettings(tester, landscape: true, padding: const EdgeInsets.only(left: 62, right: 62, bottom: 21));
      final card = find.ancestor(of: find.text('显示区域'), matching: find.byType(DecoratedBox)).first;
      expect(tester.getRect(card).left, 590);
      expect(tester.getRect(card).right, 878);
      expect(tester.getRect(card).top, 48);
      expect(tester.getRect(card).height, 2 * DanmakuPanelTheme.sliderRow);
    });

    testWidgets('scrolled to the end, 重置弹幕设置 sits 24 below the last card and the content ends at the bottom', (
      tester,
    ) async {
      await pumpSettings(tester, landscape: true, padding: const EdgeInsets.only(left: 62, right: 62, bottom: 21));
      await tester.drag(panelFrame, const Offset(0, -2000));
      await tester.pumpAndSettle();
      final reset = tester.getRect(find.byKey(const ValueKey('danmaku-reset')));
      expect(reset.bottom, closeTo(440 - DanmakuPanelTheme.endGap, 0.01));
      final card = find.ancestor(of: find.text('当前弹幕列表'), matching: find.byType(DecoratedBox)).last;
      expect(reset.center.dy - tester.getRect(card).bottom, closeTo(DanmakuPanelTheme.resetCentre, 0.01));
    });

    testWidgets('显示区域 snaps to its five stops and shows the share as a percentage', (tester) async {
      final rig = await pumpSettings(tester, landscape: true);
      expect(find.text('50%'), findsOneWidget);
      await tapSlider(tester, '显示区域', 0.1);
      expect(rig.settings.area, 0.1);
      expect(find.text('10%'), findsOneWidget);
      await tapSlider(tester, '显示区域', 0.7);
      expect(rig.settings.area, 0.75);
      await tapSlider(tester, '显示区域', 1);
      expect(rig.settings.area, 1);
      expect(find.text('100%'), findsWidgets);
    });

    testWidgets('不透明度 follows a drag, 20% to 100%', (tester) async {
      final rig = await pumpSettings(tester, landscape: true);
      await tapSlider(tester, '不透明度', 0);
      expect(rig.settings.opacity, 0.2);
      expect(find.text('20%'), findsOneWidget);
      await tapSlider(tester, '不透明度', 0.625);
      expect(rig.settings.opacity, 0.7);
      expect(find.text('70%'), findsOneWidget);
      final box = tester.getRect(slider('不透明度'));
      await tester.dragFrom(Offset(box.left + 10, box.center.dy), Offset(box.width, 0));
      await tester.pumpAndSettle();
      expect(rig.settings.opacity, 1);
    });

    testWidgets('a slider answers the accessibility increase and decrease', (tester) async {
      final rig = await pumpSettings(tester, landscape: true);
      final handle = tester.ensureSemantics();
      final node = tester.getSemantics(find.ancestor(of: slider('显示区域'), matching: find.byType(Semantics)).first);
      expect(node.label, '显示区域');
      expect(node.value, '50%');
      expect(node.increasedValue, '75%');
      expect(node.decreasedValue, '25%');
      node.owner!.performAction(node.id, SemanticsAction.increase);
      await tester.pumpAndSettle();
      expect(rig.settings.area, 0.75);
      handle.dispose();
    });

    testWidgets('查看更多 adds 字体大小 and 弹幕速度 to the card, then goes', (tester) async {
      await pumpSettings(tester, landscape: true);
      final card = find.ancestor(of: find.text('显示区域'), matching: find.byType(DecoratedBox)).first;
      await tapKey(tester, 'danmaku-more');
      expect(find.text('查看更多'), findsNothing);
      expect(find.text('字体大小'), findsOneWidget);
      expect(find.text('弹幕速度'), findsOneWidget);
      expect(find.text('100%'), findsWidgets);
      expect(find.text('适中'), findsOneWidget);
      expect(tester.getRect(card).height, 4 * DanmakuPanelTheme.sliderRow);
    });

    testWidgets("字体大小 runs 50% to 200%, full screen's own; 弹幕速度 snaps to 极慢 … 极快", (tester) async {
      final rig = await pumpSettings(tester, landscape: true);
      await tapKey(tester, 'danmaku-more');
      await tapSlider(tester, '字体大小', 1);
      expect(rig.settings.scaleLandscape, 2);
      expect(find.text('200%'), findsOneWidget);
      await tapSlider(tester, '字体大小', 0);
      expect(rig.settings.scaleLandscape, 0.5);
      expect(rig.settings.scale, 1, reason: "the small player's stays");
      expect(rig.settings.scaleVertical, 1);
      for (final (share, speed, name) in [(0.0, 0, '极慢'), (0.3, 1, '较慢'), (0.74, 3, '较快'), (1.0, 4, '极快')]) {
        await tapSlider(tester, '弹幕速度', share);
        expect(rig.settings.speed, speed);
        expect(find.text(name), findsOneWidget);
      }
    });

    group('字体大小 under a finger', () {
      /// Puts a finger on the slider [share] along, the panel opened out; the stored scales are counted.
      Future<(TestGesture, List<double>, Rect)> press(WidgetTester tester, SettingsRig rig, double share) async {
        await tapKey(tester, 'danmaku-more');
        await tester.ensureVisible(slider('字体大小'));
        await tester.pumpAndSettle();
        final stored = <double>[];
        rig.store.addListener(() => stored.add(rig.settings.scaleLandscape));
        final box = tester.getRect(slider('字体大小'));
        const inset = DanmakuPanelTheme.sliderThumbInset;
        final at = Offset(box.left + inset + share * (box.width - 2 * inset), box.center.dy);
        final gesture = await tester.startGesture(at);
        return (gesture, stored, box);
      }

      /// One 1% step a frame, the finger never still.
      Future<void> slide(WidgetTester tester, TestGesture gesture, Rect box, int steps) async {
        const inset = DanmakuPanelTheme.sliderThumbInset;
        final step = (box.width - 2 * inset) / 150;
        for (var i = 0; i < steps; i++) {
          await gesture.moveBy(Offset(step, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
      }

      testWidgets('a drag shows its value as it goes and stores it once the value holds 100 ms', (tester) async {
        final rig = await pumpSettings(tester, landscape: true);
        final (gesture, stored, box) = await press(tester, rig, 1 / 3);
        await slide(tester, gesture, box, 30);
        expect(stored, isEmpty, reason: 'the danmaku keep flying as they are');
        expect(rig.settings.scaleLandscape, 1);
        final row = find.ancestor(of: slider('字体大小'), matching: find.byType(Stack)).first;
        final shown = find.descendant(of: row, matching: find.textContaining('%'));
        final value = tester.widget<Text>(shown).data!;
        expect(int.parse(value.replaceAll('%', '')), inInclusiveRange(128, 132));

        await tester.pump(const Duration(milliseconds: 60));
        expect(stored, isEmpty);
        await tester.pump(const Duration(milliseconds: 50));
        expect(stored, hasLength(1));
        expect('${(stored.single * 100).round()}%', value);

        await tester.pump(const Duration(milliseconds: 300));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(stored, hasLength(1), reason: 'held still and let go: nothing new');
      });

      testWidgets('lifting the finger stores the value at once', (tester) async {
        final rig = await pumpSettings(tester, landscape: true);
        final (gesture, stored, box) = await press(tester, rig, 1 / 3);
        await slide(tester, gesture, box, 30);
        expect(stored, isEmpty);
        await gesture.up();
        await tester.pump();
        expect(stored, hasLength(1));
        expect(rig.settings.scaleLandscape, closeTo(1.3, 0.02));
        await tester.pumpAndSettle();
        expect(stored, hasLength(1));
      });

      testWidgets('closing the panel mid-drag keeps the value under the finger', (tester) async {
        final rig = await pumpSettings(tester, landscape: true);
        final (gesture, stored, box) = await press(tester, rig, 1 / 3);
        await slide(tester, gesture, box, 30);
        rig.panels.close();
        await tester.pumpAndSettle();
        expect(stored, hasLength(1));
        expect(rig.settings.scaleLandscape, closeTo(1.3, 0.02));
        await gesture.up();
      });

      testWidgets('an accessibility step is stored at once', (tester) async {
        final rig = await pumpSettings(tester, landscape: true);
        await tapKey(tester, 'danmaku-more');
        final handle = tester.ensureSemantics();
        final node = tester.getSemantics(find.ancestor(of: slider('字体大小'), matching: find.byType(Semantics)).first);
        node.owner!.performAction(node.id, SemanticsAction.increase);
        await tester.pump();
        expect(rig.settings.scaleLandscape, closeTo(1.075, 0.006));
        handle.dispose();
      });
    });

    for (final (key, read) in <(String, bool Function(DanmakuSettings))>[
      ('fixed', (settings) => settings.filter.blockFixed),
      ('scroll', (settings) => settings.filter.blockScroll),
      ('colored', (settings) => settings.filter.blockColored),
      ('advanced', (settings) => settings.filter.blockAdvanced),
      ('count', (settings) => settings.filter.blockCount),
    ]) {
      testWidgets('the $key square blocks its type, pink with the ⊘, and a second tap lets it back', (tester) async {
        final rig = await pumpSettings(tester, landscape: true);
        DanmakuPanelGlyph glyph() => tester.widget<DanmakuPanelGlyph>(
          find.descendant(of: find.byKey(ValueKey('danmaku-type-$key')), matching: find.byType(DanmakuPanelGlyph)),
        );
        expect(glyph().blocked, isFalse);
        await tapKey(tester, 'danmaku-type-$key');
        expect(read(rig.settings), isTrue);
        expect(glyph().blocked, isTrue);
        expect(glyph().color, BiliColors.pink);
        await tapKey(tester, 'danmaku-type-$key');
        expect(read(rig.settings), isFalse);
        expect(glyph().color, DanmakuPanelTheme.text);
      });
    }

    for (final (title, read) in <(String, bool Function(DanmakuSettings))>[
      ('重复弹幕隐藏', (settings) => settings.filter.dedupe),
      ('底部字幕区域防挡', (settings) => settings.filter.hideBottom),
      ('弹幕观看屏蔽词', (settings) => settings.filter.applyRules),
    ]) {
      testWidgets('$title switches and switches back', (tester) async {
        final rig = await pumpSettings(tester, landscape: true);
        final before = read(rig.settings);
        await tapKey(tester, 'danmaku-toggle-$title');
        expect(read(rig.settings), !before);
        await tapKey(tester, 'danmaku-toggle-$title');
        expect(read(rig.settings), before);
      });
    }

    testWidgets('人像防挡 starts on (08), switches off and back, and toasts nothing', (tester) async {
      final rig = await pumpSettings(tester, landscape: true);
      final handle = tester.ensureSemantics();
      Matcher shown(bool on) => isSemantics(isToggled: on, hasToggledState: true);
      SemanticsNode row() => tester.getSemantics(find.bySemanticsLabel('人像防挡'));
      expect(rig.settings.peopleShield, isTrue);
      expect(row(), shown(true));
      await tapKey(tester, 'danmaku-toggle-人像防挡');
      expect(rig.settings, const DanmakuSettings(peopleShield: false), reason: 'nothing else changed');
      expect(row(), shown(false));
      expect(find.textContaining('后续版本'), findsNothing);
      await tapKey(tester, 'danmaku-toggle-人像防挡');
      expect(rig.settings.peopleShield, isTrue);
      expect(row(), shown(true));
      handle.dispose();
    });

    testWidgets('添加屏蔽词 opens its panel', (tester) async {
      final rig = await pumpSettings(tester, landscape: true);
      await tapKey(tester, 'danmaku-block-words');
      expect(rig.panels.value, PlayerPanel.blockWords);
    });

    testWidgets('logged out, 添加屏蔽词 asks the page for the login, toasts nothing and stays', (tester) async {
      final rig = await pumpSettings(tester, landscape: true, loggedIn: false);
      await tapKey(tester, 'danmaku-block-words');
      expect(rig.logins, hasLength(1));
      expect(find.text('请先登录'), findsNothing);
      expect(rig.panels.value, PlayerPanel.danmakuSettings);
    });

    testWidgets('当前弹幕列表 opens its panel', (tester) async {
      final rig = await pumpSettings(tester, landscape: true);
      await tapKey(tester, 'danmaku-list');
      expect(rig.panels.value, PlayerPanel.danmakuList);
    });

    testWidgets('重置弹幕设置 asks first; 我再想想 keeps the settings', (tester) async {
      const changed = DanmakuSettings(area: 0.1, opacity: 0.5, speed: 4);
      final rig = await pumpSettings(tester, landscape: true, settings: changed);
      await tapKey(tester, 'danmaku-reset');
      final dialog = find.byKey(const ValueKey('panel-confirm'));
      expect(dialog, findsOneWidget);
      expect(tester.getRect(dialog).center, const Offset(478, 220));
      expect(tester.getSize(dialog).width, DanmakuPanelTheme.dialogWidth);
      expect(find.text('我再想想'), findsOneWidget);
      expect(find.text('确定'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('panel-confirm-cancel')));
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(rig.settings, changed);
      expect(rig.panels.value, PlayerPanel.danmakuSettings);
    });

    testWidgets('重置弹幕设置 then 确定 puts every value back', (tester) async {
      final rig = await pumpSettings(
        tester,
        landscape: true,
        settings: const DanmakuSettings(area: 0.1, opacity: 0.5, scale: 1.5, speed: 4),
      );
      await tapKey(tester, 'danmaku-reset');
      await tester.tap(find.byKey(const ValueKey('panel-confirm-ok')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('panel-confirm')), findsNothing);
      expect(rig.settings, const DanmakuSettings());
      expect(rig.panels.value, PlayerPanel.danmakuSettings);
    });

    testWidgets('closing the panel takes the confirm with it', (tester) async {
      final rig = await pumpSettings(tester, landscape: true);
      await tapKey(tester, 'danmaku-reset');
      rig.panels.close();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('panel-confirm')), findsNothing);
    });

    testWidgets('every control carries a label for accessibility presses', (tester) async {
      await pumpSettings(tester, landscape: true);
      final handle = tester.ensureSemantics();
      for (final label in [
        '查看更多',
        '固定',
        '滚动',
        '彩色',
        '高级',
        '计数',
        '重复弹幕隐藏',
        '底部字幕区域防挡',
        '人像防挡',
        '弹幕观看屏蔽词',
        '添加屏蔽词',
        '当前弹幕列表',
        '重置弹幕设置',
      ]) {
        expect(find.bySemanticsLabel(label), findsOneWidget, reason: label);
      }
      for (final title in ['显示区域', '不透明度']) {
        final node = tester.getSemantics(find.ancestor(of: slider(title), matching: find.byType(Semantics)).first);
        expect(node.label, title);
        expect(node.flagsCollection.isSlider, isTrue);
      }
      handle.dispose();
    });
  });

  group('portrait', () {
    testWidgets("pulled down by its list, it closes only when the drag began at the list's top", (tester) async {
      final rig = await pumpSettings(tester, landscape: false, playerBottom: 459);
      await expectPullAtTopOnly(tester, rig.panels, PlayerPanel.danmakuSettings, find.text('按弹幕类型屏蔽'), down: 20);
    });

    testWidgets("under the small player, 293's sheet: 显示区域 and 不透明度 folded under 查看更多 ⌄", (tester) async {
      await pumpSettings(tester, landscape: false, playerBottom: 459);
      expect(tester.getRect(panelFrame).top, 459);
      expect(tester.getRect(panelFrame).bottom, 956);
      final sheet = tester.widget<DecoratedBox>(
        find.descendant(of: panelFrame, matching: find.byType(DecoratedBox)).first,
      );
      expect((sheet.decoration as BoxDecoration).color, DanmakuPanelTheme.lightBackground);
      for (final title in [
        '弹幕设置',
        '查看更多',
        '显示区域',
        '不透明度',
        '按弹幕类型屏蔽',
        '重复弹幕隐藏',
        '底部字幕区域防挡',
        '人像防挡',
        '弹幕观看屏蔽词',
        '重置弹幕设置',
      ]) {
        expect(find.text(title), findsOneWidget, reason: title);
      }
      for (final title in ['字体大小', '弹幕速度', '添加屏蔽词', '当前弹幕列表']) {
        expect(find.text(title), findsNothing, reason: title);
      }
      final more = tester.widget<Text>(find.text('查看更多'));
      expect(more.style!.color, DanmakuPanelTheme.lightMore);
      final card = find.ancestor(of: find.text('显示区域'), matching: find.byType(DecoratedBox)).first;
      expect(tester.getRect(card).height, 2 * DanmakuPanelTheme.sliderRow);
    });

    testWidgets("查看更多 unfolds 字体大小 and 弹幕速度 as 295 and leaves the header bare until the sheet closes", (tester) async {
      final rig = await pumpSettings(tester, landscape: false, playerBottom: 459);
      final card = find.ancestor(of: find.text('显示区域'), matching: find.byType(DecoratedBox)).first;
      await tapKey(tester, 'danmaku-more');
      expect(find.text('查看更多'), findsNothing);
      expect(find.byKey(const ValueKey('danmaku-more')), findsNothing);
      expect(find.text('字体大小'), findsOneWidget);
      expect(find.text('弹幕速度'), findsOneWidget);
      expect(tester.getRect(card).height, closeTo(4 * DanmakuPanelTheme.sliderRow, 0.01));

      await tapSlider(tester, '不透明度', 0.625);
      expect(find.text('字体大小'), findsOneWidget, reason: 'a change keeps it open');

      rig.panels.close();
      await tester.pumpAndSettle();
      rig.panels.open(PlayerPanel.danmakuSettings);
      await tester.pumpAndSettle();
      expect(find.text('查看更多'), findsOneWidget);
      expect(find.text('字体大小'), findsNothing);
    });

    testWidgets('the sliders, squares and switches write the settings there too', (tester) async {
      final rig = await pumpSettings(tester, landscape: false, playerBottom: 459);
      await tapSlider(tester, '显示区域', 0.25);
      expect(rig.settings.area, 0.25);
      await tapSlider(tester, '不透明度', 0.625);
      expect(rig.settings.opacity, 0.7);
      await tapKey(tester, 'danmaku-more');
      await tapSlider(tester, '字体大小', 1);
      expect(rig.settings.scale, 2);
      expect(rig.settings.scaleLandscape, 1, reason: "full screen's stays");
      expect(rig.settings.scaleVertical, 1);
      await tapSlider(tester, '弹幕速度', 0);
      expect(rig.settings.speed, 0);
      await tapKey(tester, 'danmaku-toggle-底部字幕区域防挡');
      expect(rig.settings.filter.hideBottom, isTrue);
      await tapKey(tester, 'danmaku-type-colored');
      expect(rig.settings.filter.blockColored, isTrue);
      await tapKey(tester, 'danmaku-toggle-重复弹幕隐藏');
      expect(rig.settings.filter.dedupe, isTrue);
      await tapKey(tester, 'danmaku-toggle-弹幕观看屏蔽词');
      expect(rig.settings.filter.applyRules, isFalse);
      await tapKey(tester, 'danmaku-toggle-人像防挡');
      expect(rig.settings.peopleShield, isFalse);
      await tapKey(tester, 'danmaku-toggle-人像防挡');
      expect(rig.settings.peopleShield, isTrue);
      expect(find.textContaining('后续版本'), findsNothing);
    });

    testWidgets('重置弹幕设置 asks over the whole screen there too', (tester) async {
      final rig = await pumpSettings(
        tester,
        landscape: false,
        playerBottom: 459,
        settings: const DanmakuSettings(speed: 0),
      );
      await tapKey(tester, 'danmaku-reset');
      expect(tester.getRect(find.byKey(const ValueKey('panel-confirm'))).center, const Offset(220, 478));
      await tester.tap(find.byKey(const ValueKey('panel-confirm-ok')));
      await tester.pumpAndSettle();
      expect(rig.settings, const DanmakuSettings());
    });
  });

  group('竖屏', () {
    testWidgets("keeps 40 and 41's sheet: every slider but 显示区域 shown, no fold, no 底部字幕区域防挡", (tester) async {
      await pumpSettings(tester, landscape: false, vertical: true);
      for (final title in ['弹幕设置', '不透明度', '字体大小', '弹幕速度', '重复弹幕隐藏', '人像防挡', '弹幕观看屏蔽词']) {
        expect(find.text(title), findsOneWidget, reason: title);
      }
      for (final title in ['显示区域', '查看更多', '底部字幕区域防挡', '添加屏蔽词', '当前弹幕列表']) {
        expect(find.text(title), findsNothing, reason: title);
      }
    });

    testWidgets("字体大小 there is 竖屏's own", (tester) async {
      final rig = await pumpSettings(
        tester,
        landscape: false,
        vertical: true,
        settings: const DanmakuSettings(scale: 1.25, scaleLandscape: 1.5, scaleVertical: 0.5),
      );
      expect(find.text('50%'), findsOneWidget);
      await tapSlider(tester, '字体大小', 1);
      expect(rig.settings.scaleVertical, 2);
      expect(rig.settings.scale, 1.25);
      expect(rig.settings.scaleLandscape, 1.5);
    });
  });

  group('字体大小 per presentation', () {
    const sizes = DanmakuSettings(scale: 1.25, scaleLandscape: 1.5, scaleVertical: 0.5);

    /// The value 字体大小's row shows.
    String shown(WidgetTester tester) {
      final row = find.ancestor(of: slider('字体大小'), matching: find.byType(Stack)).first;
      return tester.widget<Text>(find.descendant(of: row, matching: find.textContaining('%'))).data!;
    }

    testWidgets('each sheet shows its own size', (tester) async {
      await pumpSettings(tester, landscape: true, settings: sizes);
      await tapKey(tester, 'danmaku-more');
      expect(shown(tester), '150%');
      await pumpSettings(tester, landscape: false, playerBottom: 459, settings: sizes);
      await tapKey(tester, 'danmaku-more');
      expect(shown(tester), '125%');
      await pumpSettings(tester, landscape: false, vertical: true, settings: sizes);
      expect(shown(tester), '50%');
    });

    testWidgets("turned with the panel open, it shows and writes the new presentation's", (tester) async {
      final rig = await pumpSettings(tester, landscape: false, playerBottom: 459, settings: sizes);
      await tapKey(tester, 'danmaku-more');
      expect(shown(tester), '125%');

      rig.ui.orientation.enterLandscape();
      tester.view.physicalSize = const Size(956, 440);
      await tester.pumpAndSettle();
      expect(rig.panels.value, PlayerPanel.danmakuSettings);
      expect(find.text('字体大小'), findsOneWidget, reason: 'still unfolded');
      expect(shown(tester), '150%');
      await tapSlider(tester, '字体大小', 0);
      expect(rig.settings.scaleLandscape, 0.5);
      expect(rig.settings.scale, 1.25);

      rig.ui.orientation.exitToInline();
      tester.view.physicalSize = const Size(440, 956);
      await tester.pumpAndSettle();
      expect(find.text('字体大小'), findsOneWidget, reason: 'still unfolded');
      expect(shown(tester), '125%');
    });

    testWidgets('a drag under way when the phone turns is kept for the presentation it began in', (tester) async {
      final rig = await pumpSettings(tester, landscape: false, playerBottom: 459, settings: sizes);
      await tapKey(tester, 'danmaku-more');
      await tester.ensureVisible(slider('字体大小'));
      await tester.pumpAndSettle();
      final box = tester.getRect(slider('字体大小'));
      const inset = DanmakuPanelTheme.sliderThumbInset;
      final travel = box.width - 2 * inset;
      final gesture = await tester.startGesture(Offset(box.left + inset + (1.25 - 0.5) / 1.5 * travel, box.center.dy));
      await gesture.moveBy(Offset(travel / 3, 0));
      await tester.pump();
      expect(rig.settings.scale, 1.25, reason: 'still under the finger');

      rig.ui.orientation.enterLandscape();
      tester.view.physicalSize = const Size(956, 440);
      await tester.pumpAndSettle();
      expect(rig.settings.scale, closeTo(1.75, 0.02));
      expect(rig.settings.scaleLandscape, 1.5);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(rig.settings.scaleLandscape, 1.5);
    });
  });

  group('the slider', () {
    testWidgets("runs 16 in from the card, the thumb's edge reaching its ends (292, 293, 295)", (tester) async {
      await pumpSettings(tester, landscape: false, playerBottom: 459, settings: const DanmakuSettings(area: 0.1));
      final card = tester.getRect(find.ancestor(of: find.text('显示区域'), matching: find.byType(DecoratedBox)).first);
      final track = tester.getRect(slider('显示区域'));
      expect(track.left - card.left, 16);
      expect(card.right - track.right, 16);
      expect(DanmakuPanelTheme.sliderThumbInset, DanmakuPanelTheme.sliderThumb / 2);
    });
  });

  group('Reduce Motion', () {
    /// Taps [key] once it is in view, then draws one frame.
    Future<void> tapOnce(WidgetTester tester, String key) async {
      await tester.ensureVisible(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pump();
    }

    testWidgets('查看更多, a switch, a snapping slider and the reset confirm land in one frame', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
        disableAnimations: true,
      );
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final rig = await pumpSettings(tester, landscape: true);

      await tapOnce(tester, 'danmaku-more');
      expect(tester.hasRunningAnimations, isFalse);
      expect(find.text('查看更多'), findsNothing);
      expect(find.text('字体大小'), findsOneWidget);
      final fades = tester.widgetList<Opacity>(find.ancestor(of: find.text('字体大小'), matching: find.byType(Opacity)));
      expect(fades.map((fade) => fade.opacity), everyElement(1));

      await tapOnce(tester, 'danmaku-toggle-重复弹幕隐藏');
      expect(rig.settings.filter.dedupe, isTrue);
      expect(tester.hasRunningAnimations, isFalse);

      await tester.ensureVisible(slider('显示区域'));
      await tester.pumpAndSettle();
      final box = tester.getRect(slider('显示区域'));
      await tester.tapAt(Offset(box.left + DanmakuPanelTheme.sliderThumbInset, box.center.dy));
      await tester.pump();
      expect(rig.settings.area, DanmakuSettings.areas.first);
      expect(tester.hasRunningAnimations, isFalse);

      await tapOnce(tester, 'danmaku-reset');
      expect(find.byKey(const ValueKey('panel-confirm')), findsOneWidget);
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('without it, the same changes animate', (tester) async {
      await pumpSettings(tester, landscape: true);
      await tapOnce(tester, 'danmaku-more');
      expect(tester.hasRunningAnimations, isTrue);
      await tester.pumpAndSettle();
      await tapOnce(tester, 'danmaku-toggle-重复弹幕隐藏');
      expect(tester.hasRunningAnimations, isTrue);
      await tester.pumpAndSettle();
      await tapOnce(tester, 'danmaku-reset');
      expect(tester.hasRunningAnimations, isTrue);
      await tester.pumpAndSettle();
    });
  });
}

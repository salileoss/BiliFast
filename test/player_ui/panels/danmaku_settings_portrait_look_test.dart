import 'dart:io';

import 'package:bilifast/app/phone_frame.dart';
import 'package:bilifast/danmaku/danmaku_settings.dart';
import 'package:bilifast/player_ui/panels/danmaku_panel_glyphs.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/look_alike.dart';
import '../../support/stand_in_fonts.dart';
import 'danmaku_settings_panel_test.dart' show SettingsRig, pumpSettings, slider;

// Its own file: the stand-ins replace Roboto and the Cupertino families for every later test in the isolate.

/// 弹幕设置 under the small player as 293 (folded) and 295 (查看更多 opened, 字体大小 at 50%) draw it, at 3× under the
/// system font. Positions in pt, read off the screenshots in px / 3. With BILIFAST_SHOTS naming a folder outside the
/// repo, the shots are saved there for tools/screen_diff.py.
void main() {
  const shot = ValueKey('shot');
  const settings = DanmakuSettings(area: 0.25, opacity: 0.7, scale: 0.5);

  Future<SettingsRig> show(WidgetTester tester) async {
    final saved = BiliFonts.family;
    addTearDown(() => BiliFonts.family = saved);
    BiliFonts.family = BiliFonts.system;
    await tester.runAsync(loadSystemFontStandIns);
    return pumpSettings(
      tester,
      landscape: false,
      settings: settings,
      pixelRatio: 3,
      padding: PhoneFrame.portraitPadding,
      background: const Color(0xFF000000),
      boundary: shot,
    );
  }

  Future<void> save(WidgetTester tester, String name) async {
    final shots = Platform.environment['BILIFAST_SHOTS'];
    if (shots != null) await saveShot(tester, find.byKey(shot), '$shots/$name.png');
  }

  Rect card(WidgetTester tester, String title) =>
      tester.getRect(find.ancestor(of: find.text(title), matching: find.byType(DecoratedBox)).first);

  /// Where the thumb's centre sits along [title]'s track.
  double thumb(WidgetTester tester, String title, double position) {
    final track = tester.getRect(slider(title));
    const inset = DanmakuPanelTheme.sliderThumbInset;
    return track.left + inset + position * (track.width - 2 * inset);
  }

  testWidgets('293: the header with 查看更多 ⌄, 显示区域 at 25% and 不透明度 at 70% on one card', (tester) async {
    await show(tester);
    await save(tester, '293-ours');

    // The sheet from the player's foot (309.33), the card 67.33 under it.
    expect(tester.getRect(find.byKey(const ValueKey('panel-frame'))).top, closeTo(309.33, 0.5));
    final first = card(tester, '显示区域');
    expect(first.top, closeTo(376.67, 0.5));
    expect(first.left, 16);
    expect(first.right, 424);
    expect(first.bottom, closeTo(512.33, 0.5));
    expect(card(tester, '按弹幕类型屏蔽').top, closeTo(568.67, 0.5));

    // 弹幕设置 and 查看更多 share a line centred at 354.67; the ⌄'s ink ends at 422, the text's 5.33 before it.
    expect(tester.getCenter(find.text('弹幕设置')).dy, closeTo(354.67, 0.7));
    expect(tester.getCenter(find.text('查看更多')).dy, closeTo(354.67, 0.7));
    final chevron = tester.getRect(
      find.descendant(of: find.byKey(const ValueKey('danmaku-more')), matching: find.byType(DanmakuPanelGlyph)),
    );
    expect(chevron.right, closeTo(422, 0.7));
    expect(chevron.left - tester.getRect(find.text('查看更多')).right, closeTo(5.33, 0.5));
    expect(tester.widget<Text>(find.text('查看更多')).style!.color, DanmakuPanelTheme.lightMore);

    // The tracks run 32 to 408, centred 45.83 down their rows; the thumbs at 130 (25%) and 265 (70%).
    final area = tester.getRect(slider('显示区域'));
    expect(area.left, 32);
    expect(area.right, 408);
    expect(area.center.dy, closeTo(422.5, 0.5));
    expect(tester.getCenter(find.text('显示区域')).dy, closeTo(398.5, 0.7));
    expect(thumb(tester, '显示区域', 0.25), closeTo(130, 0.7));
    expect(thumb(tester, '不透明度', 0.625), closeTo(265, 0.7));
    expect(tester.getRect(slider('不透明度')).center.dy, closeTo(490.5, 0.5));
    expect(find.text('25%'), findsOneWidget);
    expect(find.text('70%'), findsOneWidget);
    expect(find.text('底部字幕区域防挡'), findsOneWidget);
  });

  testWidgets('295: 查看更多 opens 字体大小 at 50% and 弹幕速度 under 不透明度, the header bare', (tester) async {
    await show(tester);
    // Tapped where it is: tapKey's ensureVisible would scroll the sheet's top under the grabber.
    await tester.tap(find.byKey(const ValueKey('danmaku-more')));
    await tester.pumpAndSettle();
    await save(tester, '295-ours');

    expect(find.text('查看更多'), findsNothing);
    final first = card(tester, '显示区域');
    expect(first.top, closeTo(376.67, 0.5));
    expect(first.bottom, closeTo(648.33, 0.5));
    expect(card(tester, '按弹幕类型屏蔽').top, closeTo(704.67, 0.5));
    expect(tester.getRect(slider('字体大小')).center.dy, closeTo(558.5, 0.5));
    expect(tester.getRect(slider('弹幕速度')).center.dy, closeTo(626.5, 0.5));
    expect(thumb(tester, '字体大小', 0), closeTo(39, 0.5));
    expect(find.text('50%'), findsOneWidget);
    expect(find.text('适中'), findsOneWidget);
  });

  testWidgets('293, 295: the cards are cut flat at 922, the home indicator band left to the sheet', (tester) async {
    await show(tester);
    final scroll = find.byKey(const ValueKey('danmaku-settings-scroll'));
    expect(tester.getRect(scroll).bottom, closeTo(922, 0.01));
    expect(tester.getRect(find.byKey(const ValueKey('panel-frame'))).bottom, 956);

    await tester.tap(find.byKey(const ValueKey('danmaku-more')));
    await tester.pumpAndSettle();
    expect(tester.getRect(scroll).bottom, closeTo(922, 0.01));
  });
}

import 'dart:math' as math;

import 'package:bilifast/settings/settings_confirm.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/system_font.dart';

void main() {
  testWidgets('under the system font, its words fall back to PingFang SC', (tester) async {
    Future<void> show() => tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: SettingsConfirm(title: '退出登录', message: '确定退出当前账号？', action: '退出', onConfirm: () {}, onCancel: () {}),
      ),
    );
    await expectSystemFallback(tester, show, find.text('退出登录'));
    await expectSystemFallback(tester, show, find.text('确定退出当前账号？'));
    await expectSystemFallback(tester, show, find.text('退出'));
  });

  group('geometry', () {
    Future<void> show(WidgetTester tester, SettingsConfirm confirm) async {
      tester.view
        ..physicalSize = const Size(440, 956)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(Directionality(textDirection: TextDirection.ltr, child: confirm));
    }

    final box = find.byKey(const ValueKey('settings-confirm'));
    Finder button(String label) => find.byKey(ValueKey('settings-confirm-$label'));
    const side = 80 + SettingsTheme.confirmSide;

    void expectRect(Rect actual, Rect expected) {
      for (final (a, e) in [
        (actual.left, expected.left),
        (actual.top, expected.top),
        (actual.right, expected.right),
        (actual.bottom, expected.bottom),
      ]) {
        expect(a, closeTo(e, 0.01), reason: '$actual against $expected');
      }
    }

    // Measured before the alert took bulleted lines: the other alerts must not move by a fraction of a point.
    testWidgets('a message alert is as it was', (tester) async {
      await show(
        tester,
        SettingsConfirm(title: '退出登录', message: '确定退出当前账号？', action: '退出', onConfirm: () {}, onCancel: () {}),
      );
      expectRect(tester.getRect(box), const Rect.fromLTRB(80, 404.467, 360, 551.533));
      expectRect(tester.getRect(find.text('退出登录')), const Rect.fromLTRB(100, 429.267, 340, 451.267));
      expectRect(tester.getRect(find.text('确定退出当前账号？')), const Rect.fromLTRB(100, 469.867, 340, 487.867));
      expectRect(tester.getRect(button('取消')), const Rect.fromLTRB(80, 507.533, 220, 551.533));
      expectRect(tester.getRect(button('退出')), const Rect.fromLTRB(220, 507.533, 360, 551.533));
    });

    testWidgets('a title-only alert is as it was', (tester) async {
      await show(tester, SettingsConfirm(title: '清除日志？', action: '清除', onConfirm: () {}, onCancel: () {}));
      expectRect(tester.getRect(box), const Rect.fromLTRB(80, 419.867, 360, 536.133));
      expectRect(tester.getRect(find.text('清除日志？')), const Rect.fromLTRB(100, 444.667, 340, 466.667));
      expectRect(tester.getRect(button('取消')), const Rect.fromLTRB(80, 492.133, 220, 536.133));
    });

    testWidgets('lines: a • each in the message style, left-aligned, the alert as tall as they need', (tester) async {
      await show(
        tester,
        SettingsConfirm(
          title: '有新版本',
          lines: const ['点一下进度条就能跳转', '修复误触'],
          action: '下载',
          onConfirm: () {},
          onCancel: () {},
        ),
      );
      final bullets = find.text('•');
      expect(bullets, findsNWidgets(2));
      final first = tester.getRect(find.text('点一下进度条就能跳转'));
      final second = tester.getRect(find.text('修复误触'));
      const text = side + SettingsTheme.confirmBulletIndent;
      expect((tester.getRect(bullets.first).left, tester.getRect(bullets.last).left), (side, side));
      expect((first.left, second.left), (text, text));
      expect(tester.getRect(bullets.first).top, first.top);
      expect(first.height, SettingsTheme.confirmMessageLine);
      expect(second.top - first.bottom, SettingsTheme.confirmBulletGap);
      final title = tester.getRect(find.text('有新版本'));
      expect(first.top - title.bottom, closeTo(SettingsTheme.confirmMessageGap, 0.01));
      expect(
        tester.getRect(button('取消')).top - second.bottom,
        closeTo(SettingsTheme.confirmMessageBottom + SettingsTheme.confirmRule, 0.01),
      );
      for (final label in ['点一下进度条就能跳转', '•']) {
        final style = tester.widget<Text>(find.text(label).first).style!;
        expect((style.fontSize, style.color), (SettingsTheme.confirmMessageText, SettingsTheme.confirmMessage));
      }
    });

    testWidgets('a long line wraps under its text, not under its •', (tester) async {
      const long = '收藏夹、稍后再看可以连续播放：正序、倒序、随机，收藏夹 ⋮ 里新增播放全部';
      await show(
        tester,
        SettingsConfirm(title: '有新版本', lines: const [long], action: '下载', onConfirm: () {}, onCancel: () {}),
      );
      final line = tester.getRect(find.text(long));
      expect(line.height, greaterThan(SettingsTheme.confirmMessageLine * 2), reason: 'it wraps');
      expect(line.left, side + SettingsTheme.confirmBulletIndent);
      expect(line.right, lessThanOrEqualTo(360 - SettingsTheme.confirmSide));
      // The paragraph starts at the indent, so its wrapped lines must start at its own left edge: none under the •.
      final paragraph = tester.renderObject<RenderParagraph>(find.text(long));
      final glyphs = paragraph.getBoxesForSelection(const TextSelection(baseOffset: 0, extentOffset: long.length));
      final wrapped = glyphs.where((glyph) => glyph.top >= SettingsTheme.confirmMessageLine - 1);
      expect(wrapped, isNotEmpty);
      expect(glyphs.map((glyph) => glyph.left).reduce(math.min), 0);
      expect(wrapped.map((glyph) => glyph.left).reduce(math.min), 0);
      final bullet = tester.getRect(find.text('•'));
      expect(bullet.top, line.top);
      expect(bullet.right, lessThanOrEqualTo(line.left));
    });
  });
}

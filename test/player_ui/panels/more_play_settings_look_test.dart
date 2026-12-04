import 'dart:io';

import 'package:bilifast/player_ui/panels/panel_controller.dart';
import 'package:bilifast/player_ui/panels/panel_glyphs.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/look_alike.dart';
import 'sheet_rig.dart';

/// 277: the small player's ⋮ scrolled to its last rows, 更多播放设置 under 镜像翻转. With BILIFAST_SHOTS naming a folder
/// outside the repo, the 3× shot is saved there for tools/screen_diff.py.
void main() {
  final shots = Platform.environment['BILIFAST_SHOTS'];

  testWidgets("277: 更多播放设置's row, its icon and › as the official sheet draws them", (tester) async {
    await tester.runAsync(loadIconFonts);
    final rig = await pumpSheetRig(tester, look: true, session: singleVideo());
    await openSheet(tester, rig, PlayerPanel.more);
    final row = find.byKey(const ValueKey('more-play-settings'));
    final icon = find.descendant(of: row, matching: find.byType(Image));
    final context = tester.element(icon);
    await tester.runAsync(() => precacheImage(tester.widget<Image>(icon).image, context));
    // Scrolled as 277 is, the row between its hairlines at 785.33 and 837.33.
    final scroll = tester.state<ScrollableState>(find.ancestor(of: row, matching: find.byType(Scrollable)).first);
    scroll.position.jumpTo(scroll.position.pixels + tester.getTopLeft(row).dy - 785 - 1 / 3);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    if (shots != null) await saveShot(tester, find.byKey(SheetRig.shot), '$shots/277-ours.png');

    final rowRect = tester.getRect(row);
    expect(rowRect.top, closeTo(785.33, 0.01));
    expect(rowRect.height, 52);
    // 277's icon ink: 33.67-51.33 × 804.33-820.67; the picture is cut to its ink.
    final iconRect = tester.getRect(icon);
    expect(iconRect.left, closeTo(33.67, 0.34));
    expect(iconRect.right, closeTo(51.33, 0.34));
    expect(iconRect.top, closeTo(804.33, 0.34));
    expect(iconRect.bottom, closeTo(820.67, 0.34));
    // The words and › in the columns 镜像翻转's words and 弹幕设置's › take.
    expect(tester.getTopLeft(find.text('更多播放设置')).dx, tester.getTopLeft(find.text('镜像翻转')).dx);
    Finder chevron(String key) =>
        find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(PanelGlyph)).last;
    expect(tester.getCenter(chevron('more-play-settings')).dx, tester.getCenter(chevron('more-danmaku-settings')).dx);
  });
}

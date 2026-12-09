import 'dart:io';

import 'package:bilifast/player_ui/panels/episodes_panel.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/intro/collection_row.dart' show PlayingBars;
import 'package:bilifast/video/queue/play_queue.dart';
import 'package:bilifast/video/queue/queue_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_player_session.dart';
import '../../support/look_alike.dart';
import '../../support/stand_in_fonts.dart';
import '../mixed_lines.dart' show appTheme;

// Its own file: the stand-ins replace Roboto and the Cupertino families for every later test in the isolate.

/// 296's folder, its rows as long and in the same scripts as theirs, the second playing.
PlayQueue _folder() => PlayQueue(
  kind: QueueKind.folder,
  title: 'Test',
  creator: 'KaiC5504',
  total: 3,
  items: const [
    QueueItem(
      bvid: 'BV1',
      title: '【明日方舟】本刀客塔垂直入坑！',
      ownerName: '泰拉大陆情报员',
      duration: 42,
      views: 142000,
      danmaku: 49,
      progress: 5,
    ),
    QueueItem(
      bvid: 'BV2',
      title: '为什么是最后一期？影视飓风1800万粉丝Q&A！',
      ownerName: '影视飓风',
      duration: 1140,
      views: 8334000,
      danmaku: 108000,
      progress: 172,
    ),
    QueueItem(
      bvid: 'BV3',
      title: 'Smoggy看球球近90°甩枪爆头当场吓哭：有我24年的风范了！',
      ownerName: '火播君',
      duration: 77,
      views: 47000,
      danmaku: 44,
      progress: 3,
    ),
  ],
  playing: 'BV2',
);

/// The sheet, its bar and landscape's 选集 as an iPhone 17 Pro Max draws them, under the system font, against 296-298
/// (px / 3). With BILIFAST_SHOTS naming a folder outside the repo, the 3× shots are saved there for
/// tools/screen_diff.py.
void main() {
  setUp(() {
    PlayingBars.debugHoldStill = true;
    addTearDown(() => PlayingBars.debugHoldStill = false);
  });

  const top = 62 + 440 * 9 / 16;

  Future<void> fonts(WidgetTester tester) async {
    final saved = BiliFonts.family;
    addTearDown(() => BiliFonts.family = saved);
    BiliFonts.family = BiliFonts.system;
    await tester.runAsync(loadSystemFontStandIns);
  }

  // Asset pictures decode off the test's clock, so without this the shot misses the UP badge, 👍 and the order glyph.
  Future<void> shoot(WidgetTester tester, String name) async {
    final shots = Platform.environment['BILIFAST_SHOTS'];
    if (shots == null) return;
    final context = tester.element(find.byKey(const ValueKey('shot')));
    await tester.runAsync(() async {
      for (final image in tester.widgetList<Image>(find.byType(Image))) {
        await precacheImage(image.image, context);
      }
    });
    await tester.pump();
    await saveShot(tester, find.byKey(const ValueKey('shot')), '$shots/$name.png');
  }

  Future<QueueSheetController> sheet(WidgetTester tester, PlayQueue queue, {bool folded = false}) async {
    await fonts(tester);
    showAsPhone(tester);
    final controller = QueueSheetController();
    addTearDown(controller.dispose);
    if (folded) controller.fold();
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        home: RepaintBoundary(
          key: const ValueKey('shot'),
          child: Material(
            color: BiliColors.card,
            child: Stack(
              children: [
                const Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  height: top,
                  child: ColoredBox(color: Colors.black),
                ),
                Positioned.fill(
                  child: QueueSheetLayer(queue: queue, controller: controller, top: top, onPlay: (_) {}),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return controller;
  }

  testWidgets('296: the folder\'s sheet', (tester) async {
    await sheet(tester, _folder());
    await shoot(tester, '296-queue-sheet-ours');
    final title = tester.getRect(find.byKey(const ValueKey('queue-sheet-title')));
    expect(title.left, BiliMetrics.gutter);
    expect(title.center.dy, closeTo(top + QueueTheme.titleCentre, 1));
    final first = tester.getRect(find.byKey(const ValueKey('queue-row-BV1')));
    expect(first.top, closeTo(top + 153, 0.5), reason: '296: the first cover 165 under the sheet\'s top');
    final second = tester.getRect(find.byKey(const ValueKey('queue-row-BV2')));
    expect(second.top - first.top, closeTo(301 / 3, 0.01));
  });

  testWidgets('297: the bar', (tester) async {
    await sheet(tester, _folder(), folded: true);
    await shoot(tester, '297-queue-bar-ours');
    expect(tester.getRect(find.byKey(const ValueKey('queue-bar'))), const Rect.fromLTRB(12, 874, 428, 922));
  });

  testWidgets('304: 稍后再看\'s header', (tester) async {
    final folder = _folder();
    await sheet(
      tester,
      PlayQueue(kind: QueueKind.watchLater, title: '稍后再看', total: 5, items: folder.items, playing: 'BV2'),
    );
    await shoot(tester, '304-queue-watch-later-ours');
    final first = tester.getRect(find.byKey(const ValueKey('queue-row-BV1')));
    expect(first.top, top + QueueTheme.watchLaterListTop);
  });

  testWidgets('298: landscape\'s 选集 in its strip', (tester) async {
    await fonts(tester);
    showAsPhone(tester, landscape: true);
    final session = FakePlayerSession()..queue = _folder();
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        home: RepaintBoundary(
          key: const ValueKey('shot'),
          child: Material(
            color: Colors.black,
            child: Align(
              alignment: Alignment.centerRight,
              child: SizedBox(
                width: QueueTheme.panelWidth * 956,
                child: ColoredBox(
                  color: QueueTheme.panelFill,
                  child: EpisodesPanel(session: session, close: () {}),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await shoot(tester, '298-queue-panel-ours');
    final first = tester.getRect(find.byKey(const ValueKey('queue-panel-row-BV1')));
    expect(first.top, QueueTheme.panelHeaderHeight);
  });
}

import 'package:bilifast/player_ui/panels/episodes_panel.dart';
import 'package:bilifast/player_ui/panels/panel_controller.dart' show PlayerPanel;
import 'package:bilifast/player_ui/panels/panel_layer.dart' show PanelFrame;
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/intro/collection_row.dart' show PlayingBars;
import 'package:bilifast/video/player_session.dart' show Episode;
import 'package:bilifast/video/queue/play_queue.dart';
import 'package:bilifast/video/queue/queue_row.dart' show QueueRow;
import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_player_session.dart';

QueueItem _item(int n) =>
    QueueItem(bvid: 'BV$n', title: '视频 $n', ownerName: 'UP $n', duration: 60, views: 1000 * n, danmaku: n);

/// Says it stalled after a page that added no row, as [PlayQueue.stalled] does.
class _StallingQueue extends PlayQueue {
  _StallingQueue({required int count, required QueueLoader loader})
    : super(
        kind: QueueKind.folder,
        title: 'Test',
        items: [for (var n = 1; n <= count; n++) _item(n)],
        playing: 'BV2',
        hasMore: true,
        loader: loader,
      );

  bool _stalled = false;

  @override
  bool get stalled => _stalled;

  @override
  Future<void> loadMore() async {
    final before = items.length;
    await super.loadMore();
    _stalled = hasMore && items.length == before;
    notifyListeners();
  }
}

/// Landscape's 选集 on a page with a queue (298), in a frame of its own height as 298's strip, and inside a panel's
/// scroll view.
void main() {
  setUp(() {
    PlayingBars.debugHoldStill = true;
    addTearDown(() => PlayingBars.debugHoldStill = false);
  });

  late FakePlayerSession session;
  late int closed;

  PlayQueue queue({int count = 3, bool hasMore = false, QueueLoader? loader}) => PlayQueue(
    kind: QueueKind.folder,
    title: 'Test',
    items: [for (var n = 1; n <= count; n++) _item(n)],
    playing: 'BV2',
    hasMore: hasMore,
    loader: loader,
  );

  Future<void> show(WidgetTester tester, PlayQueue? queue, {bool bounded = true, bool settle = true}) async {
    tester.view
      ..physicalSize = const Size(956, 440)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    session = FakePlayerSession()..queue = queue;
    closed = 0;
    final panel = EpisodesPanel(session: session, close: () => closed += 1);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          color: QueueTheme.panelFill,
          child: Align(
            alignment: Alignment.centerRight,
            child: SizedBox(
              width: QueueTheme.panelWidth * 956,
              child: bounded ? panel : SingleChildScrollView(child: panel),
            ),
          ),
        ),
      ),
    );
    // With more to come the end's spinner turns, and nothing settles.
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump(const Duration(seconds: 1));
    }
  }

  testWidgets('298: the header, the queue\'s rows in the night palette and 内容到底啦', (tester) async {
    await show(tester, queue());
    expect(find.text('选集'), findsOneWidget);
    for (var n = 1; n <= 3; n++) {
      expect(find.byKey(ValueKey('queue-panel-row-BV$n')), findsOneWidget);
    }
    expect(find.text('内容到底啦'), findsOneWidget);
    final playing = tester.widget<RichText>(find.textContaining('视频 2', findRichText: true));
    expect(playing.text.style?.color, QueueTheme.panelPlaying);
    final other = tester.widget<RichText>(find.textContaining('视频 1', findRichText: true));
    expect(other.text.style?.color, QueueTheme.panelText);
    expect(find.byType(PlayingBars), findsOneWidget);
    expect(find.text('1'), findsNothing, reason: 'no danmaku count');
    expect(find.byKey(const ValueKey('queue-row-more-BV1')), findsNothing, reason: 'no ⋮');
    final first = tester.getRect(find.byKey(const ValueKey('queue-panel-row-BV1')));
    expect(first.top, QueueTheme.panelHeaderHeight);
    expect(first.left, 956 - QueueTheme.panelWidth * 956);
  });

  testWidgets('a row\'s tap plays it and closes; the one playing only closes', (tester) async {
    await show(tester, queue());
    await tester.tap(find.byKey(const ValueKey('queue-panel-row-BV3')));
    expect(session.calls, ['playQueued BV3']);
    expect(closed, 1);
    await tester.tap(find.byKey(const ValueKey('queue-panel-row-BV2')));
    expect(session.calls, ['playQueued BV3']);
    expect(closed, 2);
  });

  testWidgets('in its own frame the rows scroll under the header and the end asks for more', (tester) async {
    final asked = <int>[];
    await show(
      tester,
      queue(
        count: 10,
        hasMore: true,
        loader: (page) async {
          asked.add(page);
          return (items: [_item(11)], hasMore: false);
        },
      ),
      settle: false,
    );
    expect(asked, isEmpty);
    await tester.drag(find.byKey(const ValueKey('queue-panel-row-BV3')), const Offset(0, -900));
    await tester.pump(const Duration(seconds: 1));
    expect(asked, [2]);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('选集')).top, lessThan(QueueTheme.panelHeaderHeight), reason: 'the header stays');
    await tester.drag(find.byKey(const ValueKey('queue-panel-row-BV8')), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('queue-panel-row-BV11')), findsOneWidget);
  });

  testWidgets('a long list builds only the rows in sight, and opens on the one playing', (tester) async {
    final long = PlayQueue(
      kind: QueueKind.folder,
      title: 'Test',
      items: [for (var n = 1; n <= 220; n++) _item(n)],
      playing: 'BV150',
    );
    await show(tester, long);
    expect(find.byType(QueueRow, skipOffstage: false).evaluate().length, lessThan(12));
    final playing = tester.getRect(find.byKey(const ValueKey('queue-panel-row-BV150')));
    expect(playing.top, greaterThanOrEqualTo(QueueTheme.panelHeaderHeight));
    expect(playing.bottom, lessThanOrEqualTo(440));
  });

  testWidgets('a failed page says so under the rows, and a tap asks for it once more', (tester) async {
    final asked = <int>[];
    var fail = true;
    await show(
      tester,
      queue(
        count: 2,
        hasMore: true,
        loader: (page) async {
          asked.add(page);
          if (fail) throw StateError('offline');
          return (items: [_item(3)], hasMore: false);
        },
      ),
    );
    expect(asked, [2], reason: 'a short list asks at once');
    expect(find.text('内容到底啦'), findsNothing);
    final retry = find.byKey(const ValueKey('queue-retry'));
    expect(retry, findsOneWidget);
    expect(find.text('加载失败，点击重试', findRichText: true), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(asked, [2], reason: 'nothing asks again by itself');

    fail = false;
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(asked, [2, 2]);
    expect(find.byKey(const ValueKey('queue-panel-row-BV3')), findsOneWidget);
    expect(find.text('内容到底啦'), findsOneWidget);
  });

  testWidgets('past a page that added nothing, only a scroll asks, once a gesture', (tester) async {
    final asked = <int>[];
    final stalling = _StallingQueue(
      count: 10,
      loader: (page) async {
        asked.add(page);
        return (items: const <QueueItem>[], hasMore: true);
      },
    );
    await show(tester, stalling, settle: false);
    expect(asked, isEmpty);
    await tester.drag(find.byKey(const ValueKey('queue-panel-list')), const Offset(0, -900));
    await tester.pump(const Duration(seconds: 1));
    expect(asked, [2]);
    expect(stalling.stalled, isTrue);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(asked, [2], reason: 'the empty page asks nothing on');

    final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('queue-panel-list'))));
    for (var i = 0; i < 6; i++) {
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await gesture.up();
    await tester.pump(const Duration(seconds: 1));
    expect(asked, [2, 3], reason: 'one page for the scroll');
  });

  testWidgets('倒序 over 300 videos: the one playing stays put as pages land above it, one run of ten pages a second '
      'apart, then a scroll asks the next', (tester) async {
    final start = tester.binding.clock.now();
    final asked = <(int, Duration)>[];
    final reversed = PlayQueue(
      kind: QueueKind.folder,
      title: 'Test',
      total: 300,
      items: [for (var n = 1; n <= 20; n++) _item(n)],
      playing: 'BV1',
      hasMore: true,
      loader: (page) async {
        asked.add((page, tester.binding.clock.now().difference(start)));
        return (items: [for (var n = 20 * (page - 1) + 1; n <= 20 * page; n++) _item(n)], hasMore: page < 15);
      },
    )..setOrder(QueueOrder.reverse);
    await show(tester, reversed, settle: false);
    final row = find.byKey(const ValueKey('queue-panel-row-BV1'));
    final first = tester.getRect(row);
    expect(first.bottom, lessThanOrEqualTo(440));
    Future<void> wait(Duration time) async {
      for (var spent = Duration.zero; spent < time; spent += const Duration(milliseconds: 50)) {
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.getRect(row).top, closeTo(first.top, 0.01), reason: 'at ${asked.length} pages');
      }
    }

    await wait(const Duration(seconds: 30));
    List<int> pages() => [for (final (page, _) in asked) page];
    expect(pages(), [for (var page = 2; page <= 11; page++) page]);
    for (var i = 1; i < asked.length; i++) {
      expect(asked[i].$2 - asked[i - 1].$2, greaterThanOrEqualTo(PlayQueue.pageGap));
    }
    expect(find.byKey(const ValueKey('queue-load-more')), findsOneWidget);
    expect(find.byType(CupertinoActivityIndicator), findsNothing);

    await tester.drag(find.byKey(const ValueKey('queue-panel-list')), const Offset(0, -100));
    for (var i = 0; i < 100; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(pages(), [for (var page = 2; page <= 15; page++) page]);
  });

  testWidgets('the iPad keeps a multi-part video\'s parts in its full screen\'s 选集', (tester) async {
    tester.view
      ..physicalSize = const Size(1194, 834)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    session = FakePlayerSession()
      ..queue = queue()
      ..episodes = const [
        Episode(bvid: 'BV9', cid: 1, title: 'P1 开场', current: true),
        Episode(bvid: 'BV9', cid: 2, title: 'P2 正片', current: false),
      ];
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: SingleChildScrollView(
            child: EpisodesPanel(session: session, close: () {}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('P2 正片'), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-panel-row-BV1')), findsNothing);
  });

  test('298\'s frame: with a queue the phone\'s 选集 is an opaque strip scrolling itself; without one, or on the iPad, '
      'as before', () {
    final strip = PanelFrame.of(PlayerPanel.episodes, queue: true);
    expect(strip.width, QueueTheme.panelWidth);
    expect(strip.shade, QueueTheme.panelFill);
    expect(strip.ownScroll, isTrue);
    expect(strip.edge, isTrue);
    expect(strip.lead, 0);
    expect(PanelFrame.of(PlayerPanel.episodes), isNot(strip));
    expect(PanelFrame.of(PlayerPanel.episodes).width, BiliMetrics.panelWidth);
    expect(PanelFrame.of(PlayerPanel.episodes, pad: true, queue: true), PanelFrame.of(PlayerPanel.episodes, pad: true));
  });

  testWidgets('without a queue it lists the parts as before', (tester) async {
    await show(tester, null);
    session
      ..episodes = const [
        Episode(bvid: 'BV9', cid: 1, title: 'P1 开场', current: true),
        Episode(bvid: 'BV9', cid: 2, title: 'P2 正片', current: false),
      ]
      ..changed();
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: SingleChildScrollView(
            child: EpisodesPanel(session: session, close: () {}),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('P2 正片'), findsOneWidget);
    expect(find.text('内容到底啦'), findsNothing);
    expect(find.byKey(const ValueKey('queue-panel-row-BV1')), findsNothing);
  });
}

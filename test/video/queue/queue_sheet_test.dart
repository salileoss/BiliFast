import 'dart:async';
import 'dart:math';

import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/intro/collection_row.dart' show PlayingBars;
import 'package:bilifast/video/queue/play_queue.dart';
import 'package:bilifast/video/queue/queue_sheet.dart';
import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderObject, RenderParagraph;
import 'package:flutter_test/flutter_test.dart';

/// The player's bottom on an iPhone 17 Pro Max: the status bar's 62 and a 16:9 box 440 wide.
const _top = 62 + 440 * 9 / 16;

QueueItem item(int n, {int? progress, int duration = 100}) => QueueItem(
  bvid: 'BV$n',
  title: '视频 $n 的标题',
  ownerName: 'UP $n',
  duration: duration,
  views: 1000 * n,
  danmaku: n,
  progress: progress,
);

PlayQueue folder({int count = 3, String? playing = 'BV2', QueueLoader? loader, bool hasMore = false, int? total}) =>
    PlayQueue(
      kind: QueueKind.folder,
      title: 'Test',
      creator: 'KaiC5504',
      total: total ?? count,
      items: [for (var n = 1; n <= count; n++) item(n)],
      playing: playing,
      loader: loader,
      hasMore: hasMore,
      random: Random(1),
    );

/// A laid-out paragraph's baseline, read outside a layout.
double _baseline(RenderParagraph paragraph) {
  RenderObject.debugCheckingIntrinsics = true;
  try {
    return paragraph.getDistanceToBaseline(TextBaseline.alphabetic)!;
  } finally {
    RenderObject.debugCheckingIntrinsics = false;
  }
}

/// Says it stalled after a page that added no row, as [PlayQueue.stalled] does.
class _StallingQueue extends PlayQueue {
  _StallingQueue({required int count, required QueueLoader loader})
    : super(
        kind: QueueKind.folder,
        title: 'Test',
        total: 40,
        items: [for (var n = 1; n <= count; n++) item(n)],
        playing: 'BV1',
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

void main() {
  setUp(() {
    PlayingBars.debugHoldStill = true;
    addTearDown(() => PlayingBars.debugHoldStill = false);
  });

  late List<QueueItem> played;

  Future<QueueSheetController> show(
    WidgetTester tester,
    PlayQueue queue, {
    QueueSheetController? controller,
    bool settle = true,
  }) async {
    tester.view
      ..physicalSize = const Size(440, 956)
      ..devicePixelRatio = 1
      ..padding = const FakeViewPadding(top: 62, bottom: 34)
      ..viewPadding = const FakeViewPadding(top: 62, bottom: 34);
    addTearDown(tester.view.reset);
    played = [];
    final sheet = controller ?? QueueSheetController();
    addTearDown(sheet.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: Stack(
            children: [
              const Positioned(
                left: 0,
                right: 0,
                top: 0,
                height: _top,
                child: ColoredBox(color: Colors.black),
              ),
              Positioned.fill(
                child: QueueSheetLayer(queue: queue, controller: sheet, top: _top, onPlay: played.add),
              ),
            ],
          ),
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump(QueueTheme.unfold);
      await tester.pump();
    }
    return sheet;
  }

  double sheetTop(WidgetTester tester) => tester.getTopLeft(find.byKey(const ValueKey('queue-sheet'))).dy;
  bool sheetShown(WidgetTester tester) =>
      find.byKey(const ValueKey('queue-sheet-title')).hitTestable().evaluate().isNotEmpty;
  bool barShown(WidgetTester tester) => find.byKey(const ValueKey('queue-bar')).hitTestable().evaluate().isNotEmpty;

  testWidgets('296: the sheet rises to the player\'s bottom with the folder, its count, 创建者, 选集 and the rows', (
    tester,
  ) async {
    final queue = folder();
    await show(tester, queue);
    expect(sheetTop(tester), _top);
    expect(find.text('Test'), findsOneWidget);
    expect(find.text('3个视频'), findsOneWidget);
    expect(find.text('创建者：KaiC5504'), findsOneWidget);
    expect(find.text('选集'), findsOneWidget);
    expect(find.text('正序'), findsOneWidget);
    for (var n = 1; n <= 3; n++) {
      expect(find.textContaining('视频 $n 的标题', findRichText: true), findsOneWidget);
      expect(find.text('UP $n'), findsOneWidget);
    }
    expect(find.text('内容到底啦'), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-sheet-dim')), findsOneWidget);
    expect(barShown(tester), isFalse);
  });

  testWidgets('the row playing is pink after the moving bars; the others aren\'t', (tester) async {
    final queue = folder();
    await show(tester, queue);
    Finder bars(String bvid) =>
        find.descendant(of: find.byKey(ValueKey('queue-row-$bvid')), matching: find.byType(PlayingBars));
    expect(bars('BV2'), findsOneWidget);
    expect(bars('BV1'), findsNothing);
    final title = tester.widget<RichText>(find.textContaining('视频 2 的标题', findRichText: true));
    expect(title.text.style?.color, QueueTheme.playing);
    final other = tester.widget<RichText>(find.textContaining('视频 1 的标题', findRichText: true));
    expect(other.text.style?.color, BiliColors.text);

    queue.setPlaying('BV3');
    await tester.pump();
    expect(bars('BV3'), findsOneWidget);
    expect(bars('BV2'), findsNothing);
  });

  testWidgets('a row\'s tap plays it and the sheet stays; the one playing does nothing', (tester) async {
    await show(tester, folder());
    await tester.tap(find.byKey(const ValueKey('queue-row-BV3')));
    await tester.pumpAndSettle();
    expect([for (final item in played) item.bvid], ['BV3']);
    expect(sheetTop(tester), _top);

    await tester.tap(find.byKey(const ValueKey('queue-row-BV2')));
    await tester.pumpAndSettle();
    expect(played, hasLength(1));
  });

  testWidgets('⌄ folds it into the bar, the page under free; the bar\'s tap opens it again', (tester) async {
    final controller = await show(tester, folder());
    await tester.tap(find.byKey(const ValueKey('queue-sheet-fold')));
    await tester.pump();
    await tester.pump(QueueTheme.fold ~/ 2);
    expect(sheetTop(tester), greaterThan(_top), reason: 'sliding down');
    await tester.pumpAndSettle();
    expect(controller.isOpen, isFalse);
    expect(sheetShown(tester), isFalse);
    expect(barShown(tester), isTrue);
    final bar = tester.getRect(find.byKey(const ValueKey('queue-bar')));
    expect(bar, const Rect.fromLTRB(12, 956 - 34 - 48, 428, 956 - 34));
    expect(find.byKey(const ValueKey('queue-sheet-dim')), findsNothing);
    expect(find.textContaining('3个视频', findRichText: true), findsOneWidget, reason: 'the bar\'s count');

    await tester.tap(find.byKey(const ValueKey('queue-bar')));
    await tester.pumpAndSettle();
    expect(controller.isOpen, isTrue);
    expect(sheetTop(tester), _top);
    expect(sheetShown(tester), isTrue);
  });

  testWidgets('back folds the sheet while it is up, and leaves the bar alone', (tester) async {
    final controller = await show(tester, folder());
    expect(controller.back(), isTrue);
    await tester.pumpAndSettle();
    expect(barShown(tester), isTrue);
    expect(controller.back(), isFalse);
    await tester.pumpAndSettle();
    expect(barShown(tester), isTrue);
  });

  testWidgets('a folded sheet stays folded when the layer comes back', (tester) async {
    final controller = QueueSheetController()..fold();
    await show(tester, folder(), controller: controller);
    expect(barShown(tester), isTrue);
    expect(sheetShown(tester), isFalse);
  });

  testWidgets('a pull down from anywhere on it brings the whole sheet down', (tester) async {
    final controller = await show(tester, folder());
    // From a row, the list at its top.
    final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('queue-row-BV1'))));
    for (var i = 0; i < 10; i++) {
      await gesture.moveBy(const Offset(0, 35));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(sheetTop(tester), greaterThan(_top + 300), reason: 'the sheet follows the finger');
    await gesture.up();
    await tester.pumpAndSettle();
    expect(controller.isOpen, isFalse);
    expect(barShown(tester), isTrue);

    controller.open();
    await tester.pumpAndSettle();
    // From the title row.
    await tester.drag(find.text('Test'), const Offset(0, 400));
    await tester.pumpAndSettle();
    expect(controller.isOpen, isFalse);
  });

  testWidgets('a short pull flung down folds it', (tester) async {
    final controller = await show(tester, folder());
    await tester.fling(find.byKey(const ValueKey('queue-row-BV1')), const Offset(0, 120), 1500);
    await tester.pumpAndSettle();
    expect(controller.isOpen, isFalse);
  });

  testWidgets('a short pull springs back up', (tester) async {
    final controller = await show(tester, folder());
    final gesture = await tester.startGesture(tester.getCenter(find.text('Test')));
    await gesture.moveBy(const Offset(0, 20));
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump(const Duration(milliseconds: 500));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(controller.isOpen, isTrue);
    expect(sheetTop(tester), _top);
  });

  testWidgets('over a list scrolled down, a pull scrolls it first, the sheet staying', (tester) async {
    final controller = await show(tester, folder(count: 12));
    final list = find.byKey(const ValueKey('queue-sheet-list'));
    await tester.drag(list, const Offset(0, -400));
    await tester.pumpAndSettle();
    final scrolled = tester
        .state<ScrollableState>(find.descendant(of: list, matching: find.byType(Scrollable)))
        .position;
    expect(scrolled.pixels, greaterThan(300));
    expect(
      find.byKey(const ValueKey('queue-sheet-info')).hitTestable(),
      findsNothing,
      reason: 'the count scrolled away',
    );
    expect(find.text('选集').hitTestable(), findsOneWidget, reason: '选集 stays');

    await tester.timedDrag(list, const Offset(0, 120), const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(controller.isOpen, isTrue);
    expect(sheetTop(tester), _top);
    expect(scrolled.pixels, lessThan(300));
    expect(
      find.byKey(const ValueKey('queue-sheet-info')).hitTestable(),
      findsOneWidget,
      reason: 'a scroll down floats the count back',
    );
  });

  testWidgets('a drag begun down the list stops at its top and folds nothing, however fast', (tester) async {
    final controller = await show(tester, folder(count: 12));
    final list = find.byKey(const ValueKey('queue-sheet-list'));
    final scrolled = tester
        .state<ScrollableState>(find.descendant(of: list, matching: find.byType(Scrollable)))
        .position;
    scrolled.jumpTo(150);
    await tester.pump();
    await tester.timedDrag(list, const Offset(0, 450), const Duration(milliseconds: 150));
    await tester.pumpAndSettle();
    expect(scrolled.pixels, 0);
    expect(controller.isOpen, isTrue);
    expect(sheetTop(tester), _top);
  });

  testWidgets('the order control turns 正序, 倒序, 随机 and back', (tester) async {
    final queue = folder(count: 3);
    await show(tester, queue);
    final order = find.byKey(const ValueKey('queue-sheet-order'));
    await tester.tap(order);
    await tester.pumpAndSettle();
    expect(queue.order, QueueOrder.reverse);
    expect(find.text('倒序'), findsOneWidget);
    double rowTop(String bvid) => tester.getTopLeft(find.byKey(ValueKey('queue-row-$bvid'))).dy;
    expect(rowTop('BV3'), lessThan(rowTop('BV1')));

    await tester.tap(order);
    await tester.pumpAndSettle();
    expect(queue.order, QueueOrder.shuffle);
    expect(find.text('随机'), findsOneWidget);
    expect(find.byKey(const ValueKey('queue-order-shuffle')), findsOneWidget);

    await tester.tap(order);
    await tester.pumpAndSettle();
    expect(queue.order, QueueOrder.forward);
    expect(find.text('正序'), findsOneWidget);
  });

  testWidgets('near the end it asks for the next page once, then shows the end', (tester) async {
    final asked = <int>[];
    final page = Completer<QueuePage>();
    final queue = folder(
      count: 12,
      total: 14,
      hasMore: true,
      loader: (n) {
        asked.add(n);
        return page.future;
      },
    );
    // The spinner at the end turns while more may come: nothing settles.
    await show(tester, queue, settle: false);
    expect(asked, isEmpty, reason: 'a long first page waits for the scroll');
    expect(find.text('内容到底啦'), findsNothing);

    await tester.drag(find.byKey(const ValueKey('queue-sheet-list')), const Offset(0, -700));
    await tester.pump();
    expect(asked, [2]);
    await tester.drag(find.byKey(const ValueKey('queue-sheet-list')), const Offset(0, -100));
    await tester.pump();
    expect(asked, [2], reason: 'one page at a time');

    page.complete((items: [item(13), item(14)], hasMore: false));
    await tester.pump();
    await tester.pumpAndSettle();
    await tester.drag(find.byKey(const ValueKey('queue-sheet-list')), const Offset(0, -1000));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('queue-row-BV14')), findsOneWidget);
    expect(find.text('内容到底啦'), findsOneWidget);
  });

  testWidgets('a short first page with more behind it asks at once', (tester) async {
    final asked = <int>[];
    await show(
      tester,
      folder(
        count: 2,
        total: 4,
        hasMore: true,
        loader: (n) async {
          asked.add(n);
          return (items: [item(3), item(4)], hasMore: false);
        },
      ),
    );
    expect(asked, [2]);
    expect(find.byKey(const ValueKey('queue-row-BV4')), findsOneWidget);
  });

  testWidgets('a long list opens on the row playing', (tester) async {
    await show(tester, folder(count: 20, playing: 'BV15'));
    final row = tester.getRect(find.byKey(const ValueKey('queue-row-BV15')));
    expect(row.top, greaterThanOrEqualTo(_top + QueueTheme.titleRowHeight));
    expect(row.bottom, lessThanOrEqualTo(956));
  });

  testWidgets('👍 and ⋮ say 暂未开放', (tester) async {
    await show(tester, folder());
    Future<void> toastGone() async {
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.pumpAndSettle();
      expect(find.text('暂未开放'), findsNothing);
    }

    await tester.tap(find.byKey(const ValueKey('queue-sheet-like')));
    await tester.pump();
    expect(find.text('暂未开放'), findsOneWidget);
    await toastGone();
    await tester.tap(find.byKey(const ValueKey('queue-row-more-BV1')));
    await tester.pump();
    expect(find.text('暂未开放'), findsOneWidget);
    expect(played, isEmpty, reason: '⋮ isn\'t the row');
    await toastGone();
  });

  testWidgets('304: 稍后再看 has its count and the order on the title row, and no 选集', (tester) async {
    final queue = PlayQueue(
      kind: QueueKind.watchLater,
      title: '稍后再看',
      total: 5,
      items: [for (var n = 1; n <= 5; n++) item(n)],
      playing: 'BV1',
    );
    await show(tester, queue);
    expect(find.text('稍后再看'), findsOneWidget);
    expect(find.text('(5个视频)'), findsOneWidget);
    expect(find.text('选集'), findsNothing);
    expect(find.textContaining('创建者'), findsNothing);
    final order = tester.getRect(find.byKey(const ValueKey('queue-sheet-order')));
    final title = tester.getRect(find.byKey(const ValueKey('queue-sheet-title')));
    expect(order.center.dy, closeTo(title.center.dy, 1));
    final first = tester.getRect(find.byKey(const ValueKey('queue-row-BV1')));
    expect(first.top, _top + QueueTheme.watchLaterListTop);
  });

  testWidgets('a watched part draws its line along the cover\'s bottom', (tester) async {
    final queue = PlayQueue(
      kind: QueueKind.watchLater,
      title: '稍后再看',
      items: [item(1, progress: 50), item(2), item(3, progress: -1)],
      playing: 'BV2',
    );
    await show(tester, queue);
    Finder line(String bvid) => find.descendant(
      of: find.byKey(ValueKey('queue-row-$bvid')),
      matching: find.byKey(const ValueKey('queue-row-progress')),
    );
    expect(line('BV1'), findsOneWidget);
    expect(line('BV2'), findsNothing);
    final half = tester.widget<FractionallySizedBox>(
      find.descendant(of: line('BV1'), matching: find.byType(FractionallySizedBox)),
    );
    expect(half.widthFactor, 0.5);
    final whole = tester.widget<FractionallySizedBox>(
      find.descendant(of: line('BV3'), matching: find.byType(FractionallySizedBox)),
    );
    expect(whole.widthFactor, 1);
  });

  testWidgets('a long drag up from the bar ends open or folded, never between, and ⌄ works after', (tester) async {
    final controller = QueueSheetController()..fold();
    await show(tester, folder(), controller: controller);
    expect(barShown(tester), isTrue);
    final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('queue-bar'))));
    for (var i = 0; i < 12; i++) {
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(sheetTop(tester), lessThan(956 - 34 - 48 - 300), reason: 'the sheet follows the finger past the hand-over');
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(controller.isOpen, isTrue);
    expect(sheetTop(tester), _top);
    expect(sheetShown(tester), isTrue);

    await tester.tap(find.byKey(const ValueKey('queue-sheet-fold')));
    await tester.pumpAndSettle();
    expect(controller.isOpen, isFalse);
    expect(barShown(tester), isTrue);
  });

  testWidgets('the page rebuilding the layer as the player moves leaves the rows alone', (tester) async {
    final queue = folder(count: 5);
    final sheet = QueueSheetController();
    addTearDown(sheet.dispose);
    tester.view
      ..physicalSize = const Size(440, 956)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Widget page(double top) => MaterialApp(
      home: Material(
        child: QueueSheetLayer(queue: queue, controller: sheet, top: top, onPlay: (_) {}),
      ),
    );
    await tester.pumpWidget(page(_top));
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('queue-row-BV1'));
    final before = tester.widget(row);
    for (var i = 1; i <= 10; i++) {
      await tester.pumpWidget(page(_top - 8.0 * i));
      expect(identical(tester.widget(row), before), isTrue, reason: 'frame $i built the rows again');
    }
    queue.setPlaying('BV1');
    await tester.pump();
    expect(identical(tester.widget(row), before), isFalse, reason: 'the queue\'s change does');
  });

  testWidgets('倒序\'s pages landing above the one playing leave it where it is', (tester) async {
    final queue = folder(
      count: 12,
      total: 36,
      playing: 'BV1',
      hasMore: true,
      loader: (page) async =>
          (items: [for (var n = 12 * (page - 1) + 1; n <= 12 * page; n++) item(n)], hasMore: page < 3),
    );
    await show(tester, queue, settle: false);
    await tester.tap(find.byKey(const ValueKey('queue-sheet-order')));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    final row = find.byKey(const ValueKey('queue-row-BV1'));
    expect(queue.items.length, 24, reason: 'the second page is in');
    final first = tester.getRect(row);
    expect(first.top, greaterThanOrEqualTo(_top + QueueTheme.titleRowHeight));
    expect(first.bottom, lessThanOrEqualTo(956));
    await tester.pump(PlayQueue.pageGap);
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(queue.items.length, 36, reason: 'the third');
    expect(tester.getRect(row), first);
  });

  testWidgets('a row picked elsewhere is brought into sight', (tester) async {
    final queue = folder(count: 20, playing: 'BV1');
    await show(tester, queue);
    expect(find.byKey(const ValueKey('queue-row-BV18')).hitTestable(), findsNothing);
    queue.setPlaying('BV18');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('queue-row-BV18')).hitTestable(), findsOneWidget);
  });

  testWidgets('back to an order with the one playing near the top, the list is at its top again', (tester) async {
    final queue = folder(count: 8, playing: 'BV2');
    await show(tester, queue);
    final list = find.byKey(const ValueKey('queue-sheet-list'));
    final position = tester
        .state<ScrollableState>(find.descendant(of: list, matching: find.byType(Scrollable)))
        .position;
    final order = find.byKey(const ValueKey('queue-sheet-order'));
    await tester.tap(order);
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(0), reason: '倒序 puts BV2 near the end');
    await tester.tap(order);
    await tester.pumpAndSettle();
    expect(queue.order, QueueOrder.shuffle);
    expect(position.pixels, 0, reason: '随机 starts from the one playing');
    await tester.tap(order);
    await tester.pumpAndSettle();
    expect(queue.order, QueueOrder.forward);
    expect(position.pixels, 0);
    expect(find.byKey(const ValueKey('queue-sheet-info')).hitTestable(), findsOneWidget);
  });

  testWidgets('pages that add nothing are never asked back to back: one ask, then one a scroll', (tester) async {
    final asked = <int>[];
    final queue = _StallingQueue(
      count: 2,
      loader: (page) async {
        asked.add(page);
        return (items: const <QueueItem>[], hasMore: true);
      },
    );
    await show(tester, queue, settle: false);
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(asked, [2], reason: 'a short list asks once, then waits');
    expect(queue.stalled, isTrue);

    final gesture = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('queue-row-BV1'))));
    for (var i = 0; i < 6; i++) {
      await gesture.moveBy(const Offset(0, -20));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await gesture.up();
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(asked, [2, 3], reason: 'the scroll asks one more');
    expect(find.byKey(const ValueKey('queue-load-more')), findsOneWidget, reason: 'no spinner while nothing is asked');
    expect(find.byType(CupertinoActivityIndicator), findsNothing);

    await tester.pump(PlayQueue.pageGap);
    await tester.tap(find.byKey(const ValueKey('queue-load-more')));
    await tester.pump();
    expect(asked, [2, 3, 4], reason: '加载更多 asks once a tap');
    await tester.pump(PlayQueue.pageGap);
  });

  group('never two pages within a second', () {
    /// A folder of [pages] pages of [size], BV1 playing, page 1 loaded; [asked] keeps each page with when it was asked.
    ({PlayQueue queue, List<(int, Duration)> asked}) timed(
      WidgetTester tester, {
      required int pages,
      required int size,
    }) {
      final start = tester.binding.clock.now();
      final asked = <(int, Duration)>[];
      final queue = folder(
        count: size,
        total: pages * size,
        playing: 'BV1',
        hasMore: true,
        loader: (page) async {
          asked.add((page, tester.binding.clock.now().difference(start)));
          return (items: [for (var n = (page - 1) * size + 1; n <= page * size; n++) item(n)], hasMore: page < pages);
        },
      );
      return (queue: queue, asked: asked);
    }

    void expectApart(List<(int, Duration)> asked) {
      for (var i = 1; i < asked.length; i++) {
        expect(asked[i].$2 - asked[i - 1].$2, greaterThanOrEqualTo(PlayQueue.pageGap), reason: 'page ${asked[i].$1}');
      }
    }

    Future<void> wait(WidgetTester tester, Duration time) async {
      for (var spent = Duration.zero; spent < time; spent += const Duration(milliseconds: 50)) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets('倒序 over 300 videos, the one playing held at the end, asks one run of ten pages, then waits for a '
        'scroll', (tester) async {
      final (:queue, :asked) = timed(tester, pages: 15, size: 20);
      await show(tester, queue, settle: false);
      expect(asked, isEmpty);
      await tester.tap(find.byKey(const ValueKey('queue-sheet-order')));
      await wait(tester, const Duration(seconds: 30));
      expect([for (final (page, _) in asked) page], [for (var page = 2; page <= 11; page++) page]);
      expectApart(asked);
      expect(queue.loading, isFalse);
      expect(queue.hasMore, isTrue);
      expect(find.byKey(const ValueKey('queue-load-more')), findsOneWidget);

      final list = find.byKey(const ValueKey('queue-sheet-list'));
      await tester.drag(list, const Offset(0, -200));
      await wait(tester, const Duration(seconds: 10));
      expect([for (final (page, _) in asked) page], [for (var page = 2; page <= 15; page++) page]);
      expectApart(asked);
      expect(queue.hasMore, isFalse);
    });

    testWidgets('正序 pages that each add a row are asked a second apart', (tester) async {
      final (:queue, :asked) = timed(tester, pages: 6, size: 1);
      await show(tester, queue, settle: false);
      await wait(tester, const Duration(seconds: 8));
      expect([for (final (page, _) in asked) page], [2, 3, 4, 5, 6]);
      expectApart(asked);
      expect(queue.hasMore, isFalse);
    });
  });

  testWidgets('a failed page says so in place of 内容到底啦; a tap asks for it once more', (tester) async {
    final asked = <int>[];
    var fail = true;
    final queue = folder(
      count: 2,
      total: 3,
      hasMore: true,
      loader: (page) async {
        asked.add(page);
        if (fail) throw StateError('offline');
        return (items: [item(3)], hasMore: false);
      },
    );
    await show(tester, queue);
    expect(asked, [2]);
    expect(queue.failed, isTrue);
    expect(find.text('内容到底啦'), findsNothing);
    expect(find.text('加载失败，点击重试', findRichText: true), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(asked, [2], reason: 'nothing asks again by itself');

    fail = false;
    await tester.tap(find.byKey(const ValueKey('queue-retry')));
    await tester.pumpAndSettle();
    expect(asked, [2, 2]);
    expect(find.byKey(const ValueKey('queue-row-BV3')), findsOneWidget);
    expect(find.text('内容到底啦'), findsOneWidget);
  });

  testWidgets('304: 倒序 turns the order glyph\'s arrow up; 稍后再看\'s name is 16 pt medium', (tester) async {
    final queue = PlayQueue(
      kind: QueueKind.watchLater,
      title: '稍后再看',
      total: 3,
      items: [for (var n = 1; n <= 3; n++) item(n)],
      playing: 'BV1',
    );
    await show(tester, queue);
    expect(find.byKey(const ValueKey('queue-order-forward')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('queue-sheet-order')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('queue-order-reverse')), findsOneWidget);
    final title = tester.widget<Text>(find.byKey(const ValueKey('queue-sheet-title')));
    expect(title.style?.fontSize, QueueTheme.watchLaterTitleText);
    expect(title.style?.fontWeight, FontWeight.w500);
  });

  testWidgets('a folder\'s name stays 17 pt regular', (tester) async {
    await show(tester, folder());
    final title = tester.widget<Text>(find.byKey(const ValueKey('queue-sheet-title')));
    expect(title.style?.fontSize, QueueTheme.titleText);
    expect(title.style?.fontWeight, isNull);
  });

  testWidgets('296: the playing bars stand on one bottom, 2 above the title\'s baseline', (tester) async {
    await show(tester, folder());
    final bars = tester.getRect(
      find.descendant(of: find.byKey(const ValueKey('queue-row-BV2')), matching: find.byType(PlayingBars)),
    );
    expect(bars.width, closeTo(2 * QueueTheme.barPitch + QueueTheme.barWidth, 0.01));
    expect(bars.height, closeTo(QueueTheme.barsHeight, 0.01));
    final title = find.textContaining('视频 2 的标题', findRichText: true);
    final paragraph = tester.renderObject<RenderParagraph>(title);
    final baseline = tester.getTopLeft(title).dy + _baseline(paragraph);
    expect(bars.bottom, closeTo(baseline - QueueTheme.barsLift, 0.25));
    expect(bars.left - tester.getTopLeft(title).dx, closeTo(QueueTheme.barsLead, 0.25));
  });

  testWidgets('Reduce Motion folds and opens at once', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final controller = await show(tester, folder());
    expect(sheetTop(tester), _top);
    controller.fold();
    await tester.pump();
    expect(barShown(tester), isTrue);
  });
}

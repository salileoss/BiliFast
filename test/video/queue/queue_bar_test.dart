import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/intro/collection_row.dart' show PlayingBars;
import 'package:bilifast/video/queue/play_queue.dart';
import 'package:bilifast/video/queue/queue_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderObject, RenderParagraph;
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() {
    PlayingBars.debugHoldStill = true;
    addTearDown(() => PlayingBars.debugHoldStill = false);
  });

  late List<String> calls;

  Future<void> show(WidgetTester tester, PlayQueue queue) async {
    calls = [];
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: 416,
              height: QueueTheme.barHeight,
              child: QueueBar(
                queue: queue,
                onOpen: () => calls.add('open'),
                onDragStart: () => calls.add('start'),
                onDrag: (delta) => calls.add('drag'),
                onDragEnd: (velocity) => calls.add('end ${velocity < 0 ? 'up' : 'down'}'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  PlayQueue queue({String? playing = 'BV1'}) => PlayQueue(
    kind: QueueKind.folder,
    title: 'Test',
    total: 3,
    items: const [QueueItem(bvid: 'BV1', title: 'a')],
    playing: playing,
  );

  testWidgets('297: the name, the moving bars, the count and ⌃', (tester) async {
    await show(tester, queue());
    expect(find.text('Test'), findsOneWidget);
    final count = find.textContaining('3个视频', findRichText: true);
    expect(count, findsOneWidget);
    expect(find.byType(PlayingBars), findsOneWidget);
    expect(find.byType(QueueChevron), findsOneWidget);
    final bars = tester.getRect(find.byType(PlayingBars));
    expect(bars.width, closeTo(2 * QueueTheme.barBarsPitch + QueueTheme.barWidth, 0.01));
    expect(bars.height, closeTo(QueueTheme.barsHeight, 0.01));
    final text = tester.renderObject<RenderParagraph>(count);
    RenderObject.debugCheckingIntrinsics = true;
    final double baseline;
    try {
      baseline = tester.getTopLeft(count).dy + text.getDistanceToBaseline(TextBaseline.alphabetic)!;
    } finally {
      RenderObject.debugCheckingIntrinsics = false;
    }
    expect(bars.bottom, closeTo(baseline + QueueTheme.barBarsDrop, 0.25), reason: '297: standing 1 below the count');
    expect(text.size.width - bars.width, greaterThan(QueueTheme.barBarsGap), reason: 'the count after them');
  });

  testWidgets('no bars while none of its videos plays', (tester) async {
    await show(tester, queue(playing: null));
    expect(find.byType(PlayingBars), findsNothing);
  });

  testWidgets('no bars while the page plays a video outside the queue', (tester) async {
    final list = queue();
    await show(tester, list);
    expect(find.byType(PlayingBars), findsOneWidget);
    list.setPlaying('BV9');
    await tester.pump();
    expect(find.byType(PlayingBars), findsNothing);
    list.setPlaying('BV1');
    await tester.pump();
    expect(find.byType(PlayingBars), findsOneWidget);
  });

  testWidgets('a tap opens the sheet, a drag lifts it', (tester) async {
    await show(tester, queue());
    await tester.tap(find.byKey(const ValueKey('queue-bar')));
    expect(calls, ['open']);
    calls.clear();
    await tester.fling(find.byKey(const ValueKey('queue-bar')), const Offset(0, -100), 1000);
    expect(calls.first, 'start');
    expect(calls, contains('drag'));
    expect(calls.last, 'end up');
  });

  testWidgets('VoiceOver reads the queue and opens it', (tester) async {
    final handle = tester.ensureSemantics();
    await show(tester, queue());
    final node = tester.getSemantics(find.byKey(const ValueKey('queue-bar')));
    expect(node.label, 'Test 3个视频');
    tester.semantics.tap(find.semantics.byLabel('Test 3个视频'));
    expect(calls, ['open']);
    handle.dispose();
  });

  testWidgets('the count follows the queue', (tester) async {
    final list = PlayQueue(
      kind: QueueKind.watchLater,
      title: '稍后再看',
      items: const [QueueItem(bvid: 'BV1', title: 'a')],
      hasMore: true,
      loader: (page) async => (items: const [QueueItem(bvid: 'BV2', title: 'b')], hasMore: false),
    );
    await show(tester, list);
    expect(find.text('1个视频', findRichText: true), findsOneWidget);
    await list.loadMore();
    await tester.pump();
    expect(find.text('2个视频', findRichText: true), findsOneWidget);
  });
}

import 'package:bili_core/api.dart' show Chapter;
import 'package:bilifast/player_ui/seek_bar.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const _chapters = [
  Chapter(from: 0, to: 30, title: '开场'),
  Chapter(from: 30, to: 70, title: '正片'),
  Chapter(from: 70, to: 100, title: ''),
];

final class Rig {
  double position = 0;
  double duration = 100;
  final repaint = ValueNotifier(0);
  final scrubs = <double>[];
  final commits = <double>[];
  final holds = <bool>[];
  int cancels = 0;

  /// The page's TickerMode: false as when another page covers it.
  final ticking = ValueNotifier(true);

  /// Whether the bar is in the tree.
  final shown = ValueNotifier(true);

  /// [vertical] puts a vertical drag above the bar, as the page's swipes are; [pad] the screen of an iPad.
  Future<void> mount(
    WidgetTester tester, {
    List<Chapter> chapters = const [],
    SeekBarStyle? style,
    bool still = false,
    bool vertical = false,
    bool pad = false,
  }) async {
    addTearDown(repaint.dispose);
    addTearDown(ticking.dispose);
    addTearDown(shown.dispose);
    await tester.runAsync(SeekBar.precache);
    final bar = SeekBar(
      position: () => position,
      duration: () => duration,
      buffered: () => 0,
      repaint: repaint,
      onScrub: _scrub,
      onCommit: commits.add,
      onCancel: () => cancels++,
      onHold: holds.add,
      chapters: chapters,
      style: style ?? SeekBarStyle.tv,
    );
    await tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(disableAnimations: still, size: pad ? const Size(1194, 834) : Size.zero),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: GestureDetector(
            onVerticalDragUpdate: vertical ? (_) {} : null,
            child: Center(
              child: SizedBox(
                width: 218,
                child: ListenableBuilder(
                  listenable: Listenable.merge([ticking, shown]),
                  builder: (context, _) =>
                      TickerMode(enabled: ticking.value, child: shown.value ? bar : const SizedBox.shrink()),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _scrub(double seconds) {
    scrubs.add(seconds);
    position = seconds;
    repaint.value++;
  }

  RenderObject painter(WidgetTester tester) =>
      tester.renderObject(find.descendant(of: find.byType(SeekBar), matching: find.byType(CustomPaint)).first);

  Rect rect(WidgetTester tester) => tester.getRect(find.byType(SeekBar));

  SeekBarState state(WidgetTester tester) => tester.state<SeekBarState>(find.byType(SeekBar));

  /// Where the thumb's centre is for [seconds]: the bar is 218 wide, so the TV's centre travels 200 for 100 s.
  Offset thumb(WidgetTester tester, double seconds) =>
      rect(tester).centerLeft + Offset(BiliMetrics.thumbWidth / 2 + (218 - BiliMetrics.thumbWidth) * seconds / 100, 0);
}

/// Lets a finger take hold of the bar and move it past the slop, then [steps] more moves of [by].
Future<TestGesture> _hold(WidgetTester tester, Rig rig, {double by = 4, int steps = 0}) async {
  final finger = await tester.startGesture(rig.thumb(tester, rig.position));
  await finger.moveBy(Offset(by.sign * 20, 0));
  await tester.pump();
  for (var i = 0; i < steps; i++) {
    await finger.moveBy(Offset(by, 0));
  }
  await tester.pump();
  return finger;
}

void main() {
  testWidgets('no chapter marks before the duration is known', (tester) async {
    final rig = Rig()..duration = 0;
    await rig.mount(tester, chapters: _chapters);
    expect(rig.painter(tester), paintsExactlyCountTimes(#drawRect, 0));
    expect(rig.painter(tester), paintsExactlyCountTimes(#drawCircle, 0));
  });

  group("the iPad's chapter title over the thumb", () {
    /// The iPad's inline controls count on the bar naming the chapter under the thumb while held.
    Future<Rig> mountPad(WidgetTester tester, {double position = 0}) async {
      final rig = Rig()..position = position;
      await rig.mount(tester, chapters: _chapters, pad: true);
      return rig;
    }

    testWidgets('shows while dragging, and goes when the finger lifts', (tester) async {
      final rig = await mountPad(tester);
      expect(find.text('开场'), findsNothing);

      final rect = rig.rect(tester);
      // Away from the TV: the jump holds nothing until the finger drags.
      final gesture = await tester.startGesture(rect.centerLeft + const Offset(30, 0));
      await tester.pumpAndSettle();
      expect(find.text('开场'), findsNothing);
      await gesture.moveBy(const Offset(20, 0));
      await tester.pumpAndSettle();
      expect(find.text('开场'), findsOneWidget);
      final title = tester.getRect(find.text('开场'));
      expect(title.bottom, lessThan(rect.top), reason: 'the title sits above the bar');

      await gesture.moveTo(rect.center);
      await tester.pumpAndSettle();
      expect(find.text('正片'), findsOneWidget);
      expect(find.text('开场'), findsNothing);

      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('正片'), findsNothing);
      expect(rig.commits, hasLength(1));
    });

    testWidgets('a chapter without a title shows nothing', (tester) async {
      final rig = await mountPad(tester, position: 80);
      final rect = rig.rect(tester);
      final gesture = await tester.startGesture(rect.centerRight - const Offset(10, 0));
      await gesture.moveBy(const Offset(-20, 0));
      await tester.pumpAndSettle();
      expect(rig.holds, [true]);
      expect(rig.position, greaterThan(70));
      expect(find.byType(Text), findsNothing);
      await gesture.up();
    });
  });

  test('the chapter holding a position', () {
    expect(SeekBar.chapterTitle(_chapters, 10), '开场');
    expect(SeekBar.chapterTitle(_chapters, 30), '正片');
    expect(SeekBar.chapterTitle(_chapters, 80), isNull);
    expect(SeekBar.chapterTitle(const [], 10), isNull);
    expect(SeekBar.chapterTitle(const [Chapter(from: 20, to: 40, title: '中段')], 10), isNull);
  });

  testWidgets('a drag from the TV moves the position by the distance dragged, and commits it', (tester) async {
    final rig = Rig()..position = 50;
    await rig.mount(tester);
    final travel = rig.rect(tester).width - BiliMetrics.thumbWidth;

    // Off the TV's centre but within its reach: it takes hold where the video is.
    final gesture = await tester.startGesture(rig.thumb(tester, 50) - const Offset(SeekBar.thumbReach - 1, 0));
    await tester.pump();
    expect(rig.scrubs, isEmpty);
    await gesture.moveBy(Offset(travel / 4, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(rig.scrubs.last, closeTo(75, 0.01));
    expect(rig.commits.single, closeTo(75, 0.01));
  });

  group('a touch away from the TV (302)', () {
    testWidgets('jumps it to the finger at touch-down, without the held look, and a tap seeks there as it lifts', (
      tester,
    ) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final finger = await tester.startGesture(rig.thumb(tester, 20));
      expect(rig.scrubs.single, closeTo(20, 0.01), reason: 'the readout hears of it at once');
      await tester.pumpAndSettle();
      expect(rig.holds, isEmpty);
      expect(rig.commits, isEmpty, reason: 'nothing seeks while the finger is down');
      expect(
        rig.painter(tester),
        paints..rrect(rrect: _capsule(218, BiliMetrics.barHeight), color: BiliColors.chromeTrack),
      );
      final box = rig.thumb(tester, 20) - rig.rect(tester).topLeft - const Offset(9, 9);
      expect(
        rig.painter(tester),
        paints
          ..save()
          ..translate(x: box.dx, y: box.dy),
        reason: 'the TV under the finger',
      );
      expect(rig.state(tester).eyes, SeekBar.eyesAtRest, reason: 'the eyes stay centred');

      await finger.up();
      expect(rig.commits.single, closeTo(20, 0.01));
      expect(rig.cancels, 0);
      expect(rig.holds, isEmpty);
      final blinks = <double>[];
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        if (rig.state(tester).blink case final blink?) blinks.add(blink);
      }
      expect(blinks, isNotEmpty, reason: 'the TV blinks once the tap lifts');
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('a drag after the jump moves on from the finger and holds the bar as any drag', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final finger = await tester.startGesture(rig.thumb(tester, 20));
      await finger.moveBy(const Offset(20, 0));
      expect(rig.holds, [true]);
      expect(rig.scrubs.last, closeTo(30, 0.01), reason: '20 pt is 10 s from where the finger landed');
      expect(rig.state(tester).eyes, greaterThan(SeekBar.eyesAtRest), reason: 'the eyes look the way it is dragged');
      await tester.pumpAndSettle();
      expect(
        rig.painter(tester),
        paints..rrect(rrect: _capsule(218, BiliMetrics.tvBarDragHeight), color: BiliColors.chromeTrack),
      );

      await finger.up();
      expect(rig.holds, [true, false]);
      expect(rig.commits.single, closeTo(30, 0.01));
      await tester.pumpAndSettle();
    });

    testWidgets('a touch just past the TV\'s reach jumps; one within it seeks nowhere', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final thumb = rig.thumb(tester, 50);
      await tester.tapAt(thumb + const Offset(SeekBar.thumbReach - 0.5, 0));
      await tester.tapAt(thumb - const Offset(SeekBar.thumbReach - 0.5, 0));
      await tester.pumpAndSettle();
      expect(rig.scrubs, isEmpty);
      expect(rig.commits, isEmpty);
      expect(rig.position, 50);

      await tester.tapAt(thumb + const Offset(SeekBar.thumbReach + 0.5, 0));
      await tester.pumpAndSettle();
      expect(rig.commits.single, closeTo(50 + (SeekBar.thumbReach + 0.5) / 2, 0.01));
    });

    testWidgets('the ends of the bar jump to the video\'s start and end', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final rect = rig.rect(tester);
      await tester.tapAt(rect.centerLeft + const Offset(1, 0));
      await tester.pumpAndSettle();
      await tester.tapAt(rect.centerRight - const Offset(1, 0));
      await tester.pumpAndSettle();
      expect(rig.commits, [0, 100]);
    });

    testWidgets('taken by a vertical swipe, it gives the jump back as a drag that gave way', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester, vertical: true);
      final finger = await tester.startGesture(rig.thumb(tester, 20));
      expect(rig.scrubs.single, closeTo(20, 0.01));
      for (var i = 0; i < 6; i++) {
        await finger.moveBy(const Offset(1, 10));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(rig.cancels, 1);
      await finger.up();
      await tester.pumpAndSettle();
      expect(rig.commits, isEmpty);
      expect(rig.holds, isEmpty);
      expect(rig.cancels, 1);
      expect(rig.state(tester).blink, isNull);
    });

    testWidgets('a finger resting after the jump hints there, as a resting drag does', (tester) async {
      final rests = <double>[];
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Center(
            child: SizedBox(
              width: 218,
              child: SeekBar(
                position: () => 50,
                duration: () => 100,
                buffered: () => 0,
                repaint: ValueNotifier(0),
                onScrub: (_) {},
                onCommit: (_) {},
                onCancel: () {},
                onRest: rests.add,
              ),
            ),
          ),
        ),
      );
      final finger = await tester.startGesture(tester.getRect(find.byType(SeekBar)).centerLeft + const Offset(49, 0));
      await tester.pump(SeekBar.restDelay + const Duration(milliseconds: 10));
      expect(rests.single, closeTo(20, 0.01));
      await finger.up();
      await tester.pumpAndSettle();
    });

    testWidgets('nothing jumps before the duration is known', (tester) async {
      final rig = Rig()..duration = 0;
      await rig.mount(tester);
      await tester.tapAt(rig.rect(tester).centerRight - const Offset(10, 0));
      await tester.pumpAndSettle();
      expect(rig.scrubs, isEmpty);
      expect(rig.commits, isEmpty);
    });

    testWidgets('in 竖屏 the finger maps along the whole bar', (tester) async {
      final rig = Rig();
      await rig.mount(tester, style: SeekBarStyle.dot);
      await tester.tapAt(rig.rect(tester).centerLeft + const Offset(218 * 0.4, 0));
      await tester.pumpAndSettle();
      expect(rig.commits.single, closeTo(40, 0.01));
      expect(rig.holds, isEmpty);
    });
  });

  testWidgets('a drag holds the bar until it lifts; a tap never holds it', (tester) async {
    final holds = <bool>[];
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: SizedBox(
            width: 218,
            child: SeekBar(
              position: () => 50,
              duration: () => 100,
              buffered: () => 0,
              repaint: ValueNotifier(0),
              onScrub: (_) {},
              onCommit: (_) {},
              onCancel: () {},
              onHold: holds.add,
            ),
          ),
        ),
      ),
    );
    final centre = tester.getCenter(find.byType(SeekBar));
    await tester.tapAt(centre);
    await tester.pumpAndSettle();
    expect(holds, isEmpty);

    final finger = await tester.startGesture(centre);
    await finger.moveBy(const Offset(30, 0));
    expect(holds, [true]);
    await finger.up();
    expect(holds, [true, false]);
    await tester.pumpAndSettle();
  });

  testWidgets('a tap on the TV seeks nowhere', (tester) async {
    final rig = Rig()..position = 50;
    await rig.mount(tester);
    await tester.tapAt(rig.thumb(tester, 50));
    await tester.pumpAndSettle();
    expect(rig.scrubs, isEmpty);
    expect(rig.commits, isEmpty);
    expect(rig.position, 50);
  });

  testWidgets('the 竖屏 style draws a white dot and no TV face', (tester) async {
    final rig = Rig()..position = 50;
    await rig.mount(tester, style: SeekBarStyle.dot);
    expect(
      rig.painter(tester),
      paints
        ..rrect(color: BiliColors.verticalTrack)
        ..rrect(color: BiliColors.verticalPlayed)
        ..circle(color: BiliColors.verticalThumb),
    );
    expect(rig.painter(tester), paintsExactlyCountTimes(#drawRRect, 2), reason: 'no buffered part');
  });

  testWidgets('the TV style draws no dot', (tester) async {
    final rig = Rig()..position = 50;
    await rig.mount(tester);
    expect(rig.painter(tester), paintsExactlyCountTimes(#drawCircle, 0));
    expect(
      rig.painter(tester),
      paints
        ..rrect(color: BiliColors.chromeTrack)
        ..rrect(color: BiliColors.chromeBuffered)
        ..rrect(color: BiliColors.pink),
    );
  });

  testWidgets('the 竖屏 style drags the whole video across the whole bar, and stops at the ends', (tester) async {
    final rig = Rig();
    await rig.mount(tester, style: SeekBarStyle.dot);
    final rect = rig.rect(tester);
    final travel = rect.width;
    // Kept just inside the bar's ends, where the dot sits at 0:00 and at the end.
    Offset dot() => rect.centerLeft + Offset((travel * rig.position / 100).clamp(0.5, travel - 0.5), 0);

    await tester.dragFrom(dot(), Offset(travel / 4, 0));
    await tester.pumpAndSettle();
    expect(rig.commits.last, closeTo(25, 0.01), reason: 'a quarter of the bar is a quarter of the video');
    await tester.dragFrom(dot(), Offset(travel * 3 / 4, 0));
    await tester.pumpAndSettle();
    expect(rig.commits.last, closeTo(100, 0.01));
    await tester.dragFrom(dot(), Offset(travel * 2, 0));
    await tester.pumpAndSettle();
    expect(rig.commits.last, 100);
    await tester.dragFrom(dot(), Offset(-travel * 3, 0));
    await tester.pumpAndSettle();
    expect(rig.commits.last, 0);
  });

  testWidgets("竖屏's dot is centred on the bar's start at 0:00 and on its end at the end (270, 185)", (tester) async {
    final rig = Rig();
    await rig.mount(tester, style: SeekBarStyle.dot);
    const y = BiliMetrics.barTouchHeight / 2;
    expect(rig.painter(tester), paints..circle(x: 0, y: y, radius: BiliMetrics.verticalDot / 2));

    rig.position = 100;
    rig.repaint.value++;
    await tester.pump();
    expect(rig.painter(tester), paints..circle(x: 218, y: y, radius: BiliMetrics.verticalDot / 2));
  });

  testWidgets("paused, 竖屏's TV is centred on the bar's ends too, and a drag from there maps the finger the same", (
    tester,
  ) async {
    final rig = Rig();
    await rig.mount(tester, style: SeekBarStyle.pausedDot);
    Rect tv(double x) => Rect.fromCenter(
      center: Offset(x, BiliMetrics.barTouchHeight / 2),
      width: BiliMetrics.thumbWidth,
      height: BiliMetrics.thumbWidth,
    );
    expect(rig.painter(tester), paints..translate(x: tv(0).left, y: tv(0).top));

    final rect = rig.rect(tester);
    await tester.dragFrom(rect.centerLeft + const Offset(1, 0), Offset(rect.width / 2, 0));
    await tester.pumpAndSettle();
    expect(rig.commits.last, closeTo(50, 0.01));

    rig.position = 100;
    rig.repaint.value++;
    await tester.pump();
    expect(rig.painter(tester), paints..translate(x: tv(218).left, y: tv(218).top));
  });

  testWidgets('VoiceOver reads the time and steps it by ten seconds through the commit', (tester) async {
    final semantics = tester.ensureSemantics();
    final rig = Rig()..position = 30;
    await rig.mount(tester);

    final node = tester.getSemantics(find.byType(SeekBar));
    expect(
      node,
      isSemantics(
        label: '进度',
        value: '00:30 / 01:40',
        increasedValue: '00:40 / 01:40',
        decreasedValue: '00:20 / 01:40',
        isSlider: true,
        hasIncreaseAction: true,
        hasDecreaseAction: true,
      ),
    );

    node.owner!.performAction(node.id, SemanticsAction.increase);
    node.owner!.performAction(node.id, SemanticsAction.decrease);
    expect(rig.commits, [40, 20]);

    rig.position = 95;
    rig.repaint.value++;
    await tester.pump();
    expect(tester.getSemantics(find.byType(SeekBar)), isSemantics(value: '01:35 / 01:40'));
    node.owner!.performAction(node.id, SemanticsAction.increase);
    rig.position = 4;
    node.owner!.performAction(node.id, SemanticsAction.decrease);
    expect(rig.commits.skip(2), [100, 0], reason: 'a step stops at the ends');
    semantics.dispose();
  });

  testWidgets('before the duration is known VoiceOver gets no time and no steps', (tester) async {
    final semantics = tester.ensureSemantics();
    final rig = Rig()..duration = 0;
    await rig.mount(tester);
    expect(
      tester.getSemantics(find.byType(SeekBar)),
      isSemantics(label: '进度', value: '', hasIncreaseAction: false, hasDecreaseAction: false),
    );
    semantics.dispose();
  });

  testWidgets('the hidden line draws only the played part, with round ends and no track', (tester) async {
    var position = 25.0;
    final repaint = ValueNotifier(0);
    addTearDown(repaint.dispose);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.bottomLeft,
          child: SizedBox(
            width: 400,
            child: HiddenProgressLine(position: () => position, duration: () => 100, repaint: repaint),
          ),
        ),
      ),
    );
    RenderObject line() =>
        tester.renderObject(find.descendant(of: find.byType(HiddenProgressLine), matching: find.byType(CustomPaint)));
    const height = BiliMetrics.hiddenLine;
    expect(
      line(),
      paints
        ..rrect(rrect: RRect.fromLTRBR(0, 0, 100, height, const Radius.circular(height / 2)), color: BiliColors.pink),
    );
    expect(line(), paintsExactlyCountTimes(#drawRRect, 1));
    expect(line(), paintsExactlyCountTimes(#drawRect, 0));

    position = 0;
    repaint.value++;
    await tester.pump();
    expect(line(), paintsNothing);
  });

  testWidgets('held, the 竖屏 bar thickens upward to 6 pt in pink and the TV takes the dot\'s place; let go, back (19)', (
    tester,
  ) async {
    final rig = Rig()..position = 50;
    await rig.mount(tester, style: SeekBarStyle.dot);
    // The dot's travel: the whole 218 for 100 s.
    const centre = 218 * 0.5;
    expect(
      rig.painter(tester),
      paints
        ..rrect(rrect: _capsule(218, BiliMetrics.barHeight), color: BiliColors.verticalTrack)
        ..rrect(color: BiliColors.verticalPlayed)
        ..circle(x: centre, radius: BiliMetrics.verticalDot / 2, color: BiliColors.verticalThumb),
    );
    expect(rig.painter(tester), paintsExactlyCountTimes(#drawPath, 0), reason: 'no TV at rest');

    final gesture = await tester.startGesture(rig.rect(tester).center);
    await tester.pumpAndSettle();
    const held = BiliMetrics.verticalBarDragHeight;
    final bar = _risen(218, held);
    final tv = Rect.fromCenter(
      center: Offset(centre, bar.center.dy),
      width: BiliMetrics.verticalThumbHeld,
      height: BiliMetrics.verticalThumbHeld,
    );
    expect(bar.bottom, _capsule(218, BiliMetrics.barHeight).bottom, reason: 'it keeps its bottom edge');
    expect(
      rig.painter(tester),
      paints
        ..rrect(rrect: bar, color: BiliColors.verticalTrack)
        ..rrect(rrect: _risen(centre, held), color: BiliColors.verticalPink)
        ..save()
        ..translate(x: tv.left, y: tv.top),
    );
    expect(rig.painter(tester), paintsExactlyCountTimes(#drawCircle, 0), reason: 'the dot gave way');

    await gesture.up();
    await tester.pumpAndSettle();
    expect(
      rig.painter(tester),
      paints
        ..rrect(rrect: _capsule(218, BiliMetrics.barHeight), color: BiliColors.verticalTrack)
        ..rrect(color: BiliColors.verticalPlayed)
        ..circle(x: centre, radius: BiliMetrics.verticalDot / 2, color: BiliColors.verticalThumb),
    );
    expect(rig.painter(tester), paintsExactlyCountTimes(#drawPath, 0));
  });

  testWidgets('paused, the 竖屏 TV grows with the bar from its 18 pt to 22 and back, in Bilibili\'s pink (118, 19)', (
    tester,
  ) async {
    final rig = Rig()..position = 50;
    await rig.mount(tester, style: SeekBarStyle.pausedDot);
    const centre = 218 * 0.5;
    Rect box(double side, double y) => Rect.fromCenter(center: Offset(centre, y), width: side, height: side);
    final rest = box(BiliMetrics.thumbWidth, BiliMetrics.barTouchHeight / 2);
    expect(
      rig.painter(tester),
      paints
        ..rrect(rrect: _capsule(218, BiliMetrics.barHeight), color: BiliColors.verticalTrack)
        ..rrect(color: BiliColors.verticalPink)
        ..save()
        ..translate(x: rest.left, y: rest.top),
    );

    final gesture = await tester.startGesture(rig.rect(tester).center);
    await tester.pumpAndSettle();
    final bar = _risen(218, BiliMetrics.verticalBarDragHeight);
    final held = box(BiliMetrics.verticalThumbHeld, bar.center.dy);
    expect(
      rig.painter(tester),
      paints
        ..rrect(rrect: bar, color: BiliColors.verticalTrack)
        ..rrect(color: BiliColors.verticalPink)
        ..save()
        ..translate(x: held.left, y: held.top),
    );

    await gesture.up();
    await tester.pumpAndSettle();
    expect(
      rig.painter(tester),
      paints
        ..rrect(rrect: _capsule(218, BiliMetrics.barHeight))
        ..save()
        ..translate(x: rest.left, y: rest.top),
    );
  });

  group('the TV', () {
    test('each change moves the eyes a step its way, up to the ends, and none steps them back', () {
      var look = 0;
      for (var i = 0; i < 3; i++) {
        look = SeekBar.lookAfter(look, 0.4);
      }
      expect(SeekBar.eyesOf(look), closeTo(0.65, 1e-9));
      for (var i = 0; i < 20; i++) {
        look = SeekBar.lookAfter(look, 2);
      }
      expect(SeekBar.eyesOf(look), 1);
      look = SeekBar.lookAfter(look, 0);
      expect(SeekBar.eyesOf(look), closeTo(0.95, 1e-9));
      for (var i = 0; i < 40; i++) {
        look = SeekBar.lookAfter(look, -0.01);
      }
      expect(SeekBar.eyesOf(look), 0);
      for (var i = 0; i < 9; i++) {
        look = SeekBar.lookAfter(look, 0);
      }
      expect(SeekBar.eyesOf(look), closeTo(0.45, 1e-9));
      look = SeekBar.lookAfter(look, 0);
      expect(SeekBar.eyesOf(look), SeekBar.eyesAtRest);
      expect(SeekBar.lookAfter(look, 0), 0, reason: 'at rest a change of none leaves them centred');
    });

    testWidgets('draws the official Lottie in its 18 pt box, centred on the bar and the played part\'s end', (
      tester,
    ) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final box = Rect.fromCenter(
        center: rig.thumb(tester, 50) - rig.rect(tester).topLeft,
        width: BiliMetrics.thumbWidth,
        height: BiliMetrics.thumbHeight,
      );
      expect(box.top, (BiliMetrics.barTouchHeight - BiliMetrics.thumbHeight) / 2);
      expect(
        rig.painter(tester),
        paints
          ..rrect(color: BiliColors.chromeTrack)
          ..rrect(color: BiliColors.chromeBuffered)
          ..rrect(color: BiliColors.pink)
          ..save()
          ..translate(x: box.left, y: box.top),
      );
      expect(rig.state(tester).eyes, SeekBar.eyesAtRest);
      expect(rig.state(tester).blink, isNull);
    });

    testWidgets('the eyes step with each move of the drag, each way, and stop at the ends', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final finger = await _hold(tester, rig);
      final state = rig.state(tester);
      final first = state.eyes;
      expect(first, greaterThan(SeekBar.eyesAtRest), reason: 'taking hold moved it later');

      for (var i = 1; i <= 3; i++) {
        await finger.moveBy(const Offset(4, 0));
        expect(state.eyes, closeTo(first + i * SeekBar.eyesStep, 1e-9));
      }
      await finger.moveBy(const Offset(-4, 0));
      expect(state.eyes, closeTo(first + 2 * SeekBar.eyesStep, 1e-9));

      for (var i = 0; i < 12; i++) {
        await finger.moveBy(const Offset(2, 0));
      }
      expect(state.eyes, 1);
      for (var i = 0; i < 25; i++) {
        await finger.moveBy(const Offset(-2, 0));
      }
      expect(state.eyes, 0);
      expect(rig.position, greaterThan(0), reason: 'the eyes stopped before the bar did');
      await finger.up();
      await tester.pumpAndSettle();
    });

    testWidgets('a move that changes nothing steps the eyes back toward the centre', (tester) async {
      final rig = Rig()..position = 80;
      await rig.mount(tester);
      final finger = await _hold(tester, rig, steps: 5);
      final state = rig.state(tester);
      expect(rig.position, 100, reason: 'the last move reached the end');
      final looking = state.eyes;
      expect(looking, greaterThan(SeekBar.eyesAtRest + SeekBar.eyesStep));

      await finger.moveBy(const Offset(4, 0));
      expect(state.eyes, closeTo(looking - SeekBar.eyesStep, 1e-9));
      for (var i = 0; i < 20; i++) {
        await finger.moveBy(const Offset(4, 0));
      }
      expect(state.eyes, SeekBar.eyesAtRest);
      await finger.up();
      await tester.pumpAndSettle();
    });

    testWidgets('a touch centres the eyes before it moves anything', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final finger = await _hold(tester, rig, steps: 4);
      await finger.up();
      await tester.pump(const Duration(milliseconds: 40));
      expect(rig.state(tester).eyes, isNot(SeekBar.eyesAtRest), reason: 'still on the way back');

      final again = await tester.startGesture(rig.thumb(tester, rig.position));
      await tester.pump();
      expect(rig.state(tester).eyes, SeekBar.eyesAtRest);
      expect(rig.state(tester).blink, isNull);
      await again.up();
      await tester.pumpAndSettle();
    });

    testWidgets('when a drag lifts the eyes come back, then the TV blinks once and rests', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final finger = await _hold(tester, rig, steps: 6);
      final state = rig.state(tester);
      final away = state.eyes - SeekBar.eyesAtRest;
      expect(away, greaterThan(0.2));

      await finger.up();
      await tester.pump();
      expect(state.blink, isNull, reason: 'not before the eyes are back');
      final back = SeekBar.eyesReturn * (away / SeekBar.eyesAtRest);
      await tester.pump(back ~/ 2);
      expect(state.eyes, inExclusiveRange(SeekBar.eyesAtRest, SeekBar.eyesAtRest + away));
      await tester.pump(back ~/ 2 + const Duration(milliseconds: 20));
      expect(state.eyes, SeekBar.eyesAtRest);

      final blinks = <double>[];
      for (var i = 0; i < 30 && tester.hasRunningAnimations; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        if (state.blink case final blink?) blinks.add(blink);
      }
      expect(blinks, isNotEmpty);
      expect(blinks.first, lessThan(0.1));
      expect(blinks.last, greaterThan(0.9));
      // 12 frames at 29.97 fps.
      expect(blinks.length * 16, closeTo(400, 32));
      expect(tester.hasRunningAnimations, isFalse);
      expect(state.blink, isNull);
      expect(state.eyes, SeekBar.eyesAtRest);
      expect(rig.commits, hasLength(1));
    });

    testWidgets('covered while the eyes come back, the TV rests at once and doesn\'t blink when shown again', (
      tester,
    ) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final finger = await _hold(tester, rig, steps: 6);
      final state = rig.state(tester);
      await finger.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(state.eyes, greaterThan(SeekBar.eyesAtRest), reason: 'still on the way back');

      rig.ticking.value = false;
      await tester.pump();
      expect(state.eyes, SeekBar.eyesAtRest);
      await tester.pump(const Duration(seconds: 2));
      rig.ticking.value = true;
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(state.blink, isNull);
        expect(state.eyes, SeekBar.eyesAtRest);
      }
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('eyes held up on their way back (the app left) end at rest without the blink', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final finger = await _hold(tester, rig, steps: 6);
      final state = rig.state(tester);
      await finger.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(state.eyes, greaterThan(SeekBar.eyesAtRest), reason: 'still on the way back');

      // No frames while the app is away: the next comes seconds later.
      await tester.pump(const Duration(seconds: 3));
      expect(state.eyes, SeekBar.eyesAtRest);
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(state.blink, isNull);
      }
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('a tap and a touch that never became a drag do not blink', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final state = rig.state(tester);
      await tester.tapAt(rig.thumb(tester, 50));
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(state.blink, isNull);
      }

      final cancels = rig.cancels;
      final finger = await tester.startGesture(rig.thumb(tester, 50));
      await finger.moveBy(const Offset(5, 0));
      await finger.cancel();
      expect(rig.cancels, cancels + 1);
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(state.blink, isNull);
      }
      expect(state.eyes, SeekBar.eyesAtRest);
    });

    testWidgets('a vertical swipe on the bar gives way: the eyes stay, no blink, no hold, and the bar thins back', (
      tester,
    ) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester, vertical: true);
      final state = rig.state(tester);
      final finger = await tester.startGesture(rig.thumb(tester, 50));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        rig.painter(tester),
        isNot(paints..rrect(rrect: _capsule(218, BiliMetrics.barHeight), color: BiliColors.chromeTrack)),
        reason: 'the touch thickens it',
      );
      for (var i = 0; i < 6; i++) {
        await finger.moveBy(const Offset(1, 10));
        await tester.pump(const Duration(milliseconds: 16));
        expect(state.eyes, SeekBar.eyesAtRest);
      }
      expect(rig.cancels, 1);
      await finger.up();
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(state.blink, isNull);
        expect(state.eyes, SeekBar.eyesAtRest);
      }
      expect(rig.holds, isEmpty);
      expect(rig.scrubs, isEmpty);
      expect(rig.commits, isEmpty);
      expect(
        rig.painter(tester),
        paints..rrect(rrect: _capsule(218, BiliMetrics.barHeight), color: BiliColors.chromeTrack),
      );
    });

    testWidgets('a finger resting on the bar as it goes (a turn, an end screen) lets go without an error', (
      tester,
    ) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final finger = await tester.startGesture(rig.thumb(tester, 50));
      await tester.pump(const Duration(milliseconds: 16));

      rig.shown.value = false;
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(rig.cancels, 1, reason: 'the owner hears the touch end, just after');
      await finger.up();
      await tester.pump();
    });

    testWidgets('Reduce Motion puts the eyes back at once and skips the blink', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester, still: true);
      final finger = await _hold(tester, rig, steps: 6);
      final state = rig.state(tester);
      expect(state.eyes, greaterThan(SeekBar.eyesAtRest), reason: 'the eyes still follow the finger');

      await finger.up();
      expect(state.eyes, SeekBar.eyesAtRest);
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(state.blink, isNull);
      }
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('the TV keeps its size while held, and the bar thickens to 4 pt', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester);
      final box = rig.thumb(tester, 50) - rig.rect(tester).topLeft - const Offset(9, 9);
      const rest = BiliMetrics.barHeight;
      expect(rig.painter(tester), paints..rrect(rrect: _capsule(218, rest), color: BiliColors.chromeTrack));

      final finger = await tester.startGesture(rig.thumb(tester, 50));
      await tester.pumpAndSettle();
      expect(
        rig.painter(tester),
        paints
          ..rrect(rrect: _capsule(218, BiliMetrics.tvBarDragHeight), color: BiliColors.chromeTrack)
          ..save()
          ..translate(x: box.dx, y: box.dy),
      );
      await finger.up();
      await tester.pumpAndSettle();
    });

    testWidgets('the 竖屏 dot\'s TV looks the way it is dragged, and goes when let go without a blink', (tester) async {
      final rig = Rig()..position = 50;
      await rig.mount(tester, style: SeekBarStyle.dot);
      final finger = await tester.startGesture(rig.rect(tester).center);
      await tester.pumpAndSettle();
      for (var i = 0; i < 5; i++) {
        await finger.moveBy(const Offset(10, 0));
      }
      final state = rig.state(tester);
      expect(state.eyes, greaterThan(SeekBar.eyesAtRest + SeekBar.eyesStep));
      await finger.up();
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(state.blink, isNull);
      }
      expect(tester.hasRunningAnimations, isFalse);
      expect(rig.painter(tester), paintsExactlyCountTimes(#drawPath, 0));
      expect(rig.painter(tester), paints..circle(radius: BiliMetrics.verticalDot / 2, color: BiliColors.verticalThumb));
    });
  });

  testWidgets(
    'Lotties that fail to load are reported once a pair, and every bar draws a plain round handle in the TV\'s place',
    (tester) async {
      final bundle = _MissingBundle();
      SeekBar.debugForgetFaces(bundle: bundle);
      addTearDown(SeekBar.debugForgetFaces);
      final rig = Rig()..position = 50;
      final reports = await _reported(() => rig.mount(tester));
      expect(reports.map((report) => report.library), ['seek bar', 'seek bar']);
      final loads = bundle.loads;
      final centre = rig.thumb(tester, 50) - rig.rect(tester).topLeft;
      expect(
        rig.painter(tester),
        paints
          ..rrect(color: BiliColors.chromeTrack)
          ..rrect(color: BiliColors.chromeBuffered)
          ..rrect(color: BiliColors.pink)
          ..circle(x: centre.dx, y: centre.dy, radius: BiliMetrics.thumbHandle / 2, color: BiliColors.thumbHandle),
      );

      // The next page's bar: the failure is kept, so nothing loads or reports again.
      await tester.pumpWidget(const SizedBox());
      final again = Rig()..position = 20;
      await again.mount(tester);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(bundle.loads, loads);
      expect(again.painter(tester), paintsExactlyCountTimes(#drawCircle, 1));

      final finger = await _hold(tester, again, steps: 4);
      await finger.up();
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(again.state(tester).blink, isNull);
      }
      expect(again.painter(tester), paints..circle(radius: BiliMetrics.thumbHandle / 2, color: BiliColors.thumbHandle));

      // 竖屏's held TV: the handle grown as the TV would be.
      await tester.pumpWidget(const SizedBox());
      final vertical = Rig()..position = 50;
      await vertical.mount(tester, style: SeekBarStyle.dot);
      final held = await tester.startGesture(vertical.rect(tester).center);
      await tester.pumpAndSettle();
      expect(
        vertical.painter(tester),
        paints..circle(
          radius: BiliMetrics.thumbHandle * BiliMetrics.verticalThumbHeld / BiliMetrics.thumbWidth / 2,
          color: BiliColors.thumbHandle,
        ),
      );
      await held.up();
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a story pair that fails leaves landscape its own TV, and 竖屏 draws the player\'s', (tester) async {
    SeekBar.debugForgetFaces(bundle: _PartlyMissingBundle('story_seek_bar_icon'));
    addTearDown(SeekBar.debugForgetFaces);
    final rig = Rig()..position = 50;
    final reports = await _reported(() => rig.mount(tester));
    expect(reports, hasLength(1));
    expect('${reports.single.exception}', contains('story_seek_bar_icon'));
    final box = Rect.fromCenter(
      center: rig.thumb(tester, 50) - rig.rect(tester).topLeft,
      width: BiliMetrics.thumbWidth,
      height: BiliMetrics.thumbHeight,
    );
    expect(
      rig.painter(tester),
      paints
        ..rrect(color: BiliColors.chromeTrack)
        ..rrect(color: BiliColors.chromeBuffered)
        ..rrect(color: BiliColors.pink)
        ..save()
        ..translate(x: box.left, y: box.top),
    );
    expect(rig.painter(tester), paintsExactlyCountTimes(#drawCircle, 0), reason: 'no handle');

    await tester.pumpWidget(const SizedBox());
    final vertical = Rig()..position = 50;
    await vertical.mount(tester, style: SeekBarStyle.dot);
    final held = await tester.startGesture(vertical.rect(tester).center);
    await tester.pumpAndSettle();
    const centre = 2 + 214 * 0.5;
    final bar = _risen(218, BiliMetrics.verticalBarDragHeight);
    final tv = Rect.fromCenter(
      center: Offset(centre, bar.center.dy),
      width: BiliMetrics.verticalThumbHeld,
      height: BiliMetrics.verticalThumbHeld,
    );
    expect(
      vertical.painter(tester),
      paints
        ..rrect(rrect: bar, color: BiliColors.verticalTrack)
        ..rrect(color: BiliColors.verticalPink)
        ..save()
        ..translate(x: tv.left, y: tv.top),
    );
    expect(vertical.painter(tester), paintsExactlyCountTimes(#drawCircle, 0), reason: 'no handle');
    await held.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a player pair that fails leaves 竖屏 its story TV, and landscape draws the handle', (tester) async {
    SeekBar.debugForgetFaces(bundle: _PartlyMissingBundle('player_seek_bar_tv'));
    addTearDown(SeekBar.debugForgetFaces);
    final rig = Rig()..position = 50;
    final reports = await _reported(() => rig.mount(tester));
    expect(reports, hasLength(1));
    expect('${reports.single.exception}', contains('player_seek_bar_tv'));
    expect(rig.painter(tester), paints..circle(radius: BiliMetrics.thumbHandle / 2, color: BiliColors.thumbHandle));

    await tester.pumpWidget(const SizedBox());
    final paused = Rig()..position = 50;
    await paused.mount(tester, style: SeekBarStyle.pausedDot);
    const centre = 2 + 214 * 0.5;
    final rest = Rect.fromCenter(
      center: const Offset(centre, BiliMetrics.barTouchHeight / 2),
      width: BiliMetrics.thumbWidth,
      height: BiliMetrics.thumbWidth,
    );
    expect(
      paused.painter(tester),
      paints
        ..rrect(color: BiliColors.verticalTrack)
        ..rrect(color: BiliColors.verticalPink)
        ..save()
        ..translate(x: rest.left, y: rest.top),
    );
    expect(paused.painter(tester), paintsExactlyCountTimes(#drawCircle, 0), reason: 'no handle');
  });
}

/// FlutterError's reports while [body] runs, kept from the test binding.
Future<List<FlutterErrorDetails>> _reported(Future<void> Function() body) async {
  final reports = <FlutterErrorDetails>[];
  final previous = FlutterError.onError;
  FlutterError.onError = reports.add;
  try {
    await body();
  } finally {
    FlutterError.onError = previous;
  }
  return reports;
}

final class _MissingBundle extends CachingAssetBundle {
  int loads = 0;

  @override
  Future<ByteData> load(String key) {
    loads++;
    return Future.error(FlutterError('$key is missing'));
  }
}

/// The app's assets, less those whose key holds [missing].
final class _PartlyMissingBundle extends CachingAssetBundle {
  _PartlyMissingBundle(this.missing);

  final String missing;

  @override
  Future<ByteData> load(String key) =>
      key.contains(missing) ? Future.error(FlutterError('$key is missing')) : rootBundle.load(key);
}

RRect _capsule(double width, double height) => RRect.fromLTRBR(
  0,
  (BiliMetrics.barTouchHeight - height) / 2,
  width,
  (BiliMetrics.barTouchHeight + height) / 2,
  Radius.circular(height / 2),
);

/// 竖屏's held bar: [height] tall on the resting bar's bottom edge.
RRect _risen(double width, double height) {
  const bottom = (BiliMetrics.barTouchHeight + BiliMetrics.barHeight) / 2;
  return RRect.fromLTRBR(0, bottom - height, width, bottom, Radius.circular(height / 2));
}

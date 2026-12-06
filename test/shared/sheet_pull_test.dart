import 'package:bilifast/shared/sheet_pull.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _top = 300.0;
const _height = 656.0;
const _row = 60.0;

/// A plain sheet whose drag is a translation, closing by [sheetPullCloses] and jumping back otherwise.
class _TestSheet extends StatefulWidget {
  const _TestSheet({super.key, required this.rows, required this.scroll, this.sideways});

  final int rows;
  final ScrollController scroll;
  final ScrollController? sideways;

  @override
  State<_TestSheet> createState() => _TestSheetState();
}

class _TestSheetState extends State<_TestSheet> {
  double offset = 0;
  bool closed = false;
  int starts = 0;

  void _start() => starts++;

  void _update(double delta) => setState(() => offset = (offset + delta).clamp(0.0, _height));

  void _end(double velocity) => setState(() {
    closed = sheetPullCloses(pulled: offset, height: _height, velocity: velocity);
    if (!closed) offset = 0;
  });

  @override
  Widget build(BuildContext context) {
    final sideways = widget.sideways;
    return Stack(
      children: [
        Positioned(
          left: 0,
          right: 0,
          top: _top,
          height: _height,
          child: Transform.translate(
            offset: Offset(0, offset),
            child: SheetPull(
              onStart: _start,
              onUpdate: _update,
              onEnd: _end,
              child: ListView(
                key: const ValueKey('list'),
                controller: widget.scroll,
                children: [
                  if (sideways != null)
                    SizedBox(
                      height: _row,
                      child: ListView(
                        key: const ValueKey('sideways'),
                        controller: sideways,
                        scrollDirection: Axis.horizontal,
                        children: [for (var i = 0; i < 20; i++) SizedBox(width: 80, child: Text('chip $i'))],
                      ),
                    ),
                  for (var i = 0; i < widget.rows; i++) SizedBox(height: _row, child: Text('row $i')),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

void main() {
  group('sheetPullCloses', () {
    test('a short pull let go moving down fast closes', () {
      expect(sheetPullCloses(pulled: 10, height: _height, velocity: SheetPullTheme.flingClose + 1), isTrue);
    });

    test('a slow pull past half closes', () {
      expect(sheetPullCloses(pulled: _height / 2 + 1, height: _height, velocity: 100), isTrue);
    });

    test('a slow pull short of half springs back', () {
      expect(sheetPullCloses(pulled: _height / 2 - 1, height: _height, velocity: 100), isFalse);
      expect(
        sheetPullCloses(pulled: _height / 2 - 1, height: _height, velocity: SheetPullTheme.flingClose - 1),
        isFalse,
      );
    });

    test('let go moving up fast never closes, however far it was pulled', () {
      expect(sheetPullCloses(pulled: _height * 0.9, height: _height, velocity: -SheetPullTheme.flingClose), isFalse);
      expect(sheetPullCloses(pulled: 5, height: _height, velocity: -3000), isFalse);
    });
  });

  late ScrollController scroll;
  late ScrollController sideways;
  final sheetKey = GlobalKey<_TestSheetState>();

  setUp(() {
    scroll = ScrollController();
    sideways = ScrollController();
  });

  tearDown(() {
    scroll.dispose();
    sideways.dispose();
  });

  Future<_TestSheetState> host(WidgetTester tester, {int rows = 40, bool withSideways = false}) async {
    tester.view
      ..physicalSize = const Size(440, 956)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: _TestSheet(key: sheetKey, rows: rows, scroll: scroll, sideways: withSideways ? sideways : null),
        ),
      ),
    );
    return sheetKey.currentState!;
  }

  // The pointer's clock: moves without timestamps would all lift at no speed.
  var clock = Duration.zero;
  setUp(() => clock = Duration.zero);

  /// A drag of [steps] moves of [step] each, one a frame (16 ms): 20 pt a frame is 1250 pt/s.
  Future<void> move(WidgetTester tester, TestGesture gesture, Offset step, int steps) async {
    for (var i = 0; i < steps; i++) {
      clock += const Duration(milliseconds: 16);
      await gesture.moveBy(step, timeStamp: clock);
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  /// The finger rests [rest] before it lifts, so it lifts at no speed; none, and it lifts at the drag's.
  Future<void> lift(WidgetTester tester, TestGesture gesture, {Duration rest = Duration.zero}) async {
    if (rest > Duration.zero) {
      clock += rest;
      await gesture.moveBy(Offset.zero, timeStamp: clock);
      await tester.pump(rest);
    }
    await gesture.up(timeStamp: clock);
    await tester.pumpAndSettle();
  }

  testWidgets('a drag begun at the top moves the sheet by the finger\'s distance, the list not at all', (tester) async {
    final sheet = await host(tester);
    final gesture = await tester.startGesture(const Offset(220, _top + 100));
    await move(tester, gesture, const Offset(0, 24), 2);
    final before = sheet.offset;
    expect(before, greaterThan(0));
    await move(tester, gesture, const Offset(0, 24), 5);
    expect(sheet.offset, moreOrLessEquals(before + 120));
    expect(sheet.starts, 1);
    expect(scroll.offset, 0);

    // Pushed back up in the same drag: the sheet returns first, then the list scrolls.
    await move(tester, gesture, Offset(0, -sheet.offset / 4), 4);
    expect(sheet.offset, moreOrLessEquals(0));
    expect(scroll.offset, 0);
    await move(tester, gesture, const Offset(0, -20), 3);
    expect(sheet.offset, 0);
    expect(scroll.offset, moreOrLessEquals(60));

    // Back down to the top in the same drag, which began there: the sheet follows again, as a new pull.
    await move(tester, gesture, const Offset(0, 20), 6);
    expect(scroll.offset, 0);
    expect(sheet.offset, moreOrLessEquals(60));
    expect(sheet.starts, 2);
    await lift(tester, gesture, rest: const Duration(milliseconds: 300));
    expect(sheet.closed, isFalse);
  });

  testWidgets('a pull taken back, then the list let go moving down fast, closes nothing and the list flings', (
    tester,
  ) async {
    final sheet = await host(tester);
    final gesture = await tester.startGesture(const Offset(220, _top + 100));
    await move(tester, gesture, const Offset(0, 20), 3);
    expect(sheet.offset, greaterThan(0));
    await move(tester, gesture, const Offset(0, -40), 8);
    expect(sheet.offset, 0);
    final scrolled = scroll.offset;
    expect(scrolled, greaterThan(200));
    // 1250 pt/s down for longer than the velocity's 100 ms window, lifted with the list still part-way.
    await move(tester, gesture, const Offset(0, 20), 8);
    expect(scroll.offset, moreOrLessEquals(scrolled - 160));
    expect(scroll.offset, greaterThan(0));
    await gesture.up(timeStamp: clock);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(scroll.offset, lessThan(scrolled - 160), reason: 'the list keeps its fling');
    await tester.pumpAndSettle();
    expect(sheet.closed, isFalse);
    expect(sheet.offset, 0);
    expect(scroll.offset, greaterThanOrEqualTo(0));
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('a short list pushed up past the sheet\'s place comes to rest in range', (tester) async {
    final sheet = await host(tester, rows: 3);
    final gesture = await tester.startGesture(const Offset(220, _top + 100));
    await move(tester, gesture, const Offset(0, 20), 3);
    expect(sheet.offset, greaterThan(0));
    await move(tester, gesture, const Offset(0, -30), 8);
    expect(sheet.offset, 0);
    await lift(tester, gesture, rest: const Duration(milliseconds: 300));
    expect(scroll.offset, 0, reason: 'iOS rubber-bands past the end and must come back');
    expect(sheet.closed, isFalse);
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('let go early, slowly, it stays open; past half it closes', (tester) async {
    final sheet = await host(tester);
    var gesture = await tester.startGesture(const Offset(220, _top + 100));
    await move(tester, gesture, const Offset(0, 10), 20);
    await lift(tester, gesture, rest: const Duration(milliseconds: 300));
    expect(sheet.closed, isFalse);
    expect(sheet.offset, 0);

    gesture = await tester.startGesture(const Offset(220, _top + 100));
    await move(tester, gesture, const Offset(0, 10), 40);
    expect(sheet.offset, greaterThan(_height / 2));
    await lift(tester, gesture, rest: const Duration(milliseconds: 300));
    expect(sheet.closed, isTrue);
  });

  testWidgets('a short pull let go at the drag\'s own speed: 1250 pt/s closes, 500 pt/s springs back', (tester) async {
    final sheet = await host(tester);
    var gesture = await tester.startGesture(const Offset(220, _top + 100));
    await move(tester, gesture, const Offset(0, 8), 8);
    await lift(tester, gesture);
    expect(sheet.closed, isFalse);
    expect(sheet.offset, 0);

    gesture = await tester.startGesture(const Offset(220, _top + 100));
    await move(tester, gesture, const Offset(0, 20), 4);
    await lift(tester, gesture);
    expect(sheet.closed, isTrue);
  });

  testWidgets('a short pull from the top flung down closes', (tester) async {
    final sheet = await host(tester);
    await tester.fling(find.text('row 1'), const Offset(0, 80), 1500);
    await tester.pumpAndSettle();
    expect(sheet.closed, isTrue);
  });

  testWidgets('a drag begun mid-list that reaches the top moves nothing, even at 3000 pt/s', (tester) async {
    final sheet = await host(tester);
    scroll.jumpTo(200);
    await tester.pump();
    final gesture = await tester.startGesture(const Offset(220, _top + 100));
    for (var i = 0; i < 12; i++) {
      clock += const Duration(milliseconds: 16);
      await gesture.moveBy(const Offset(0, 48), timeStamp: clock);
      await tester.pump(const Duration(milliseconds: 16));
      expect(sheet.offset, 0);
      expect(scroll.offset, greaterThanOrEqualTo(0), reason: 'no bounce at the top');
    }
    expect(scroll.offset, 0);
    await gesture.up(timeStamp: clock);
    await tester.pumpAndSettle();
    expect(sheet.starts, 0);
    expect(sheet.closed, isFalse);
    expect(scroll.offset, 0);
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('a fling from mid-list that lands at the top moves nothing', (tester) async {
    final sheet = await host(tester);
    scroll.jumpTo(400);
    await tester.pump();
    await tester.fling(find.text('row 8'), const Offset(0, 100), 3000);
    for (var i = 0; i < 120; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(sheet.offset, 0);
      expect(scroll.offset, greaterThanOrEqualTo(0));
    }
    await tester.pumpAndSettle();
    expect(scroll.offset, 0, reason: 'the momentum carried it to the top');
    expect(sheet.starts, 0);
    expect(sheet.closed, isFalse);
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('a list too short to scroll still pulls', (tester) async {
    final sheet = await host(tester, rows: 3);
    final gesture = await tester.startGesture(const Offset(220, _top + 100));
    await move(tester, gesture, const Offset(0, 24), 6);
    expect(sheet.offset, greaterThan(100));
    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a horizontal list inside moves no sheet', (tester) async {
    final sheet = await host(tester, withSideways: true);
    sideways.jumpTo(160);
    await tester.pump();
    final gesture = await tester.startGesture(const Offset(220, _top + _row / 2));
    await move(tester, gesture, const Offset(40, 0), 8);
    expect(sideways.offset, lessThanOrEqualTo(0));
    expect(sheet.offset, 0);
    expect(sheet.starts, 0);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(sheet.closed, isFalse);
  });
}

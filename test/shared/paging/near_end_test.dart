import 'dart:async';

import 'package:bilifast/shared/paging/near_end.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const _row = 100.0;

/// The test view is 600 high, so the list's viewport is one screen of six rows.
const _screen = 600.0;

class _List extends StatefulWidget {
  const _List({
    required this.nearEnd,
    required this.rows,
    this.controller,
    this.listened = true,
    this.heard,
    this.columns = 1,
  });

  final NearEnd nearEnd;

  /// The list's items, [columns] to a row.
  final int rows;
  final ScrollController? controller;
  final bool listened;
  final int columns;

  /// The phase each of the list's scroll notifications came in.
  final List<SchedulerPhase>? heard;

  @override
  State<_List> createState() => _ListState();
}

class _ListState extends State<_List> {
  late int rows = widget.rows;
  double? _jump;

  void grow(int by) => setState(() => rows += by);

  /// Adds [by] rows and moves the list to [to] while laying them out, as a list keeping its place does.
  void land(int by, {required double to}) => setState(() {
    rows += by;
    _jump = to;
  });

  @override
  Widget build(BuildContext context) {
    final list = LayoutBuilder(
      builder: (context, constraints) {
        if (_jump case final to?) {
          _jump = null;
          widget.controller!.jumpTo(to);
        }
        final delegate = SliverChildBuilderDelegate((context, index) => const SizedBox.shrink(), childCount: rows);
        return CustomScrollView(
          controller: widget.controller,
          physics: const ClampingScrollPhysics(),
          slivers: [
            if (widget.columns == 1)
              SliverFixedExtentList(itemExtent: _row, delegate: delegate)
            else
              SliverGrid(
                delegate: delegate,
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: widget.columns,
                  mainAxisExtent: _row,
                ),
              ),
          ],
        );
      },
    );
    return Directionality(
      textDirection: TextDirection.ltr,
      child: NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          widget.heard?.add(SchedulerBinding.instance.schedulerPhase);
          return false;
        },
        child: widget.listened ? widget.nearEnd.listen(list) : list,
      ),
    );
  }
}

Future<_ListState> _show(
  WidgetTester tester,
  NearEnd nearEnd, {
  required int rows,
  ScrollController? controller,
  bool listened = true,
  List<SchedulerPhase>? heard,
  int columns = 1,
}) async {
  await tester.pumpWidget(
    _List(nearEnd: nearEnd, rows: rows, controller: controller, listened: listened, heard: heard, columns: columns),
  );
  return tester.state<_ListState>(find.byType(_List));
}

/// An ask that stays out, so a test counts asks rather than the pages they bring.
Future<void> _staysOut() => Completer<void>().future;

void main() {
  testWidgets('a fling asks once before the end shows', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final left = <double>[];
    final nearEnd = NearEnd(
      canAsk: () => true,
      ask: () {
        left.add(controller.position.extentAfter);
        return _staysOut();
      },
    );
    addTearDown(nearEnd.dispose);
    // 30 rows: it asks once scrolled past 1800, and the end shows at 2400.
    await _show(tester, nearEnd, rows: 30, controller: controller);
    controller.jumpTo(1300);
    await tester.pumpAndSettle();
    expect(left, isEmpty);

    final gesture = await tester.startGesture(const Offset(400, 500));
    var time = Duration.zero;
    for (var step = 0; step < 10; step++) {
      time += const Duration(milliseconds: 20);
      await gesture.moveBy(const Offset(0, -30), timeStamp: time);
      await tester.pump();
    }
    expect(left, isEmpty, reason: 'the drag alone stops short of where it asks');
    expect(controller.offset, lessThan(30 * _row - 2 * _screen));
    await gesture.up(timeStamp: time + const Duration(milliseconds: 20));
    await tester.pumpAndSettle();

    expect(left, hasLength(1));
    expect(left.single, allOf(greaterThan(0), lessThanOrEqualTo(_screen)));
  });

  testWidgets('a short page that leaves the end on screen asks again with no scroll', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    late _ListState list;
    var asks = 0;
    final nearEnd = NearEnd(
      canAsk: () => true,
      ask: () async {
        asks++;
        list.grow(asks == 1 ? 2 : 20);
      },
    );
    addTearDown(nearEnd.dispose);
    list = await _show(tester, nearEnd, rows: 20, controller: controller);
    await tester.pumpAndSettle();
    expect(asks, 0);

    controller.jumpTo(controller.position.maxScrollExtent);
    await tester.pumpAndSettle();

    expect(asks, 2, reason: 'two rows leave the end on screen; twenty more fill it');
    expect(list.rows, 42);
    expect(controller.offset, 1400);
  });

  testWidgets('a page landing mid-layout asks after the frame with no exception', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    late _ListState list;
    final phases = <SchedulerPhase>[];
    final heard = <SchedulerPhase>[];
    final nearEnd = NearEnd(
      canAsk: () => true,
      ask: () async {
        phases.add(SchedulerBinding.instance.schedulerPhase);
        list.grow(20);
      },
    );
    addTearDown(nearEnd.dispose);
    list = await _show(tester, nearEnd, rows: 30, controller: controller, heard: heard);
    await tester.pumpAndSettle();
    expect(phases, isEmpty);

    heard.clear();
    list.land(2, to: 30 * _row - _screen);
    await tester.pumpAndSettle();

    expect(heard, contains(SchedulerPhase.persistentCallbacks), reason: 'the list scrolled while laid out');
    expect(tester.takeException(), isNull);
    expect(phases, [SchedulerPhase.postFrameCallbacks]);
    expect(list.rows, 52);
  });

  testWidgets('nothing while canAsk is false', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var asks = 0;
    final nearEnd = NearEnd(canAsk: () => false, ask: () async => asks++);
    addTearDown(nearEnd.dispose);
    await _show(tester, nearEnd, rows: 30, controller: controller);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -3000));
    await tester.pumpAndSettle();
    nearEnd.check();
    await tester.pumpAndSettle();

    expect(controller.position.extentAfter, 0);
    expect(asks, 0);
  });

  testWidgets('nothing while an ask is out', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var asks = 0;
    var out = Completer<void>();
    final nearEnd = NearEnd(
      canAsk: () => true,
      ask: () {
        asks++;
        return out.future;
      },
    );
    addTearDown(nearEnd.dispose);
    final list = await _show(tester, nearEnd, rows: 10, controller: controller);
    await tester.pumpAndSettle();
    expect(asks, 1);

    controller.jumpTo(200);
    await tester.pumpAndSettle();
    nearEnd.check();
    await tester.pumpAndSettle();
    expect(asks, 1);

    out.complete();
    out = Completer<void>();
    list.grow(1);
    await tester.pumpAndSettle();
    expect(asks, 2);
    out.complete();
  });

  testWidgets('after an ask, nothing until the end moves or the user scrolls', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var asks = 0;
    final nearEnd = NearEnd(canAsk: () => true, ask: () async => asks++);
    addTearDown(nearEnd.dispose);
    await _show(tester, nearEnd, rows: 30, controller: controller);
    controller.jumpTo(30 * _row - _screen - 300);
    await tester.pumpAndSettle();
    expect(asks, 1);

    controller.jumpTo(30 * _row - _screen - 200);
    await tester.pumpAndSettle();
    nearEnd.check();
    await tester.pumpAndSettle();
    expect(asks, 1, reason: 'the page it asked for has not moved the end');

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -50));
    await tester.pumpAndSettle();
    expect(asks, 2);
  });

  testWidgets('a position given to check counts a drag as a user scroll', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var asks = 0;
    final nearEnd = NearEnd(canAsk: () => true, ask: () async => asks++);
    addTearDown(nearEnd.dispose);
    await _show(tester, nearEnd, rows: 30, controller: controller, listened: false);
    controller.jumpTo(30 * _row - _screen - 300);
    await tester.pumpAndSettle();
    nearEnd.check(position: controller.position);
    await tester.pumpAndSettle();
    expect(asks, 1);
    nearEnd.check(position: controller.position);
    await tester.pumpAndSettle();
    expect(asks, 1);

    final gesture = await tester.startGesture(const Offset(400, 300));
    await gesture.moveBy(const Offset(0, -40));
    await tester.pump();
    await gesture.moveBy(const Offset(0, -40));
    nearEnd.check(position: controller.position);
    await tester.pump();
    expect(asks, 2);
    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a page still short of the screen asks for the next, the extent unchanged', (tester) async {
    _ListState? shown;
    var ready = false;
    var asks = 0;
    final nearEnd = NearEnd(
      canAsk: () => ready,
      ask: () {
        asks++;
        if (asks == 3) return _staysOut();
        shown!.grow(2);
        return Future.value();
      },
      rows: () => shown!.rows,
    );
    addTearDown(nearEnd.dispose);
    shown = await _show(tester, nearEnd, rows: 2);
    ready = true;
    nearEnd.check();
    await tester.pumpAndSettle();

    expect(asks, 3, reason: 'two rows, then four, then six fit the screen with nothing to scroll');
    expect(shown.rows, 6);
  });

  testWidgets("a page filling a grid's last row asks for the next with the end on screen", (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    _ListState? shown;
    var ready = false;
    var asks = 0;
    final nearEnd = NearEnd(
      canAsk: () => ready,
      ask: () {
        asks++;
        if (asks == 2) return _staysOut();
        shown!.grow(1);
        return Future.value();
      },
      rows: () => shown!.rows,
    );
    addTearDown(nearEnd.dispose);
    // Thirteen items two to a row: seven rows, the last half empty.
    shown = await _show(tester, nearEnd, rows: 13, controller: controller, columns: 2);
    ready = true;
    controller.jumpTo(_row);
    await tester.pumpAndSettle();

    expect(asks, 2);
    expect(shown.rows, 14);
    expect(controller.position.maxScrollExtent, _row, reason: 'the fourteenth item filled the half row');
  });

  testWidgets('a page that adds no rows asks nothing more', (tester) async {
    var asks = 0;
    final nearEnd = NearEnd(canAsk: () => true, ask: () async => asks++, rows: () => 3);
    addTearDown(nearEnd.dispose);
    await _show(tester, nearEnd, rows: 3);
    nearEnd.check();
    await tester.pumpAndSettle();

    expect(asks, 1);
  });

  testWidgets('a page landing past the rows laid out asks no further page at rest', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    _ListState? shown;
    var asks = 0;
    final nearEnd = NearEnd(
      canAsk: () => true,
      ask: () async {
        asks++;
        shown!.grow(20);
      },
      rows: () => shown?.rows ?? 0,
    );
    addTearDown(nearEnd.dispose);
    shown = await _show(tester, nearEnd, rows: 30, controller: controller);
    // The rows laid out end at the screen's bottom and the 250 cached under it, short of the thirtieth.
    controller.jumpTo(30 * _row - _screen - 450);
    await tester.pumpAndSettle();

    expect(asks, 1);
    expect(shown.rows, 50);
    expect(
      controller.position.maxScrollExtent,
      30 * _row - _screen,
      reason: 'the list is not laid out again, so its extent still ends at the thirtieth row',
    );
  });

  testWidgets('ahead moves the point it asks at', (tester) async {
    for (final (ahead, left, asks) in [(100.0, 300.0, 0), (100.0, 50.0, 1), (1000.0, 1100.0, 0), (1000.0, 900.0, 1)]) {
      final controller = ScrollController();
      var asked = 0;
      final nearEnd = NearEnd(
        canAsk: () => true,
        ask: () {
          asked++;
          return _staysOut();
        },
        ahead: ahead,
      );
      await _show(tester, nearEnd, rows: 30, controller: controller);
      controller.jumpTo(30 * _row - _screen - left);
      await tester.pumpAndSettle();

      expect(asked, asks, reason: 'ahead $ahead with $left left below the screen');
      await tester.pumpWidget(const SizedBox.shrink());
      nearEnd.dispose();
      controller.dispose();
    }
  });

  testWidgets('a screen ahead when ahead is null', (tester) async {
    for (final (left, asks) in [(_screen + 10, 0), (_screen, 1)]) {
      final controller = ScrollController();
      var asked = 0;
      final nearEnd = NearEnd(
        canAsk: () => true,
        ask: () {
          asked++;
          return _staysOut();
        },
      );
      await _show(tester, nearEnd, rows: 30, controller: controller);
      controller.jumpTo(30 * _row - _screen - left);
      await tester.pumpAndSettle();

      expect(asked, asks, reason: '$left left below the screen');
      await tester.pumpWidget(const SizedBox.shrink());
      nearEnd.dispose();
      controller.dispose();
    }
  });

  testWidgets('check asks with no scroll', (tester) async {
    var canAsk = false;
    var asks = 0;
    final nearEnd = NearEnd(canAsk: () => canAsk, ask: () async => asks++);
    addTearDown(nearEnd.dispose);
    await _show(tester, nearEnd, rows: 3);
    await tester.pumpAndSettle();
    canAsk = true;
    await tester.pumpAndSettle();
    expect(asks, 0, reason: 'nothing scrolled or changed size');

    nearEnd.check();
    await tester.pump();
    expect(asks, 1);
  });

  testWidgets('check reads a position it is given for a list it does not wrap', (tester) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    var asks = 0;
    final nearEnd = NearEnd(canAsk: () => true, ask: () async => asks++);
    addTearDown(nearEnd.dispose);
    await _show(tester, nearEnd, rows: 30, controller: controller, listened: false);
    controller.jumpTo(30 * _row - _screen - 300);
    await tester.pumpAndSettle();
    expect(asks, 0);

    nearEnd.check(position: controller.position);
    await tester.pump();
    expect(asks, 1);
  });

  testWidgets('nothing once disposed', (tester) async {
    var asks = 0;
    final nearEnd = NearEnd(canAsk: () => true, ask: () async => asks++)..dispose();
    await _show(tester, nearEnd, rows: 3);
    await tester.pumpAndSettle();
    nearEnd.check();
    await tester.pumpAndSettle();

    expect(asks, 0);
  });
}

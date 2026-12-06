import 'dart:async';

import 'package:bilifast/shared/sideways_pager.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late PageController pages;
  late List<ScrollController> lists;

  setUp(() {
    pages = PageController();
    lists = [ScrollController(), ScrollController()];
  });

  tearDown(() {
    pages.dispose();
    for (final list in lists) {
      list.dispose();
    }
  });

  Widget list(int page) => ListView(
    controller: lists[page],
    children: [for (var i = 0; i < 40; i++) SizedBox(height: 60, child: Text('page $page row $i'))],
  );

  Future<void> host(WidgetTester tester, {ScrollPhysics? physics}) async {
    tester.view.physicalSize = const Size(440, 956);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SidewaysPager(controller: pages, physics: physics, children: [list(0), list(1)]),
        ),
      ),
    );
  }

  double page() => pages.page!;

  testWidgets('accessibility scrolling turns the page', (tester) async {
    final semantics = tester.ensureSemantics();
    await host(tester);
    tester.semantics.scrollLeft(scrollable: find.semantics.byAction(SemanticsAction.scrollLeft));
    await tester.pumpAndSettle();
    expect(page(), 1);
    tester.semantics.scrollRight(scrollable: find.semantics.byAction(SemanticsAction.scrollRight));
    await tester.pumpAndSettle();
    expect(page(), 0);
    semantics.dispose();
  });

  testWidgets('a mouse wheel over a page scrolls its list and leaves the page', (tester) async {
    await host(tester);
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(mouse.hover(const Offset(220, 400)));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, 180)));
    await tester.pumpAndSettle();
    expect(lists[0].offset, 180);
    expect(page(), 0);
  });

  testWidgets('NeverScrollableScrollPhysics keeps a sideways drag from turning the page', (tester) async {
    await host(tester, physics: const NeverScrollableScrollPhysics());
    await tester.timedDragFrom(const Offset(400, 500), const Offset(-360, 0), const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(page(), 0);
  });

  testWidgets('a drag at 45° scrolls the list and never turns the page', (tester) async {
    await host(tester);
    final gesture = await tester.startGesture(const Offset(300, 700));
    for (var i = 0; i < 12; i++) {
      await gesture.moveBy(const Offset(-20, -20));
      await tester.pump(const Duration(milliseconds: 16));
      expect(page(), 0, reason: 'step $i');
    }
    await gesture.up();
    await tester.pumpAndSettle();
    expect(page(), 0);
    expect(lists[0].offset, greaterThan(100));
  });

  testWidgets('a short level fling turns the page', (tester) async {
    await host(tester);
    await tester.flingFrom(const Offset(300, 500), const Offset(-100, 0), 1500);
    await tester.pumpAndSettle();
    expect(page(), 1);
  });

  group('slideToPage', () {
    testWidgets('the page coming in takes a swipe up while it slides, and the slide lands', (tester) async {
      await host(tester);
      final done = pages.slideToPage(1, duration: const Duration(milliseconds: 300), curve: Curves.easeOutCubic);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final touched = page();
      expect(touched, inExclusiveRange(0.3, 0.95), reason: 'still on its way');
      // Page 1 covers the right of the screen by now.
      final scroll = await tester.startGesture(const Offset(400, 700));
      for (var i = 0; i < 8; i++) {
        await scroll.moveBy(const Offset(0, -25));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(lists[1].offset, greaterThan(100));
      expect(page(), greaterThan(touched), reason: 'the slide went on under the finger');
      await scroll.up();
      await tester.pumpAndSettle();
      expect(page(), 1);
      await expectLater(done, completes);
    });

    testWidgets('a second slide on the way takes over from where the first had got to', (tester) async {
      await host(tester);
      unawaited(pages.slideToPage(1, duration: const Duration(milliseconds: 300), curve: Curves.easeOutCubic));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final midway = page();
      unawaited(pages.slideToPage(0, duration: const Duration(milliseconds: 300), curve: Curves.easeOutCubic));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(page(), inExclusiveRange(0, midway));
      await tester.pumpAndSettle();
      expect(page(), 0);
    });

    testWidgets('the same duration and curve as animateToPage', (tester) async {
      await host(tester);
      const duration = Duration(milliseconds: 300);
      unawaited(pages.slideToPage(1, duration: duration, curve: Curves.easeOutCubic));
      await tester.pump();
      await tester.pump(duration ~/ 2);
      expect(page(), closeTo(Curves.easeOutCubic.transform(0.5), 0.02));
      await tester.pump(duration ~/ 2);
      expect(page(), 1);
    });

    testWidgets('before the view has a size it lands once laid out', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 0,
              child: SidewaysPager(controller: pages, children: [list(0), list(1)]),
            ),
          ),
        ),
      );
      await pages.slideToPage(1, duration: const Duration(milliseconds: 300), curve: Curves.easeOutCubic);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 440,
              child: SidewaysPager(controller: pages, children: [list(0), list(1)]),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(page(), 1);
    });
  });
}

import 'package:bilifast/player_ui/portrait_controls.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/collapsing_player.dart';
import 'package:bilifast/video/page_details.dart';
import 'package:bilifast/video/page_tabs.dart';
import 'package:bilifast/video/player_box.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player_session.dart';

const full = 440 / BiliMetrics.videoAspect;
const bar = CollapseTheme.barHeight;
const reserve = full - bar;

/// 17's 3:4 video in the 440 pt wide box.
const tall = 440 * CollapseTheme.uprightLimit;
const upright = (width: 1080, height: 1440);

void main() {
  group('the height (BiliNative CollapsingPlayer)', () {
    double height(double offset, {double from = 0, double full = full}) =>
        CollapsingPlayer.heightFor(full: full, offset: offset, from: from);

    test('it gives up what is scrolled after the pause point, down to the bar', () {
      expect(height(0), full);
      expect(height(100), full - 100);
      expect(height(reserve), bar);
      expect(height(1000), bar);
      expect(height(400, from: 300), full - 100);
      expect(height(1000, from: 300), bar);
    });

    test('above the pause point, and in an overscroll at the top, it keeps its full height', () {
      expect(height(200, from: 300), full);
      expect(height(-40), full);
    });

    test('a box no taller than the bar never shrinks', () {
      expect(height(100, full: bar), bar);
      expect(height(100, full: 0), 0);
    });

    test('progress runs from 0 at full height to 1 at the bar', () {
      expect(CollapsingPlayer.progressOf(full: full, height: full), 0);
      expect(CollapsingPlayer.progressOf(full: full, height: full - reserve / 2), closeTo(0.5, 1e-9));
      expect(CollapsingPlayer.progressOf(full: full, height: bar), 1);
      expect(CollapsingPlayer.progressOf(full: bar, height: bar), 0);
    });

    test('12\'s bar is 202 px at 3×', () {
      expect(bar * 3, closeTo(202, 1e-9));
    });
  });

  group('over the tabs', () {
    late PageTabsController tabs;
    late CollapsingPlayer collapse;
    late int heard;

    setUp(() {
      tabs = PageTabsController();
      collapse = CollapsingPlayer(tabs: tabs, vsync: const TestVSync())..width = 440;
      heard = 0;
      collapse.addListener(() => heard++);
    });

    tearDown(() {
      collapse.dispose();
      tabs.dispose();
    });

    Widget list(String name) => ListView(
      key: PageStorageKey(name),
      primary: true,
      children: [for (var i = 0; i < 100; i++) SizedBox(height: 60, child: Text('$name $i'))],
    );

    Future<void> host(WidgetTester tester) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: PageTabs(controller: tabs, intro: list('简介'), comments: list('评论')),
        ),
      );
    }

    ScrollController scroll(PageTab tab) => tabs.scrollOf(tab);

    Future<void> showComments(WidgetTester tester) async {
      tabs.select(PageTab.comments, animate: false);
      await tester.pump();
    }

    testWidgets('playing, the tab scrolls under the full-height player and nothing is told', (tester) async {
      await host(tester);
      scroll(PageTab.intro).jumpTo(500);
      await tester.pump();
      expect(collapse.height, full);
      expect(collapse.progress, 0);
      expect(heard, 0);
    });

    testWidgets('paused, it follows what the shown tab scrolls after the pause, and a scroll back above the pause '
        'point moves the point up', (tester) async {
      await host(tester);
      scroll(PageTab.intro).jumpTo(300);
      collapse.paused = true;
      expect(collapse.height, full, reason: 'a pause halfway down doesn\'t snap it to the bar');
      expect(heard, 0);

      scroll(PageTab.intro).jumpTo(350);
      expect(collapse.height, full - 50);
      expect(heard, 1);
      scroll(PageTab.intro).jumpTo(2000);
      expect(collapse.height, bar);
      expect(collapse.progress, 1);

      scroll(PageTab.intro).jumpTo(100);
      expect(collapse.height, full);
      scroll(PageTab.intro).jumpTo(140);
      expect(collapse.height, full - 40, reason: 'shrinking from where it was scrolled back to');
    });

    testWidgets('switching tabs keeps the height the shown tab gave it: the tab out of sight scrolls on with it from '
        'its own pause point', (tester) async {
      await host(tester);
      await showComments(tester);
      scroll(PageTab.comments).jumpTo(500);
      tabs.select(PageTab.intro, animate: false);
      await tester.pump();
      collapse.paused = true;

      scroll(PageTab.intro).jumpTo(100);
      expect(collapse.height, full - 100);
      expect(tabs.offsetOf(PageTab.comments), 600, reason: '100 past its own pause point at 500');
      await showComments(tester);
      expect(collapse.height, full - 100);
      scroll(PageTab.comments).jumpTo(660);
      expect(collapse.height, full - 160);
      expect(tabs.offsetOf(PageTab.intro), 160);

      tabs.pager.jumpTo(220);
      await tester.pump();
      expect(tabs.position, 0.5);
      expect(collapse.height, closeTo(full - 160, 1e-9), reason: 'nothing to bounce through the swipe');
    });

    testWidgets('paused, 评论 scrolled to the bar keeps it the bar back on 简介 at its top; 简介 scrolled back up grows '
        'it, and 评论 further down keeps its place and takes the same height, through the swipe too (30)', (
      tester,
    ) async {
      await host(tester);
      collapse.paused = true;
      await showComments(tester);
      scroll(PageTab.comments).jumpTo(2000);
      expect(collapse.height, bar);

      tabs.select(PageTab.intro, animate: false);
      await tester.pump();
      expect(collapse.height, bar);
      expect(tabs.offsetOf(PageTab.intro), closeTo(reserve, 1e-9), reason: 'its content just under the bar');

      scroll(PageTab.intro).jumpTo(reserve - 50);
      expect(collapse.height, closeTo(bar + 50, 1e-9));
      expect(tabs.offsetOf(PageTab.comments), 2000);

      tabs.pager.jumpTo(220);
      await tester.pump();
      expect(tabs.position, 0.5);
      expect(collapse.height, closeTo(bar + 50, 1e-9), reason: 'nothing to dip through the swipe');
      await showComments(tester);
      expect(collapse.height, closeTo(bar + 50, 1e-9));
      expect(tabs.offsetOf(PageTab.comments), 2000, reason: '评论 keeps its content where it was read');

      scroll(PageTab.comments).jumpTo(2010);
      expect(collapse.height, closeTo(bar + 40, 1e-9));
      scroll(PageTab.comments).jumpTo(1980);
      expect(collapse.height, closeTo(bar + 70, 1e-9), reason: 'it grows as 评论 scrolls back up from there');
    });

    testWidgets(
      'a first visit to 评论 while its first page is out keeps the bar: its room lets it take the offset (30)',
      (tester) async {
        tester.view.physicalSize = const Size(440, 956);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        Widget loading() => CustomScrollView(
          key: const PageStorageKey('评论'),
          primary: true,
          slivers: [
            SliverToBoxAdapter(
              child: Builder(builder: (context) => SizedBox(height: PlayerReserve.of(context))),
            ),
            const SliverFillRemaining(hasScrollBody: false, child: Center(child: Text('loading'))),
            const ReserveRoom(),
          ],
        );
        await tester.pumpWidget(
          MaterialApp(
            home: CollapseReserve(
              collapse: collapse,
              child: PageTabs(controller: tabs, intro: list('简介'), comments: loading()),
            ),
          ),
        );
        collapse.paused = true;
        scroll(PageTab.intro).jumpTo(2000);
        expect(collapse.height, bar);

        await showComments(tester);
        await tester.pumpAndSettle();
        expect(tabs.offsetOf(PageTab.comments), closeTo(reserve, 1e-9));
        expect(collapse.height, closeTo(bar, 1e-9));
      },
    );

    testWidgets('a tab never laid out starts at the height the shown one gave the box', (tester) async {
      await host(tester);
      collapse.paused = true;
      scroll(PageTab.intro).jumpTo(150);
      expect(tabs.offsetOf(PageTab.comments), 150);
      await showComments(tester);
      expect(collapse.height, full - 150);
    });

    testWidgets('once it plays it grows back to full over 300 ms, never behind a scroll back to the top', (
      tester,
    ) async {
      await host(tester);
      collapse.paused = true;
      scroll(PageTab.intro).jumpTo(100);
      expect(collapse.height, full - 100);

      tabs.scrollToTop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      collapse.paused = false;
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 40));
        expect(
          collapse.height,
          greaterThanOrEqualTo(full - tabs.offsetOf(PageTab.intro) - 1e-9),
          reason: 'no gap opens between the tab row and the content coming back down',
        );
      }
      await tester.pump(CollapseTheme.resume);
      expect(tabs.offsetOf(PageTab.intro), 0);
      expect(collapse.height, full);

      collapse.paused = true;
      scroll(PageTab.intro).jumpTo(1000);
      expect(collapse.height, bar);
      collapse.paused = false;
      expect(collapse.height, bar, reason: 'it grows rather than jumps');
      await tester.pump();
      await tester.pump(CollapseTheme.resume ~/ 2);
      expect(collapse.height, inExclusiveRange(bar, full));
      await tester.pump(CollapseTheme.resume);
      expect(collapse.height, full);
    });

    testWidgets('with Reduce Motion it is full again at once', (tester) async {
      await host(tester);
      collapse
        ..still = true
        ..paused = true;
      scroll(PageTab.intro).jumpTo(1000);
      expect(collapse.height, bar);
      collapse.paused = false;
      expect(collapse.height, full);
    });

    testWidgets('the reserve is the full height less the bar, and follows the width', (tester) async {
      expect(collapse.reserve, reserve);
      collapse.width = 956;
      expect(collapse.reserve, 956 / BiliMetrics.videoAspect - bar);
      expect(collapse.height, 956 / BiliMetrics.videoAspect);
    });
  });

  group('the box\'s shape (17)', () {
    double box(({int width, int height})? video, {bool ended = false}) =>
        inlinePlayerHeight(440, video: video, ended: ended);

    test('16:9 for a landscape, square or unknown video; an upright one takes its own shape up to 3:4', () {
      expect(box(null), full, reason: 'unknown: 16:9 until it is known');
      expect(box((width: 1920, height: 1080)), full);
      expect(box((width: 1080, height: 1080)), full);
      expect(box((width: 0, height: 0)), full);
      expect(box(upright), closeTo(586.67, 0.005), reason: '17: bottom 648.67 under the 62 pt status bar');
      expect(box((width: 1080, height: 1200)), closeTo(440 * 1200 / 1080, 1e-9));
      expect(box((width: 1080, height: 1920)), closeTo(tall, 1e-9), reason: 'a 9:16 sits in the 3:4 box');
    });

    test('at the end the end screen takes the 16:9 box (18)', () {
      expect(box(upright, ended: true), full);
    });
  });

  group('an upright video\'s box', () {
    late PageTabsController tabs;
    late CollapsingPlayer collapse;
    late FakePlayerSession session;
    late int heard;

    setUp(() {
      tabs = PageTabsController();
      session = FakePlayerSession();
      collapse = CollapsingPlayer(tabs: tabs, vsync: const TestVSync());
      heard = 0;
      collapse.addListener(() => heard++);
    });

    tearDown(() {
      collapse.dispose();
      tabs.dispose();
      session.dispose();
    });

    /// A tab as the page's are: the reserve's gap, then the content.
    Widget list(String name, {ScrollPhysics? physics}) => Builder(
      builder: (context) => CustomScrollView(
        key: PageStorageKey(name),
        primary: true,
        physics: physics,
        slivers: [
          SliverToBoxAdapter(child: SizedBox(height: PlayerReserve.of(context))),
          SliverList.list(children: [for (var i = 0; i < 100; i++) SizedBox(height: 60, child: Text('$name $i'))]),
        ],
      ),
    );

    /// The tabs laid out from the screen's top, as the page lays them out from the bar's bottom: a tab's content
    /// rides the box's bottom edge when its top is at the box's height less the bar.
    Future<void> host(WidgetTester tester) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: CollapseReserve(
            collapse: collapse,
            child: PageTabs(controller: tabs, intro: list('简介'), comments: list('评论')),
          ),
        ),
      );
    }

    ScrollController scroll(PageTab tab) => tabs.scrollOf(tab);

    double top(WidgetTester tester, String text) => tester.getTopLeft(find.text(text)).dy;

    Future<void> showComments(WidgetTester tester) async {
      tabs.select(PageTab.comments, animate: false);
      await tester.pump();
    }

    Future<void> showIntro(WidgetTester tester) async {
      tabs.select(PageTab.intro, animate: false);
      await tester.pump();
    }

    void shaped({bool ended = false}) {
      session
        ..videoShape = upright
        ..ended = ended
        ..changed();
    }

    testWidgets('a shape known by the first layout is taken at once', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      expect(collapse.full, closeTo(tall, 1e-9));
      expect(collapse.height, closeTo(tall, 1e-9));
      expect(collapse.progress, 0);
      expect(collapse.reserve, closeTo(tall - bar, 1e-9));
      expect(collapse.reserveListenable.value, closeTo(tall - bar, 1e-9));
      expect(heard, 0, reason: 'the page sets the width as it lays out');
    });

    testWidgets('a shape arriving after the first layout grows the box over 150 ms, easing in and out', (tester) async {
      collapse
        ..session = session
        ..width = 440;
      expect(collapse.full, full);
      shaped();
      await tester.pump();
      expect(collapse.full, full, reason: 'it starts from where it is');
      expect(collapse.shape.value, closeTo(tall, 1e-9), reason: 'the shape it is taking, at once');
      await tester.pump(CollapseTheme.reshape ~/ 4);
      expect(collapse.full, closeTo(full + (tall - full) * CollapseTheme.reshapeCurve.transform(0.25), 0.01));
      expect(collapse.full, lessThan(full + (tall - full) * 0.25), reason: 'easing in');
      await tester.pump(CollapseTheme.reshape ~/ 4);
      expect(collapse.full, closeTo((full + tall) / 2, 0.01));
      expect(collapse.height, collapse.full);
      expect(collapse.reserveListenable.value, closeTo(collapse.full - bar, 1e-9));
      await tester.pump(CollapseTheme.reshape);
      expect(collapse.full, closeTo(tall, 1e-9));
      expect(collapse.height, closeTo(tall, 1e-9));
      expect(collapse.progress, 0);
    });

    testWidgets('at the end the box goes to 16:9 over 150 ms with the content riding its bottom, never counting as '
        'shrunk, and 重播 grows it back (18)', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      expect(top(tester, '简介 0') + bar, closeTo(tall, 0.01));
      var shrunk = false;
      collapse.addListener(() => shrunk |= collapse.progress > 0);

      shaped(ended: true);
      await tester.pump();
      await tester.pump(CollapseTheme.reshape ~/ 2);
      expect(collapse.height, closeTo((tall + full) / 2, 0.01));
      expect(top(tester, '简介 0') + bar, closeTo(collapse.height, 0.01), reason: 'the body rides with the box');
      await tester.pump(CollapseTheme.reshape);
      expect(collapse.height, full);
      expect(collapse.reserve, reserve);
      expect(top(tester, '简介 0') + bar, closeTo(full, 0.01));

      shaped();
      await tester.pump();
      await tester.pump(CollapseTheme.reshape ~/ 2);
      expect(collapse.height, closeTo((tall + full) / 2, 0.01));
      await tester.pump(CollapseTheme.reshape);
      expect(collapse.height, closeTo(tall, 1e-9));
      expect(top(tester, '简介 0') + bar, closeTo(tall, 0.01));
      expect(shrunk, isFalse, reason: 'the controls stay as they are and no 继续播放 shows');
    });

    testWidgets('a tab scrolled under the box keeps its content where it is on screen through a change of shape; one '
        'scrolled less than the change rides the box', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      await showComments(tester);
      scroll(PageTab.comments).jumpTo(100);
      await showIntro(tester);
      scroll(PageTab.intro).jumpTo(600);
      await tester.pump();
      expect(collapse.height, full);
      final before = top(tester, '简介 12');

      shaped(ended: true);
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.pump(CollapseTheme.reshape ~/ 8);
        expect(top(tester, '简介 12'), closeTo(before, 0.01), reason: 'no jump at frame $i');
        expect(collapse.height, full);
      }
      expect(tabs.offsetOf(PageTab.intro), closeTo(600 - (tall - full), 0.01));
      expect(tabs.offsetOf(PageTab.comments), 0, reason: 'its 100 pt was less than the 339 the box gave up');
      await showComments(tester);
      expect(top(tester, '评论 0') + bar, closeTo(full, 0.01));
      await showIntro(tester);

      shaped();
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        await tester.pump(CollapseTheme.reshape ~/ 8);
        expect(top(tester, '简介 12'), closeTo(before, 0.01), reason: 'no jump growing back, frame $i');
        expect(collapse.height, full, reason: 'scrolled, it stays 16:9');
      }
      expect(tabs.offsetOf(PageTab.intro), closeTo(600, 0.01));
    });

    testWidgets('a fling under the box carries its content through a change of shape exactly as it would without '
        'one, every frame, with Reduce Motion too', (tester) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      /// 简介 25's top each frame of a fling up from 1200 pt, the end screen taking the box to 16:9 as it starts.
      Future<({List<double> tops, double offset, double full})> fling({
        required bool reshape,
        bool still = false,
      }) async {
        final tabs = PageTabsController();
        final session = FakePlayerSession()..videoShape = upright;
        final collapse = CollapsingPlayer(tabs: tabs, vsync: const TestVSync())
          ..still = still
          ..session = session
          ..width = 440;
        addTearDown(() {
          collapse.dispose();
          tabs.dispose();
          session.dispose();
        });
        // The phone's physics: a fling restarted from where it is carries on exactly as before.
        const physics = BouncingScrollPhysics();
        await tester.pumpWidget(
          MaterialApp(
            key: UniqueKey(),
            home: CollapseReserve(
              collapse: collapse,
              child: PageTabs(
                controller: tabs,
                intro: list('简介', physics: physics),
                comments: list('评论', physics: physics),
              ),
            ),
          ),
        );
        tabs.scrollOf(PageTab.intro).jumpTo(1200);
        await tester.pump();
        await tester.fling(find.text('简介 20'), const Offset(0, -200), 1500);
        await tester.pump();
        if (reshape) {
          session
            ..ended = true
            ..changed();
        }
        final tops = <double>[];
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          tops.add(top(tester, '简介 25'));
        }
        return (tops: tops, offset: tabs.offsetOf(PageTab.intro), full: collapse.full);
      }

      final kept = await fling(reshape: false);
      final reshaped = await fling(reshape: true);
      final still = await fling(reshape: true, still: true);
      expect(kept.tops.last, lessThan(kept.tops.first - 100), reason: 'still flinging all along');
      for (final (name, run) in [('animated', reshaped), ('Reduce Motion', still)]) {
        expect(run.full, full, reason: name);
        expect(run.offset, closeTo(kept.offset - (tall - full), 0.01), reason: '$name: the offset took the change');
        for (var i = 0; i < kept.tops.length; i++) {
          expect(run.tops[i], closeTo(kept.tops[i], 0.01), reason: '$name, frame $i');
        }
      }
    });

    testWidgets('a drag held through a change of shape keeps the content under the finger', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      scroll(PageTab.intro).jumpTo(800);
      await tester.pump();
      final gesture = await tester.startGesture(Offset(220, top(tester, '简介 12') + 10));
      await gesture.moveBy(const Offset(0, -30));
      await tester.pump();
      final start = top(tester, '简介 12');

      shaped(ended: true);
      for (var i = 1; i <= 12; i++) {
        await gesture.moveBy(const Offset(0, -10));
        await tester.pump(const Duration(milliseconds: 16));
        expect(top(tester, '简介 12'), closeTo(start - 10 * i, 0.01), reason: 'frame $i');
      }
      expect(collapse.full, full);
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('an in-page open (合集\'s next, 选集) keeps the tall box until the next video\'s shape is known, then '
        'takes that over 150 ms if it differs', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      scroll(PageTab.intro).jumpTo(200);
      await tester.pump();
      expect(collapse.height, closeTo(tall - 200, 1e-9));
      final before = top(tester, '简介 3');

      session
        ..videoShape = null
        ..opening = true
        ..changed();
      for (var i = 0; i < 8; i++) {
        await tester.pump(CollapseTheme.reshape ~/ 4);
        expect(collapse.full, closeTo(tall, 1e-9), reason: 'frame $i');
        expect(collapse.shape.value, closeTo(tall, 1e-9));
      }
      expect(tabs.offsetOf(PageTab.intro), 200, reason: 'not clamped by a 16:9 box');
      expect(top(tester, '简介 3'), before);

      session
        ..videoShape = upright
        ..changed();
      await tester.pump();
      session
        ..opening = false
        ..changed();
      await tester.pumpAndSettle();
      expect(collapse.full, closeTo(tall, 1e-9), reason: 'the same shape again');
      expect(collapse.height, closeTo(tall - 200, 1e-9));

      scroll(PageTab.intro).jumpTo(0);
      session
        ..videoShape = null
        ..opening = true
        ..changed();
      await tester.pumpAndSettle();
      expect(collapse.full, closeTo(tall, 1e-9));
      session
        ..videoShape = (width: 1920, height: 1080)
        ..changed();
      await tester.pump();
      await tester.pump(CollapseTheme.reshape ~/ 2);
      expect(collapse.full, closeTo((tall + full) / 2, 0.01), reason: 'a wide video: to 16:9 over 150 ms');
      await tester.pumpAndSettle();
      expect(collapse.full, full);
    });

    testWidgets('a related video opened from the end screen keeps its 16:9 box until its own shape is known', (
      tester,
    ) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      shaped(ended: true);
      await tester.pumpAndSettle();
      expect(collapse.full, full);

      // playRelated: the end lifts, then the open clears the shape, in one go.
      session
        ..ended = false
        ..changed()
        ..videoShape = null
        ..opening = true
        ..changed();
      for (var i = 0; i < 8; i++) {
        await tester.pump(CollapseTheme.reshape ~/ 4);
        expect(collapse.full, full, reason: 'frame $i');
        expect(collapse.shape.value, full);
      }

      session
        ..videoShape = upright
        ..changed();
      await tester.pumpAndSettle();
      expect(collapse.full, closeTo(tall, 1e-9));
    });

    testWidgets('playing, a scroll takes its height above 16:9 one for one, then the tab scrolls under it; scrolled '
        'back it grows again, never counting as shrunk (21)', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      scroll(PageTab.intro).jumpTo(100);
      await tester.pump();
      expect(collapse.height, closeTo(tall - 100, 1e-9));
      expect(top(tester, '简介 0') + bar, closeTo(collapse.height, 0.01), reason: 'the list rides it');
      scroll(PageTab.intro).jumpTo(tall - full);
      expect(collapse.height, closeTo(full, 1e-9));
      scroll(PageTab.intro).jumpTo(800);
      expect(collapse.height, full);
      expect(collapse.progress, 0);
      scroll(PageTab.intro).jumpTo(50);
      expect(collapse.height, closeTo(tall - 50, 1e-9));
      scroll(PageTab.intro).jumpTo(0);
      expect(collapse.height, closeTo(tall, 1e-9));
      expect(collapse.progress, 0);
    });

    testWidgets('paused at the top, it shrinks from its full height to the bar', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      collapse.paused = true;
      scroll(PageTab.intro).jumpTo(200);
      expect(collapse.height, closeTo(tall - 200, 1e-9));
      expect(collapse.progress, closeTo(200 / (tall - bar), 1e-9));
      scroll(PageTab.intro).jumpTo(2000);
      expect(collapse.height, closeTo(bar, 1e-9));
      expect(collapse.progress, 1);
    });

    testWidgets('paused down the page at 16:9, it shrinks from 16:9; scrolled back up it grows to the height it has '
        'playing there', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      scroll(PageTab.intro).jumpTo(500);
      collapse.paused = true;
      expect(collapse.height, full, reason: 'a pause doesn\'t move it');
      expect(collapse.progress, 0);
      scroll(PageTab.intro).jumpTo(600);
      expect(collapse.height, closeTo(full - 100, 1e-9));
      expect(collapse.progress, closeTo(100 / reserve, 1e-9));
      scroll(PageTab.intro).jumpTo(2000);
      expect(collapse.height, closeTo(bar, 1e-9));
      expect(collapse.progress, 1);
      scroll(PageTab.intro).jumpTo(300);
      expect(collapse.height, closeTo(tall - 300, 1e-9));
      expect(collapse.progress, 0);
    });

    testWidgets('the shrink starts from the height it had at the pause, which the iPad\'s video keeps', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      expect(collapse.shrinkStart, closeTo(tall, 1e-9));
      scroll(PageTab.intro).jumpTo(100);
      collapse.paused = true;
      scroll(PageTab.intro).jumpTo(200);
      expect(collapse.shrinkStart, closeTo(tall - 100, 1e-9));
      expect(collapse.height, closeTo(tall - 200, 1e-9));
    });

    testWidgets('the iPad\'s limit keeps an upright video\'s box at 16:9', (tester) async {
      session.videoShape = (width: 1080, height: 1920);
      collapse
        ..session = session
        ..uprightLimit = PadPageTheme.uprightLimit
        ..width = 834;
      expect(collapse.full, closeTo(834 / BiliMetrics.videoAspect, 1e-9));
    });

    testWidgets('an iPad turn carries 简介\'s offset and pause point (in proportion in the reserve, one for one past '
        'it) and keeps 评论\'s', (tester) async {
      collapse.width = 440;
      await host(tester);
      await showComments(tester);
      scroll(PageTab.comments).jumpTo(600);
      await showIntro(tester);
      scroll(PageTab.intro).jumpTo(reserve / 2);
      collapse.paused = true;
      const wider = 880.0;
      const widerReserve = wider / BiliMetrics.videoAspect - bar;
      collapse.turn(wider, sideways: true);
      expect(collapse.reserve, closeTo(widerReserve, 1e-9));
      expect(collapse.only, PageTab.intro);
      expect(tabs.offsetOf(PageTab.comments), 600, reason: 'held until its list is built again');
      await tester.pumpWidget(const SizedBox());
      expect(tabs.offsetOf(PageTab.intro), closeTo(widerReserve / 2, 1e-9), reason: 'carried for the next list');
      expect(collapse.height, closeTo(wider / BiliMetrics.videoAspect, 1e-9), reason: 'paused where it was');
      collapse.turn(440, sideways: false);
      expect(tabs.offsetOf(PageTab.intro), closeTo(reserve / 2, 1e-9));
      tabs.carry(PageTab.intro, reserve + 50);
      collapse.turn(wider, sideways: true);
      expect(tabs.offsetOf(PageTab.intro), closeTo(widerReserve + 50, 1e-9));
    });

    testWidgets('once it plays it grows back to its playing height: 16:9 down the page', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      collapse.paused = true;
      scroll(PageTab.intro).jumpTo(1000);
      expect(collapse.height, closeTo(bar, 1e-9));
      collapse.paused = false;
      expect(collapse.height, closeTo(bar, 1e-9), reason: 'it grows rather than jumps');
      expect(collapse.progress, 1);
      await tester.pump();
      await tester.pump(CollapseTheme.resume ~/ 2);
      expect(collapse.height, inExclusiveRange(bar, full));
      expect(collapse.progress, inExclusiveRange(0, 1));
      await tester.pump(CollapseTheme.resume);
      expect(collapse.height, closeTo(full, 1e-9), reason: 'not the 3:4 height: the tab is scrolled');
      expect(collapse.progress, 0);
    });

    testWidgets('paused a little down the tall box, playing again fades 继续播放 out where it is', (tester) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      collapse.paused = true;
      scroll(PageTab.intro).jumpTo(100);
      final progress = collapse.progress;
      expect(progress, closeTo(100 / (tall - bar), 1e-9));
      collapse.paused = false;
      expect(collapse.progress, closeTo(progress, 1e-9), reason: 'no snap');
      heard = 0;
      await tester.pump();
      await tester.pump(CollapseTheme.resume ~/ 2);
      expect(collapse.height, closeTo(tall - 100, 1e-9), reason: 'its playing height there');
      expect(collapse.progress, inExclusiveRange(0, progress));
      expect(heard, greaterThan(0));
      await tester.pump(CollapseTheme.resume);
      expect(collapse.progress, 0);
    });

    testWidgets('with Reduce Motion it changes shape at once', (tester) async {
      collapse
        ..still = true
        ..session = session
        ..width = 440;
      shaped();
      await tester.pump();
      expect(collapse.height, closeTo(tall, 1e-9), reason: 'in the next frame');
      expect(heard, 1);
      shaped(ended: true);
      await tester.pump();
      expect(collapse.height, full);
    });

    testWidgets('disposed, it follows the session no more', (tester) async {
      collapse
        ..session = session
        ..width = 440
        ..dispose();
      shaped();
      collapse = CollapsingPlayer(tabs: tabs, vsync: const TestVSync());
    });

    for (final paused in [false, true]) {
      testWidgets('${paused ? 'paused' : 'playing'}, 评论 further down takes the tall box\'s height 简介 gave it and '
          'keeps its place; scrolled back up it grows to full, then rides the box to its top (30)', (tester) async {
        session.videoShape = upright;
        collapse
          ..session = session
          ..width = 440;
        await host(tester);
        if (paused) collapse.paused = true;
        await showComments(tester);
        scroll(PageTab.comments).jumpTo(2000);
        await showIntro(tester);
        scroll(PageTab.intro).jumpTo(100);
        expect(collapse.height, closeTo(tall - 100, 1e-9));
        expect(tabs.offsetOf(PageTab.comments), 2000);

        await showComments(tester);
        expect(collapse.height, closeTo(tall - 100, 1e-9));
        expect(tabs.offsetOf(PageTab.comments), 2000, reason: '评论 keeps its content where it was read');
        scroll(PageTab.comments).jumpTo(2050);
        expect(collapse.height, closeTo(tall - 150, 1e-9));
        scroll(PageTab.comments).jumpTo(1000);
        expect(collapse.height, closeTo(tall, 1e-9));
        scroll(PageTab.comments).jumpTo(0);
        await tester.pump();
        expect(collapse.height, closeTo(tall, 1e-9));
        expect(top(tester, '评论 0') + bar, closeTo(tall, 0.01), reason: 'no gap under the box at its top');
        scroll(PageTab.comments).jumpTo(100);
        expect(collapse.height, closeTo(tall - 100, 1e-9), reason: 'from its top it shrinks one for one again');
        expect(collapse.progress, paused ? closeTo(100 / (tall - bar), 1e-9) : 0);
      });
    }

    for (final paused in [false, true]) {
      testWidgets('${paused ? 'paused' : 'playing'}, 评论 holding the tall box gives up its lead as 简介 shrinks the '
          'box again, so it stays where it was read however often 简介 goes up and down', (tester) async {
        session.videoShape = upright;
        collapse
          ..session = session
          ..width = 440;
        await host(tester);
        if (paused) collapse.paused = true;
        await showComments(tester);
        scroll(PageTab.comments).jumpTo(2000);
        await showIntro(tester);
        for (var i = 0; i < 3; i++) {
          scroll(PageTab.intro).jumpTo(100);
          scroll(PageTab.intro).jumpTo(300);
          expect(tabs.offsetOf(PageTab.comments), 2000, reason: 'round $i');
        }
        scroll(PageTab.intro).jumpTo(100);
        await showComments(tester);
        expect(collapse.height, closeTo(tall - 100, 1e-9));
        expect(tabs.offsetOf(PageTab.comments), 2000);
      });
    }

    for (final (name, video, paused) in [
      ('3:4', upright, false),
      ('3:4', upright, true),
      ('landscape', (width: 1920, height: 1080), true),
    ]) {
      testWidgets('$name, ${paused ? 'paused' : 'playing'}: 评论 comes back up with the box by as much as the box '
          'carried it on, so its top shows under the box, and stops where it was read', (tester) async {
        session.videoShape = video;
        collapse
          ..session = session
          ..width = 440;
        await host(tester);
        if (paused) collapse.paused = true;
        final big = collapse.height;
        scroll(PageTab.intro).jumpTo(150);
        expect(tabs.offsetOf(PageTab.comments), closeTo(150, 1e-9));
        scroll(PageTab.intro).jumpTo(0);
        expect(collapse.height, closeTo(big, 1e-9));
        expect(tabs.offsetOf(PageTab.comments), closeTo(0, 1e-9), reason: 'back up with the box');
        await showComments(tester);
        expect(top(tester, '评论 0') + bar, closeTo(big, 0.01));

        scroll(PageTab.comments).jumpTo(150);
        await showIntro(tester);
        scroll(PageTab.intro).jumpTo(300);
        expect(tabs.offsetOf(PageTab.comments), greaterThan(150));
        scroll(PageTab.intro).jumpTo(0);
        expect(tabs.offsetOf(PageTab.comments), closeTo(150, 1e-9), reason: 'it was read there');
        await showComments(tester);
        expect(collapse.height, closeTo(big, 1e-9));
      });
    }

    for (final (name, video) in [('3:4', upright), ('landscape', (width: 1920, height: 1080))]) {
      testWidgets('$name: 继续播放 brings 评论 back up with the box once it has grown, so a swipe keeps the height', (
        tester,
      ) async {
        session.videoShape = video;
        collapse
          ..session = session
          ..width = 440;
        await host(tester);
        final big = collapse.height;
        collapse.paused = true;
        scroll(PageTab.intro).jumpTo(150);
        expect(tabs.offsetOf(PageTab.comments), closeTo(150, 1e-9));

        tabs.scrollToTop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));
        collapse.paused = false;
        await tester.pumpAndSettle();
        expect(collapse.height, closeTo(big, 1e-9));
        expect(tabs.offsetOf(PageTab.comments), closeTo(0, 1e-9));
        tabs.pager.jumpTo(220);
        await tester.pump();
        expect(collapse.height, closeTo(big, 1e-9), reason: 'mid-swipe');
      });
    }

    for (final (name, video) in [('3:4', upright), ('landscape', (width: 1920, height: 1080))]) {
      testWidgets('$name: a finger swipe begun while the box grows back after 继续播放 lands on 评论 in step', (
        tester,
      ) async {
        session.videoShape = video;
        collapse
          ..session = session
          ..width = 440;
        await host(tester);
        collapse.paused = true;
        scroll(PageTab.intro).jumpTo(150);

        tabs.scrollToTop();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 32));
        collapse.paused = false;
        await tester.pump(const Duration(milliseconds: 100));
        await tester.timedDrag(
          find.byKey(const ValueKey('page-tabs')),
          const Offset(-300, 0),
          const Duration(milliseconds: 120),
        );
        final intro = tabs.offsetOf(PageTab.intro);
        await tester.pumpAndSettle();
        expect(tabs.selected, PageTab.comments);
        expect(tabs.offsetOf(PageTab.intro), closeTo(intro, 0.01), reason: '简介 stays where the finger stopped it');
        expect(top(tester, '评论 0') + bar, closeTo(collapse.height, 0.01), reason: 'riding the box, none hidden');
        final height = collapse.height;
        tabs.pager.jumpTo(220);
        await tester.pump();
        expect(collapse.height, closeTo(height, 1e-9), reason: 'mid-swipe back');
      });
    }

    testWidgets('landscape: played again where it was paused, 评论 comes back to its top under the 16:9 box', (
      tester,
    ) async {
      session.videoShape = (width: 1920, height: 1080);
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      collapse.paused = true;
      scroll(PageTab.intro).jumpTo(150);
      collapse.paused = false;
      await tester.pumpAndSettle();
      expect(collapse.height, full);
      expect(tabs.offsetOf(PageTab.comments), closeTo(0, 1e-9));
      await showComments(tester);
      expect(top(tester, '评论 0') + bar, closeTo(full, 0.01));
    });

    testWidgets('after the end screen\'s 重播, 评论 is in step with the 16:9 box again, so a swipe keeps it', (
      tester,
    ) async {
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      await host(tester);
      await showComments(tester);
      await showIntro(tester);
      scroll(PageTab.intro).jumpTo(600);
      expect(tabs.offsetOf(PageTab.comments), closeTo(tall - full, 1e-9));
      shaped(ended: true);
      await tester.pumpAndSettle();
      shaped();
      await tester.pumpAndSettle();
      expect(collapse.height, closeTo(full, 1e-9));
      expect(tabs.offsetOf(PageTab.comments), closeTo(tall - full, 1e-9));
      tabs.pager.jumpTo(220);
      await tester.pump();
      expect(collapse.height, closeTo(full, 1e-9), reason: 'mid-swipe');
    });

    testWidgets('a lead goes with its list: the next video\'s 评论 shrinks the box from its own top', (tester) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      session.videoShape = upright;
      collapse
        ..session = session
        ..width = 440;
      Future<void> pump(String comments) => tester.pumpWidget(
        MaterialApp(
          home: CollapseReserve(
            collapse: collapse,
            child: PageTabs(controller: tabs, intro: list('简介'), comments: list(comments)),
          ),
        ),
      );
      await pump('评论');
      await showComments(tester);
      scroll(PageTab.comments).jumpTo(2000);
      await showIntro(tester);
      scroll(PageTab.intro).jumpTo(100);
      await showComments(tester);
      expect(collapse.height, closeTo(tall - 100, 1e-9));

      await pump('评论 next');
      expect(tabs.offsetOf(PageTab.comments), 0);
      scroll(PageTab.comments).jumpTo(12);
      expect(collapse.height, closeTo(tall - 12, 1e-9));
    });

    for (final (name, video, paused) in [
      ('3:4', upright, false),
      ('3:4', upright, true),
      ('landscape', (width: 1920, height: 1080), true),
    ]) {
      testWidgets('$name, ${paused ? 'paused' : 'playing'}: 评论 at the very end of its list takes the small box 简介 '
          'gave it, though it can scroll no further, keeps its place, and grows as it scrolls back up', (tester) async {
        session.videoShape = video;
        collapse
          ..session = session
          ..width = 440;
        await host(tester);
        if (paused) collapse.paused = true;
        await showComments(tester);
        final end = scroll(PageTab.comments).position.maxScrollExtent;
        scroll(PageTab.comments).jumpTo(end);
        await showIntro(tester);
        scroll(PageTab.intro).jumpTo(0);
        final big = collapse.height;
        scroll(PageTab.intro).jumpTo(2000);
        final small = collapse.height;
        expect(small, lessThan(big - 100));
        expect(tabs.offsetOf(PageTab.comments), closeTo(end, 1e-9));

        await showComments(tester);
        expect(collapse.height, closeTo(small, 1e-9), reason: 'not back to $big');
        expect(tabs.offsetOf(PageTab.comments), closeTo(end, 1e-9));
        scroll(PageTab.comments).jumpTo(end - 10);
        expect(collapse.height, closeTo(small + 10, 1e-9));
      });
    }

    for (final (name, video) in [
      ('3:4', upright),
      ('9:16', (width: 1080, height: 1920)),
      ('landscape', (width: 1920, height: 1080)),
    ]) {
      for (final paused in [false, true]) {
        testWidgets('$name, ${paused ? 'paused' : 'playing'}: flung at the phone\'s speed, switching tabs either way '
            'keeps the height the scrolled tab gave the box, and the tab switched to keeps its content (30)', (
          tester,
        ) async {
          tester.view.physicalSize = const Size(440, 956);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          session.videoShape = video;
          collapse
            ..session = session
            ..width = 440;
          const physics = BouncingScrollPhysics();
          await tester.pumpWidget(
            MaterialApp(
              home: CollapseReserve(
                collapse: collapse,
                child: PageTabs(
                  controller: tabs,
                  intro: list('简介', physics: physics),
                  comments: list('评论', physics: physics),
                ),
              ),
            ),
          );
          if (paused) collapse.paused = true;

          Future<void> fling(PageTab tab, double by) async {
            final shown = find.byKey(PageStorageKey(tab == PageTab.intro ? '简介' : '评论'));
            await tester.fling(shown, Offset(0, by), 1500);
            await tester.pumpAndSettle();
          }

          Future<void> switchTo(PageTab tab, String step) async {
            final height = collapse.height;
            final other = tabs.offsetOf(tab);
            tabs.select(tab);
            for (var i = 0; i < 20; i++) {
              await tester.pump(const Duration(milliseconds: 16));
              expect(collapse.height, closeTo(height, 0.01), reason: '$step, frame $i');
            }
            await tester.pumpAndSettle();
            expect(collapse.height, closeTo(height, 0.01), reason: step);
            if (other > tabs.offsetOf(tab) + 0.01) fail('$step: the tab switched to moved its content up');
          }

          await fling(PageTab.intro, -300);
          await switchTo(PageTab.comments, '简介 flung down, to 评论');
          await fling(PageTab.comments, 200);
          await switchTo(PageTab.intro, '评论 flung back up, to 简介');
          await fling(PageTab.intro, 150);
          await switchTo(PageTab.comments, '简介 flung back up, to 评论');
          await fling(PageTab.comments, -300);
          await switchTo(PageTab.intro, '评论 flung down, to 简介');
          await fling(PageTab.intro, 2000);
          await fling(PageTab.intro, 2000);
          await switchTo(PageTab.comments, '简介 back at its top, to 评论');
        });
      }
    }
  });

  group('the bar (11, 12)', () {
    late List<String> calls;

    setUp(() => calls = []);

    Future<void> show(WidgetTester tester, double progress, {bool still = false}) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final height = full - progress * reserve;
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(size: const Size(440, 956), disableAnimations: still),
            child: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: 440,
                height: height,
                child: CollapsedPlayerBar(
                  progress: progress,
                  onResume: () => calls.add('resume'),
                  onBack: () => calls.add('back'),
                  onMore: () => calls.add('more'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(CollapseTheme.controlsFade);
    }

    double opacityOf(WidgetTester tester, Finder finder) =>
        tester.widget<AnimatedOpacity>(find.ancestor(of: finder, matching: find.byType(AnimatedOpacity)).first).opacity;

    Color shade(WidgetTester tester) => tester
        .widget<ColoredBox>(
          find.descendant(of: find.byKey(const ValueKey('collapse-resume')), matching: find.byType(ColoredBox)),
        )
        .color;

    double labelOpacity(WidgetTester tester) => tester
        .widget<Opacity>(
          find.descendant(of: find.byKey(const ValueKey('collapse-label')), matching: find.byType(Opacity)),
        )
        .opacity;

    testWidgets('mid-shrink (11): the video darkens a share of the way and ▶ 继续播放 fades in at the bar\'s place; no '
        '‹ or ⋮ yet', (tester) async {
      await show(tester, 0.45);
      expect(shade(tester).a, closeTo(CollapseTheme.shade.a * 0.45, 1e-3));
      expect(labelOpacity(tester), closeTo(0.72, 1e-9));
      final label = tester.getRect(find.text('继续播放'));
      expect(
        label.center.dy,
        closeTo(bar / 2 - CollapseTheme.rowLift, 0.5),
        reason: 'at the top, where the bar will be',
      );
      expect(opacityOf(tester, find.byKey(const ValueKey('collapse-back'))), 0);
      expect(opacityOf(tester, find.byKey(const ValueKey('collapse-more'))), 0);
      await show(tester, 0.8);
      expect(labelOpacity(tester), 1, reason: 'fully in before the end of the way');
    });

    testWidgets('the bar (12): ‹ at 17 pt, ▶ 继续播放 16 pt in the middle, ⋮ at the right, all 2.5 px above the middle', (
      tester,
    ) async {
      await show(tester, 1);
      expect(shade(tester), CollapseTheme.shade);
      expect(opacityOf(tester, find.byKey(const ValueKey('collapse-back'))), 1);
      expect(opacityOf(tester, find.byKey(const ValueKey('collapse-more'))), 1);
      const middle = bar / 2 - CollapseTheme.rowLift;
      final back = tester.getRect(find.byType(BackGlyph));
      expect(back.left, closeTo(CollapseTheme.backLeft, 0.01));
      expect(back.width, closeTo(CollapseTheme.backGlyphWidth, 0.01));
      expect(back.height, closeTo(CollapseTheme.backGlyphHeight, 0.01));
      expect(back.center.dy, closeTo(middle, 0.01));
      final more = tester.getRect(find.byType(MoreDots));
      expect(more.right, closeTo(440 - CollapseTheme.moreRight, 0.01));
      expect(more.center.dy, closeTo(middle, 0.01));
      final label = find.text('继续播放');
      expect(tester.widget<Text>(label).style!.fontSize, CollapseTheme.labelText);
      final play = tester.getRect(
        find.descendant(of: find.byKey(const ValueKey('collapse-label')), matching: find.byType(CustomPaint)).first,
      );
      expect(play.width, closeTo(CollapseTheme.playGlyphWidth, 0.01));
      expect(play.height, closeTo(CollapseTheme.playGlyphHeight, 0.01));
      expect(tester.getRect(label).left - play.right, closeTo(CollapseTheme.labelGap, 0.01));
      expect(
        (play.left + tester.getRect(label).right) / 2,
        closeTo(220 + CollapseTheme.labelShift, 0.01),
        reason: '12 sets the pair right of the middle',
      );
      expect(play.center.dy, closeTo(middle, 0.01));
    });

    testWidgets('any tap resumes, the corners included until they show; then ‹ goes back and ⋮ opens ⋮', (
      tester,
    ) async {
      await show(tester, 0.5);
      await tester.tapAt(const Offset(220, 100));
      await tester.tapAt(const Offset(CollapseTheme.backLeft + 4, bar / 2));
      await tester.tapAt(const Offset(440 - CollapseTheme.moreRight, bar / 2));
      expect(calls, ['resume', 'resume', 'resume']);

      calls.clear();
      await show(tester, 1);
      await tester.tap(find.byKey(const ValueKey('collapse-back')));
      await tester.tap(find.byKey(const ValueKey('collapse-more')));
      await tester.tapAt(const Offset(220, 20));
      expect(calls, ['back', 'more', 'resume']);
    });

    testWidgets('every part answers an accessibility press; the corners only once they show', (tester) async {
      final handle = tester.ensureSemantics();
      await show(tester, 0.5);
      expect(find.semantics.byLabel('返回'), findsNothing);
      expect(find.semantics.byLabel('更多'), findsNothing);
      tester.semantics.tap(find.semantics.byLabel('继续播放'));
      await show(tester, 1);
      tester.semantics.tap(find.semantics.byLabel('返回'));
      tester.semantics.tap(find.semantics.byLabel('更多'));
      tester.semantics.tap(find.semantics.byLabel('继续播放'));
      expect(calls, ['resume', 'back', 'more', 'resume']);
      handle.dispose();
    });

    testWidgets('with Reduce Motion ‹ and ⋮ simply appear', (tester) async {
      await show(tester, 1, still: true);
      final fade = tester.widget<AnimatedOpacity>(
        find.ancestor(of: find.byKey(const ValueKey('collapse-back')), matching: find.byType(AnimatedOpacity)).first,
      );
      expect(fade.duration, Duration.zero);
    });
  });
}

import 'dart:async';

import 'package:bili_core/api.dart' show Chapter;
import 'package:bili_core/devlog.dart';
import 'package:bili_core/logic.dart';
import 'package:bilifast/app/swipe_back_route.dart';
import 'package:bilifast/device/device_controls.dart';
import 'package:bilifast/device/orientation.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player_ui/chrome_state.dart';
import 'package:bilifast/player_ui/panels/panel_controller.dart';
import 'package:bilifast/player_ui/player_gestures.dart';
import 'package:bilifast/player_ui/player_hud.dart';
import 'package:bilifast/player_ui/player_ui.dart';
import 'package:bilifast/player_ui/speed_lock.dart';
import 'package:bilifast/video/collapsing_player.dart';
import 'package:bilifast/video/story/story_drag.dart';
import 'package:bilifast/video/story/story_feed.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player_session.dart';

/// Brightness and volume kept in memory, with every level the gestures set.
final class RecordingDevice implements DeviceControls {
  double brightnessLevel = 0.5;
  double volumeLevel = 0.5;
  final sets = <String>[];
  final hardware = StreamController<double>.broadcast(sync: true);

  /// The hidden volume view put up ('enter') and taken down ('leave').
  final views = <String>[];

  /// Thrown by the reads, or by the sets once recorded, while set.
  Object? readError;
  Object? setError;

  @override
  Future<double> brightness() async {
    if (readError case final error?) throw error;
    return brightnessLevel;
  }

  @override
  Future<void> setBrightness(double value) async {
    sets.add('brightness $value');
    if (setError case final error?) throw error;
    brightnessLevel = value;
  }

  @override
  Future<double> volume() async {
    if (readError case final error?) throw error;
    return volumeLevel;
  }

  @override
  Future<void> setVolume(double value) async {
    sets.add('volume $value');
    if (setError case final error?) throw error;
    volumeLevel = value;
  }

  @override
  Stream<double> get hardwareVolume => hardware.stream;

  @override
  Future<void> enterFullScreen() async => views.add('enter');

  @override
  Future<void> leaveFullScreen() async => views.add('leave');
}

/// Every call the gesture layer makes on 竖屏's page.
final class RecordingStoryDrag extends StoryDrag {
  final events = <String>[];

  @override
  void start() {
    events.add('start');
    super.start();
  }

  @override
  void update(double delta) {
    events.add('update ${delta.toStringAsFixed(1)}');
    super.update(delta);
  }

  @override
  void end(double velocity) {
    events.add('end');
    lastVelocity = velocity;
    super.end(velocity);
  }

  @override
  void cancel() {
    events.add('cancel');
    super.cancel();
  }

  double? lastVelocity;
}

/// A feed with nothing in it: the gestures only ask whether one is up.
final class EmptyStoryFeed extends StoryFeed {
  @override
  List<StoryEntry> get entries => const [];

  @override
  int get index => 0;

  @override
  bool get loading => false;

  @override
  bool moveNext() => false;

  @override
  bool movePrevious() => false;
}

final class Rig {
  Rig() {
    session.duration.value = 600;
  }

  final session = FakePlayerSession();
  final chrome = ChromeState();
  final panels = PanelController();
  final orientation = OrientationController();
  final device = RecordingDevice();
  final story = ValueNotifier<StoryFeed?>(null);
  final storyDrag = RecordingStoryDrag();
  final speedLock = SpeedLock();
  var backs = 0;
  late final ui = PlayerUi(
    session: session,
    chrome: chrome,
    panels: panels,
    orientation: orientation,
    device: device,
    onBack: () => backs++,
    story: story,
    storyDrag: storyDrag,
    speedLock: speedLock,
  );

  List<String> get calls => session.calls;

  Iterable<String> callsStarting(String prefix) => calls.where((call) => call.startsWith(prefix));

  Widget player({double? height}) => SizedBox(
    height: height,
    child: Stack(
      fit: StackFit.expand,
      children: [
        PlayerGestureLayer(ui: ui),
        PlayerHud(ui: ui),
      ],
    ),
  );

  /// The player across the top of the 800 × 600 test screen, 450 high, as on the page.
  Future<void> mountInline(WidgetTester tester) => tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Align(alignment: Alignment.topCenter, child: player(height: 450)),
    ),
  );

  /// 竖屏, the player filling the upright screen.
  Future<void> mountVertical(WidgetTester tester) {
    orientation.enterVertical();
    return tester.pumpWidget(Directionality(textDirection: TextDirection.ltr, child: player()));
  }

  /// The player filling the screen.
  Future<void> mountFullScreen(WidgetTester tester) {
    orientation.enterLandscape();
    return tester.pumpWidget(Directionality(textDirection: TextDirection.ltr, child: player()));
  }

  Future<void> startAt(WidgetTester tester, double seconds) async {
    session.clock.jump(seconds);
    session.readout.refresh();
    await tester.pump();
  }

  void playing() => session.player.emit(const StatusChanged(PlayerStatus.playing));

  void dispose() {
    chrome.dispose();
    panels.dispose();
    orientation.dispose();
    story.dispose();
    storyDrag.dispose();
    speedLock.dispose();
    unawaited(device.hardware.close());
    session.dispose();
  }
}

/// A thumb's speed: 1500 pt/s, as swipe back is tested.
Duration thumb(double distance) => Duration(milliseconds: (distance / 1.5).round());

/// Where a [thumb] drag of [distance] across the 800 pt player lands on the rig's 600 s video: claimed on its first
/// 25 pt step, the seek counts from the third (20 ms on), so 75 pt of it move nothing.
double thumbSeek(double distance, {double start = 0}) =>
    start + (distance - 75 * distance.sign) / 800 * GestureMath.seekSecondsPerWidth(600);

/// Lets the single tap's window run out.
const _tapSettles = Duration(milliseconds: 300);

const _frame = Duration(milliseconds: 16);

/// Moves [gesture] by [step] [count] times a frame apart, stamped from [from] on so the lift's speed can be read.
Future<Duration> moveFrames(
  WidgetTester tester,
  TestGesture gesture,
  Offset step,
  int count, {
  Duration from = Duration.zero,
}) async {
  var stamp = from;
  for (var i = 0; i < count; i++) {
    stamp += _frame;
    await gesture.moveBy(step, timeStamp: stamp);
    await tester.pump(_frame);
  }
  return stamp;
}

void main() {
  late Rig rig;

  setUp(() => rig = Rig());
  tearDown(() => rig.dispose());

  group('taps', () {
    testWidgets('a tap toggles the controls once the double-tap window has passed', (tester) async {
      await rig.mountInline(tester);
      await tester.tapAt(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 200));
      expect(rig.chrome.visible, isTrue, reason: 'still inside the double-tap window');
      await tester.pump(const Duration(milliseconds: 60));
      expect(rig.chrome.visible, isFalse);

      await tester.tapAt(const Offset(400, 200));
      await tester.pump(_tapSettles);
      expect(rig.chrome.visible, isTrue);
      expect(rig.calls, isEmpty);
    });

    testWidgets('the picture is a button VoiceOver and the test driver can tap, which toggles the controls', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await rig.mountInline(tester);
      expect(
        tester.getSemantics(find.byType(PlayerGestureLayer)),
        isSemantics(label: '视频画面', isButton: true, hasTapAction: true),
      );
      final picture = find.semantics.byLabel('视频画面');
      tester.semantics.tap(picture);
      await tester.pump();
      expect(rig.chrome.visible, isFalse, reason: 'at once, with no double-tap window');
      tester.semantics.tap(picture);
      await tester.pump();
      expect(rig.chrome.visible, isTrue);
      expect(rig.calls, isEmpty);
      semantics.dispose();
    });

    testWidgets('a double tap plays or pauses and shows the controls, without toggling them', (tester) async {
      rig.chrome.hide();
      await rig.mountInline(tester);
      await tester.tapAt(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tapAt(const Offset(410, 205));
      expect(rig.calls, ['togglePlay']);
      expect(rig.chrome.visible, isTrue);
      await tester.pump(_tapSettles);
      expect(rig.chrome.visible, isTrue);
      expect(rig.calls, ['togglePlay']);
    });

    testWidgets('two taps far apart are two single taps', (tester) async {
      await rig.mountInline(tester);
      await tester.tapAt(const Offset(100, 100));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tapAt(const Offset(700, 400));
      expect(rig.chrome.visible, isFalse, reason: 'the first tap fired as the second landed');
      await tester.pump(_tapSettles);
      expect(rig.chrome.visible, isTrue);
      expect(rig.calls, isEmpty);
    });

    testWidgets('a second touch that drags leaves the first tap a single tap', (tester) async {
      await rig.mountInline(tester);
      await tester.tapAt(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.timedDragFrom(const Offset(400, 200), const Offset(150, 0), thumb(150));
      expect(rig.chrome.visible, isFalse);
      expect(rig.callsStarting('commitSeek'), hasLength(1));
      expect(rig.calls, isNot(contains('togglePlay')));
    });
  });

  group('hold', () {
    testWidgets('holding 0.35 s plays at 2× with 倍速中 until the finger lifts', (tester) async {
      rig.playing();
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 330));
      expect(rig.calls, isEmpty);
      await tester.pump(const Duration(milliseconds: 30));
      expect(rig.calls, ['speedUp true']);
      expect(rig.chrome.hud.value, isA<SpeedUpHud>());
      expect(rig.chrome.visible, isFalse);
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('倍速中'), findsOneWidget);

      await gesture.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(rig.callsStarting('scrub'), isEmpty, reason: 'a hold that wanders does not seek');

      await gesture.up();
      expect(rig.calls, ['speedUp true', 'speedUp false']);
      expect(rig.chrome.hud.value, isNull);
      await tester.pump();
      await tester.pump(_tapSettles);
      expect(rig.chrome.visible, isFalse, reason: 'the hold was not also a tap');
      expect(find.text('倍速中'), findsNothing);
    });

    testWidgets('a cancelled hold goes back to the chosen speed', (tester) async {
      rig.playing();
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 400));
      await gesture.cancel();
      expect(rig.calls, ['speedUp true', 'speedUp false']);
      expect(rig.chrome.hud.value, isNull);
      await tester.pump(_tapSettles);
    });

    testWidgets('holding a paused video does nothing', (tester) async {
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 400));
      await gesture.up();
      await tester.pump(_tapSettles);
      expect(rig.calls, isEmpty);
      expect(rig.chrome.hud.value, isNull);
      expect(rig.chrome.visible, isTrue);
    });
  });

  group('竖屏 (118), where the controls stay up', () {
    testWidgets('a tap plays or pauses at once and leaves the controls up', (tester) async {
      await rig.mountVertical(tester);
      await tester.tapAt(const Offset(400, 300));
      expect(rig.calls, ['togglePlay'], reason: 'no double-tap window to wait out');
      expect(rig.chrome.visible, isTrue);
      await tester.pump(_tapSettles);
      expect(rig.calls, ['togglePlay']);
      expect(rig.chrome.visible, isTrue);
    });

    testWidgets('a double tap is two taps, with no action of its own', (tester) async {
      await rig.mountVertical(tester);
      await tester.tapAt(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tapAt(const Offset(405, 305));
      await tester.pump(_tapSettles);
      expect(rig.calls, ['togglePlay', 'togglePlay']);
      expect(rig.chrome.visible, isTrue);
    });

    testWidgets("the picture's accessibility press plays or pauses too", (tester) async {
      final semantics = tester.ensureSemantics();
      await rig.mountVertical(tester);
      tester.semantics.tap(find.semantics.byLabel('视频画面'));
      await tester.pump();
      expect(rig.calls, ['togglePlay']);
      expect(rig.chrome.visible, isTrue);
      semantics.dispose();
    });

    testWidgets('holding still plays at 2×, and leaves the controls up', (tester) async {
      rig.playing();
      await rig.mountVertical(tester);
      final gesture = await tester.startGesture(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 400));
      expect(rig.calls, ['speedUp true']);
      expect(rig.chrome.hud.value, isA<SpeedUpHud>());
      expect(rig.chrome.visible, isTrue);
      await gesture.up();
      await tester.pump(_tapSettles);
      expect(rig.calls, ['speedUp true', 'speedUp false'], reason: 'the hold was not also a tap');
      expect(rig.chrome.visible, isTrue);
    });

    testWidgets('up and down set no brightness or volume: the drag is the swipe between videos', (tester) async {
      await rig.mountVertical(tester);
      await tester.timedDragFrom(const Offset(200, 300), const Offset(0, -150), thumb(150));
      await tester.timedDragFrom(const Offset(600, 300), const Offset(0, 150), thumb(150));
      expect(rig.device.sets, isEmpty);
      expect(rig.device.views, isEmpty);
      expect(rig.chrome.hud.value, isNull);
      expect(rig.storyDrag.events, isEmpty, reason: 'no feed is up');
      expect(rig.calls, isEmpty);
      await tester.pump(_tapSettles);
    });

    testWidgets('landscape keeps its gestures: a tap toggles the controls, a double tap plays', (tester) async {
      await rig.mountFullScreen(tester);
      await tester.tapAt(const Offset(400, 300));
      expect(rig.chrome.visible, isTrue, reason: 'inside the double-tap window');
      await tester.pump(_tapSettles);
      expect(rig.chrome.visible, isFalse);
      expect(rig.calls, isEmpty);
      await tester.tapAt(const Offset(400, 300));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tapAt(const Offset(405, 305));
      await tester.pump(_tapSettles);
      expect(rig.calls, ['togglePlay']);
    });
  });

  group("竖屏's feed: up and down move the page under the finger", () {
    setUp(() => rig.story.value = EmptyStoryFeed());

    testWidgets('a swipe up starts, follows one to one and ends with its speed, upward negative', (tester) async {
      await rig.mountVertical(tester);
      final gesture = await tester.startGesture(const Offset(300, 500));
      final stamp = await moveFrames(tester, gesture, const Offset(0, -20), 6);
      await gesture.up(timeStamp: stamp);
      final events = rig.storyDrag.events;
      expect(events.first, 'start');
      expect(events.last, 'end');
      final travel = events
          .where((event) => event.startsWith('update'))
          .map((event) => double.parse(event.substring(7)))
          .reduce((a, b) => a + b);
      expect(travel, closeTo(-120, 0.1), reason: 'from where the finger landed, the lock distance included');
      expect(rig.storyDrag.lastVelocity, lessThan(-1000), reason: '20 pt a 16 ms frame is 1250 pt/s');
      expect(rig.storyDrag.dragging, isFalse);
      expect(rig.device.sets, isEmpty);
      expect(rig.calls, isEmpty, reason: 'neither a seek nor a tap');
      await tester.pump(_tapSettles);
    });

    testWidgets('a swipe down moves the page the other way', (tester) async {
      await rig.mountVertical(tester);
      await tester.timedDragFrom(const Offset(300, 200), const Offset(0, 150), thumb(150));
      expect(rig.storyDrag.events.first, 'start');
      expect(rig.storyDrag.lastVelocity, greaterThan(0));
      await tester.pump(_tapSettles);
    });

    testWidgets('sideways still seeks and the page stays', (tester) async {
      await rig.mountVertical(tester);
      await tester.timedDragFrom(const Offset(300, 300), const Offset(150, 0), thumb(150));
      expect(rig.callsStarting('commitSeek'), hasLength(1));
      expect(rig.storyDrag.events, isEmpty);
    });

    testWidgets('a tap still plays or pauses', (tester) async {
      await rig.mountVertical(tester);
      await tester.tapAt(const Offset(300, 300));
      expect(rig.calls, ['togglePlay']);
      expect(rig.storyDrag.events, isEmpty);
    });

    testWidgets('a cancelled touch cancels the drag', (tester) async {
      await rig.mountVertical(tester);
      final gesture = await tester.startGesture(const Offset(300, 500));
      await moveFrames(tester, gesture, const Offset(0, -20), 3);
      await gesture.cancel();
      expect(rig.storyDrag.events, containsAllInOrder(['start', 'cancel']));
      expect(rig.storyDrag.offset, 0);
    });

    testWidgets('leaving 竖屏 mid-drag cancels it', (tester) async {
      await rig.mountVertical(tester);
      final gesture = await tester.startGesture(const Offset(300, 500));
      await moveFrames(tester, gesture, const Offset(0, -20), 3);
      rig.orientation.exitToInline();
      await tester.pump();
      expect(rig.storyDrag.events, containsAllInOrder(['start', 'cancel']));
      await gesture.up();
      expect(rig.storyDrag.events.where((event) => event == 'end'), hasLength(1), reason: 'the cancel ended it');
      await tester.pump(_tapSettles);
    });

    testWidgets('the layer going away mid-drag cancels it', (tester) async {
      await rig.mountVertical(tester);
      final gesture = await tester.startGesture(const Offset(300, 500));
      await moveFrames(tester, gesture, const Offset(0, -20), 3);
      await tester.pumpWidget(const SizedBox());
      expect(rig.storyDrag.events, containsAllInOrder(['start', 'cancel']));
      await gesture.up();
    });

    /// 竖屏 with the picture that stays when the layer goes (a video swiped to that failed to open), following the page.
    Widget page({required bool layer}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ListenableBuilder(
            listenable: rig.storyDrag,
            builder: (context, child) => Transform.translate(offset: Offset(0, rig.storyDrag.offset), child: child),
            child: const SizedBox.expand(),
          ),
          if (layer) rig.player(),
        ],
      ),
    );

    testWidgets('the layer going away mid-drag lets the page go back once the tree is unlocked', (tester) async {
      rig.orientation.enterVertical();
      await tester.pumpWidget(page(layer: true));
      final gesture = await tester.startGesture(const Offset(300, 500));
      await moveFrames(tester, gesture, const Offset(0, -20), 3);
      expect(rig.storyDrag.dragging, isTrue);
      await tester.pumpWidget(page(layer: false));
      expect(tester.takeException(), isNull, reason: 'going back moves what follows the page, which rebuilds');
      expect(rig.storyDrag.events, containsAllInOrder(['start', 'cancel']));
      expect(rig.storyDrag.moving, isFalse);
      await gesture.up();
      await tester.pump();
    });

    testWidgets('a drag begun again before the gone layer lets go is not its to cancel', (tester) async {
      rig.orientation.enterVertical();
      await tester.pumpWidget(page(layer: true));
      final gesture = await tester.startGesture(const Offset(300, 500));
      await moveFrames(tester, gesture, const Offset(0, -20), 3);
      // After the frame the layer goes in, before its deferred cancel: another finger takes the page.
      SchedulerBinding.instance.addPostFrameCallback((_) => rig.storyDrag.start());
      await tester.pumpWidget(page(layer: false));
      expect(rig.storyDrag.events.where((event) => event == 'start'), hasLength(2));
      expect(rig.storyDrag.events, isNot(contains('cancel')));
      expect(rig.storyDrag.dragging, isTrue);
      rig.storyDrag.land();
      await gesture.up();
      await tester.pump();
    });

    testWidgets('full screen keeps up and down for brightness and volume', (tester) async {
      await rig.mountFullScreen(tester);
      await tester.timedDragFrom(const Offset(200, 300), const Offset(0, -150), thumb(150));
      expect(rig.device.sets.first, startsWith('brightness'));
      expect(rig.storyDrag.events, isEmpty);
      await tester.pump(_tapSettles);
    });

    testWidgets('the small player keeps them too', (tester) async {
      await rig.mountInline(tester);
      await tester.timedDragFrom(const Offset(600, 200), const Offset(0, 100), thumb(100));
      expect(rig.device.sets.last, startsWith('volume'));
      expect(rig.storyDrag.events, isEmpty);
      await tester.pump(_tapSettles);
    });
  });

  group("竖屏's swipe right from the left edge is its ‹", () {
    testWidgets('flung right, or let go past half the width, it goes back with nothing else from that touch', (
      tester,
    ) async {
      rig.playing();
      await rig.mountVertical(tester);
      await tester.timedDragFrom(const Offset(5, 300), const Offset(150, 0), thumb(150));
      expect(rig.backs, 1, reason: 'short, but faster than a width a second');
      await tester.timedDragFrom(const Offset(10, 300), const Offset(450, 20), const Duration(seconds: 2));
      expect(rig.backs, 2, reason: 'slow, but past half the width');
      await tester.pump(_tapSettles);
      expect(rig.calls, isEmpty, reason: 'no tap, seek or 2×');
      expect(rig.device.sets, isEmpty);
      expect(rig.chrome.hud.value, isNull);
      expect(rig.chrome.visible, isTrue);
    });

    testWidgets('a short swipe at half a width a second does nothing', (tester) async {
      await rig.mountVertical(tester);
      await tester.timedDragFrom(const Offset(5, 300), const Offset(150, 0), const Duration(milliseconds: 375));
      await tester.pump(_tapSettles);
      expect(rig.backs, 0);
      expect(rig.calls, isEmpty);
    });

    testWidgets('past half but flung back left, it stays, as a route does', (tester) async {
      await rig.mountVertical(tester);
      final gesture = await tester.startGesture(const Offset(5, 300));
      var stamp = await moveFrames(tester, gesture, const Offset(10, 0), 60);
      stamp = await moveFrames(tester, gesture, const Offset(-20, 0), 6, from: stamp);
      await gesture.up(timeStamp: stamp);
      await tester.pump(_tapSettles);
      expect(rig.backs, 0, reason: 'let go 480 pt in, moving left at 1250 pt/s');
      expect(rig.calls, isEmpty);
    });

    testWidgets('one that ends up mostly vertical does nothing, however fast', (tester) async {
      await rig.mountVertical(tester);
      final gesture = await tester.startGesture(const Offset(5, 100));
      var stamp = await moveFrames(tester, gesture, const Offset(20, 0), 1);
      stamp = await moveFrames(tester, gesture, const Offset(15, 16), 30, from: stamp);
      await gesture.up(timeStamp: stamp);
      await tester.pump(_tapSettles);
      expect(rig.backs, 0);
      expect(rig.calls, isEmpty);
      expect(rig.device.sets, isEmpty, reason: 'nor a brightness drag');
    });

    testWidgets('up, down or left from the edge does nothing', (tester) async {
      await rig.mountVertical(tester);
      await tester.timedDragFrom(const Offset(5, 150), const Offset(0, 300), thumb(300));
      await tester.timedDragFrom(const Offset(5, 450), const Offset(0, -300), thumb(300));
      await tester.timedDragFrom(const Offset(19, 300), const Offset(-15, 0), const Duration(milliseconds: 100));
      await tester.pump(_tapSettles);
      expect(rig.backs, 0);
      expect(rig.calls, isEmpty);
      expect(rig.device.sets, isEmpty);
      expect(rig.chrome.hud.value, isNull);
    });

    testWidgets('a hold on the edge plays no 2×, and the swipe after it still goes back', (tester) async {
      rig.playing();
      await rig.mountVertical(tester);
      final gesture = await tester.startGesture(const Offset(5, 300));
      await tester.pump(const Duration(milliseconds: 400));
      expect(rig.calls, isEmpty);
      final stamp = await moveFrames(tester, gesture, const Offset(20, 0), 10, from: const Duration(milliseconds: 400));
      await gesture.up(timeStamp: stamp);
      await tester.pump(_tapSettles);
      expect(rig.backs, 1);
      expect(rig.calls, isEmpty);
      expect(rig.chrome.hud.value, isNull);
    });

    testWidgets('a tap on the edge does nothing', (tester) async {
      await rig.mountVertical(tester);
      await tester.tapAt(const Offset(5, 300));
      await tester.pump(_tapSettles);
      expect(rig.backs, 0);
      expect(rig.calls, isEmpty);
    });

    testWidgets('a left padding wider than the strip widens it, and the seek stays out of it', (tester) async {
      rig.orientation.enterVertical();
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(800, 600), padding: EdgeInsets.only(left: 44)),
          child: Directionality(textDirection: TextDirection.ltr, child: rig.player()),
        ),
      );
      await tester.timedDragFrom(const Offset(35, 300), const Offset(300, 0), thumb(300));
      await tester.tapAt(const Offset(35, 300));
      await tester.pump(_tapSettles);
      expect(rig.backs, 1);
      expect(rig.calls, isEmpty);
    });

    testWidgets('starting 40 pt in, the drag seeks and nothing goes back', (tester) async {
      await rig.mountVertical(tester);
      await tester.timedDragFrom(const Offset(40, 300), const Offset(300, 0), thumb(300));
      expect(rig.calls.last, 'commitSeek ${thumbSeek(300)}');
      expect(rig.backs, 0);
    });

    testWidgets("landscape's left edge stays the system's: the same swipe does nothing", (tester) async {
      await rig.mountFullScreen(tester);
      await tester.timedDragFrom(const Offset(5, 300), const Offset(450, 0), thumb(450));
      await tester.pump(_tapSettles);
      expect(rig.backs, 0);
      expect(rig.calls, isEmpty);
    });

    testWidgets('a swipe let go after the page left 竖屏 does nothing', (tester) async {
      await rig.mountVertical(tester);
      final gesture = await tester.startGesture(const Offset(5, 300));
      var stamp = await moveFrames(tester, gesture, const Offset(20, 0), 5);
      rig.orientation.exitToInline();
      await tester.pump();
      stamp = await moveFrames(tester, gesture, const Offset(20, 0), 5, from: stamp);
      await gesture.up(timeStamp: stamp);
      await tester.pump(_tapSettles);
      expect(rig.backs, 0);
      expect(rig.calls, isEmpty);
    });

    testWidgets("over a page whose PopScope holds, the swipe is the player's ‹ and the page stays", (tester) async {
      rig.orientation.enterVertical();
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    SwipeBackPageRoute<void>(
                      builder: (_) => PopScope<Object?>(
                        canPop: false,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            rig.player(),
                            const Positioned(top: 0, right: 0, child: Text('简介')),
                          ],
                        ),
                      ),
                    ),
                  ),
                  child: const Text('首页'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('首页'));
      await tester.pumpAndSettle();
      await tester.timedDragFrom(const Offset(5, 300), const Offset(300, 0), thumb(300));
      await tester.pumpAndSettle();
      expect(rig.backs, 1);
      expect(find.text('简介'), findsOneWidget);
      expect(rig.calls, isEmpty);
    });
  });

  group('hold haptics', () {
    late List<Object?> haptics;

    setUp(() {
      haptics = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'HapticFeedback.vibrate') haptics.add(call.arguments);
          return null;
        },
      );
    });

    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    testWidgets('a medium impact when the speed-up starts and another when the finger lifts', (tester) async {
      rig.playing();
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 330));
      expect(haptics, isEmpty, reason: 'not before the hold counts');
      await tester.pump(const Duration(milliseconds: 30));
      expect(haptics, ['HapticFeedbackType.mediumImpact']);
      await tester.pump(const Duration(milliseconds: 500));
      expect(haptics, hasLength(1), reason: 'once per hold, not per frame');
      await gesture.up();
      expect(haptics, ['HapticFeedbackType.mediumImpact', 'HapticFeedbackType.mediumImpact']);
      await tester.pump(_tapSettles);
    });

    testWidgets('a cancelled hold ends with one impact', (tester) async {
      rig.playing();
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 400));
      await gesture.cancel();
      await tester.pump(_tapSettles);
      expect(haptics, hasLength(2));
    });

    testWidgets('a hold on a paused video, a short press, a tap and a drag give none', (tester) async {
      await rig.mountInline(tester);
      var gesture = await tester.startGesture(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 400));
      await gesture.up();
      await tester.pump(_tapSettles);

      rig.playing();
      await tester.pump();
      gesture = await tester.startGesture(const Offset(400, 200));
      await tester.pump(const Duration(milliseconds: 300));
      await gesture.up();
      await tester.pump(_tapSettles);

      await tester.tapAt(const Offset(400, 200));
      await tester.pump(_tapSettles);

      await tester.timedDragFrom(const Offset(300, 200), const Offset(150, 0), thumb(150));
      await tester.pump(_tapSettles);

      expect(rig.callsStarting('speedUp'), isEmpty);
      expect(haptics, isEmpty);
    });
  });

  group("a seek across a chapter's dot", () {
    const tick = 'HapticFeedbackType.selectionClick';
    late List<Object?> haptics;

    setUp(() {
      haptics = [];
      rig.session.chapters = const [
        Chapter(from: 0, to: 60, title: '开场'),
        Chapter(from: 60, to: 120, title: '正片'),
        Chapter(from: 120, to: 600, title: '结尾'),
      ];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'HapticFeedback.vibrate') haptics.add(call.arguments);
          return null;
        },
      );
    });

    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    /// A drag from 50 s whose seek has begun counting: 20 pt a frame, counted from the third step.
    Future<(TestGesture, Duration)> counting(WidgetTester tester) async {
      await rig.startAt(tester, 50);
      final gesture = await tester.startGesture(const Offset(100, 200));
      final stamp = await moveFrames(tester, gesture, const Offset(20, 0), 3);
      expect(rig.calls.last, 'scrub 50.0');
      return (gesture, stamp);
    }

    testWidgets('ticks the hand once each way, and not when it lifts', (tester) async {
      await rig.mountInline(tester);
      final (gesture, from) = await counting(tester);
      // 20 pt of the 800 pt player is 3.4 s of the 600 s video: the third step passes 60 s.
      var stamp = await moveFrames(tester, gesture, const Offset(20, 0), 2, from: from);
      expect(haptics, isEmpty);
      stamp = await moveFrames(tester, gesture, const Offset(20, 0), 2, from: stamp);
      expect(haptics, [tick]);
      stamp = await moveFrames(tester, gesture, const Offset(-20, 0), 4, from: stamp);
      expect(rig.calls.last, 'scrub 50.0');
      expect(haptics, [tick, tick]);
      await gesture.up();
      expect(rig.callsStarting('commitSeek'), hasLength(1));
      expect(haptics, hasLength(2));
      await tester.pump(_tapSettles);
    });

    testWidgets('several dots in one move tick once', (tester) async {
      rig.session.chapters = const [
        Chapter(from: 0, to: 60, title: '开场'),
        Chapter(from: 60, to: 70, title: '正片'),
        Chapter(from: 70, to: 600, title: '结尾'),
      ];
      await rig.mountFullScreen(tester);
      final (gesture, stamp) = await counting(tester);
      await gesture.moveBy(const Offset(200, 0), timeStamp: stamp + _frame);
      await tester.pump();
      expect(haptics, [tick]);
      await gesture.up();
      await tester.pump(_tapSettles);
    });

    testWidgets("a finger jittering on a dot ticks once, and leaving it back past the picture's 1 pt ticks again", (
      tester,
    ) async {
      await rig.mountInline(tester);
      double scrubbed() => double.parse(rig.callsStarting('scrub').last.substring('scrub '.length));
      final (gesture, from) = await counting(tester);
      // 136.95 s per 800 pt: 0.17 s a point.
      var stamp = await moveFrames(tester, gesture, const Offset(20, 0), 3, from: from);
      expect(scrubbed(), greaterThan(60));
      expect(haptics, [tick]);
      stamp = await moveFrames(tester, gesture, const Offset(-1.5, 0), 1, from: stamp);
      expect(scrubbed(), closeTo(60, 0.05));
      for (final step in [-0.3, 0.4, -0.4, 0.4, -0.4]) {
        stamp = await moveFrames(tester, gesture, Offset(step, 0), 1, from: stamp);
      }
      expect(scrubbed(), lessThan(60), reason: 'back and forth across 60 s, within a point of it');
      expect(haptics, [tick]);
      await moveFrames(tester, gesture, const Offset(-6, 0), 1, from: stamp);
      expect(scrubbed(), lessThan(59));
      expect(haptics, [tick, tick]);
      await gesture.up();
      expect(haptics, hasLength(2));
      await tester.pump(_tapSettles);
    });

    testWidgets('no tick within a chapter, with 章节进度条 off, or without chapters', (tester) async {
      await rig.mountInline(tester);
      Future<void> across(double start, double by) async {
        await rig.startAt(tester, start);
        final gesture = await tester.startGesture(const Offset(100, 200));
        final stamp = await moveFrames(tester, gesture, const Offset(20, 0), 3);
        await moveFrames(tester, gesture, Offset(by / 4, 0), 4, from: stamp);
        await gesture.up();
        await tester.pump(_tapSettles);
      }

      await across(70, 200);
      expect(rig.callsStarting('commitSeek').last, startsWith('commitSeek 104.'));

      rig.session.chapterBar = false;
      await across(50, 200);
      rig.session.chapterBar = true;
      rig.session.chapters = const [];
      await across(50, 200);
      expect(rig.callsStarting('commitSeek'), hasLength(3));
      expect(haptics, isEmpty);
    });

    testWidgets("the iPad's picture ticks nothing: its bar keeps the dark ticks", (tester) async {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(size: Size(834, 1194)),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Align(alignment: Alignment.topCenter, child: rig.player(height: 450)),
          ),
        ),
      );
      final (gesture, stamp) = await counting(tester);
      await moveFrames(tester, gesture, const Offset(20, 0), 4, from: stamp);
      await gesture.up();
      expect(rig.callsStarting('commitSeek'), hasLength(1));
      expect(haptics, isEmpty);
      await tester.pump(_tapSettles);
    });
  });

  group('seek', () {
    testWidgets(
      'a sideways drag at 1500 pt/s seeks a share of the player width that grows with the video, from where it started',
      (tester) async {
        await rig.mountInline(tester);
        await rig.startAt(tester, 100);
        await tester.timedDragFrom(const Offset(600, 200), const Offset(-400, 0), thumb(400));
        expect(rig.callsStarting('scrub'), isNotEmpty);
        expect(rig.calls.last, 'commitSeek ${thumbSeek(-400, start: 100)}');
        expect(rig.calls, isNot(contains('cancelScrub')));
        expect(rig.chrome.hud.value, isNull);
        expect(rig.chrome.visible, isTrue, reason: 'a seek is not a tap');
        await tester.pump(_tapSettles);
      },
    );

    testWidgets('the HUD shows the target while dragging, and seeks clamp to the video', (tester) async {
      rig.session.duration.value = 30;
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(200, 200));
      // 20 pt a frame: claimed on the first step, the seek counts from the third (32 ms on), at 60 pt.
      var stamp = await moveFrames(tester, gesture, const Offset(20, 0), 3);
      expect(rig.calls.last, 'scrub 0.0');
      stamp = await moveFrames(tester, gesture, const Offset(40, 0), 4, from: stamp);
      final target = 160 / 800 * GestureMath.seekSecondsPerWidth(30);
      expect(rig.calls.last, 'scrub $target');
      expect(rig.chrome.hud.value, SeekHud(target: target, duration: 30));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('00:11/00:30'), findsOneWidget);

      await gesture.moveBy(const Offset(500, 0), timeStamp: stamp + _frame);
      await tester.pump();
      expect(rig.calls.last, 'scrub 30.0');
      await gesture.up();
      expect(rig.calls.last, 'commitSeek 30.0');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('00:30/00:30'), findsNothing);
    });

    testWidgets('the drag is claimed past 10 pt, inside the 18 pt slop of taps and scrollers', (tester) async {
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(400, 200));
      await gesture.moveBy(const Offset(9, 0));
      await tester.pump();
      expect(rig.calls, isEmpty);
      await gesture.moveBy(const Offset(3, 0));
      await tester.pump();
      expect(rig.calls.single, 'scrub 0.0', reason: 'nothing counts until 20 ms after the claim');
      await gesture.up();
      await tester.pump(_tapSettles);
      expect(rig.chrome.visible, isTrue);
    });

    testWidgets('a flick lifted within 20 ms of the claim seeks nothing, as in the official app', (tester) async {
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(200, 200));
      await moveFrames(tester, gesture, const Offset(20, 0), 2);
      await gesture.up();
      await tester.pump(_tapSettles);
      expect(rig.calls.last, 'cancelScrub');
      expect(rig.callsStarting('commitSeek'), isEmpty);
      expect(rig.chrome.hud.value, isNull);
    });

    testWidgets('a slow drag loses only the stretch before the count; a fast one more', (tester) async {
      await rig.mountInline(tester);
      // 2 pt a frame (125 pt/s): claimed at 10 pt (80 ms), counting from the first step 20 ms on, at 14 pt.
      var gesture = await tester.startGesture(const Offset(200, 200));
      await moveFrames(tester, gesture, const Offset(2, 0), 57);
      await gesture.up();
      expect(rig.calls.last, 'commitSeek ${100 / 800 * GestureMath.seekSecondsPerWidth(600)}');
      await tester.pump(_tapSettles);

      // 25 pt a frame (1500 pt/s): claimed at 25 pt, counting from 75 pt.
      rig.session.calls.clear();
      gesture = await tester.startGesture(const Offset(200, 200));
      await moveFrames(tester, gesture, const Offset(25, 0), 7);
      await gesture.up();
      expect(rig.calls.last, 'commitSeek ${100 / 800 * GestureMath.seekSecondsPerWidth(600)}');
      await tester.pump(_tapSettles);
    });

    testWidgets('a short wobble is still a tap', (tester) async {
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(400, 200));
      await gesture.moveBy(const Offset(6, 5));
      await gesture.up();
      await tester.pump(_tapSettles);
      expect(rig.calls, isEmpty);
      expect(rig.chrome.visible, isFalse);
    });

    testWidgets('a finger resting mid-drag hints the target; a moving one does not', (tester) async {
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(200, 200));
      final stamp = await moveFrames(tester, gesture, const Offset(20, 0), 5);
      expect(rig.callsStarting('hint'), isEmpty);
      await gesture.moveBy(const Offset(1, 0), timeStamp: stamp + _frame);
      await tester.pump(const Duration(milliseconds: 160));
      // Counted from the third step's 60 pt: 41 pt of the 800 pt player.
      final target = 41 / 800 * GestureMath.seekSecondsPerWidth(600);
      expect(rig.callsStarting('hint'), ['hint $target']);
      await gesture.up();
      expect(rig.calls.last, 'commitSeek $target');
    });

    testWidgets('a cancelled drag cancels the scrub', (tester) async {
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(200, 200));
      await gesture.moveBy(const Offset(100, 0));
      await tester.pump();
      await gesture.cancel();
      expect(rig.calls.last, 'cancelScrub');
      expect(rig.callsStarting('commitSeek'), isEmpty);
      expect(rig.chrome.hud.value, isNull);
    });

    testWidgets('the layer going away mid-drag cancels the scrub', (tester) async {
      await rig.mountInline(tester);
      final gesture = await tester.startGesture(const Offset(200, 200));
      await gesture.moveBy(const Offset(100, 0));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      expect(rig.calls.last, 'cancelScrub');
      expect(rig.chrome.hud.value, isNull);
      await gesture.up();
    });

    testWidgets('nothing seeks before the duration is known', (tester) async {
      rig.session.duration.value = 0;
      await rig.mountInline(tester);
      await tester.timedDragFrom(const Offset(200, 200), const Offset(300, 0), thumb(300));
      expect(rig.calls, isEmpty);
      expect(rig.chrome.hud.value, isNull);
    });
  });

  group('inline', () {
    /// Six moves of [dy] a frame apart, the finger held down after them.
    Future<TestGesture> dragUp(WidgetTester tester, Offset from, {double dy = -25}) async {
      final gesture = await tester.startGesture(from);
      for (var i = 0; i < 6; i++) {
        await gesture.moveBy(Offset(0, dy), timeStamp: Duration(milliseconds: 16 * (i + 1)));
        await tester.pump(const Duration(milliseconds: 16));
      }
      return gesture;
    }

    testWidgets('up on the left half raises the brightness, with its level in the HUD until the finger lifts', (
      tester,
    ) async {
      await rig.mountInline(tester);
      final gesture = await dragUp(tester, const Offset(200, 300));
      // 150 pt of the 450 pt box.
      expect(rig.device.sets.last, 'brightness ${0.5 + 150 / 450}');
      expect(rig.chrome.hud.value, const LevelHud(LevelKind.brightness, 0.5 + 150 / 450));
      expect(find.byKey(const ValueKey('hud-level-brightness')), findsOneWidget);
      expect(rig.device.sets.where((set) => set.startsWith('volume')), isEmpty);
      expect(rig.device.views, isEmpty, reason: 'brightness needs no volume view');
      await gesture.up();
      expect(rig.chrome.hud.value, isNull);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byKey(const ValueKey('hud-level-brightness')), findsNothing);
      expect(rig.calls, isEmpty);
      expect(rig.chrome.visible, isTrue, reason: 'no tap');
    });

    testWidgets('down on the right half lowers the volume, holding the volume view for the drag alone', (tester) async {
      await rig.mountInline(tester);
      final gesture = await dragUp(tester, const Offset(600, 200), dy: 25);
      expect(rig.device.sets.last, 'volume ${0.5 - 150 / 450}');
      expect(rig.chrome.hud.value, const LevelHud(LevelKind.volume, 0.5 - 150 / 450));
      expect(rig.device.views, ['enter']);
      await gesture.up();
      expect(rig.chrome.hud.value, isNull);
      expect(rig.device.views, ['enter', 'leave']);
      expect(rig.device.sets.where((set) => set.startsWith('brightness')), isEmpty);
      await tester.pump(_tapSettles);
    });

    testWidgets('a volume drag cancelled or cut short by the layer going away gives the view back', (tester) async {
      await rig.mountInline(tester);
      final gesture = await dragUp(tester, const Offset(600, 300));
      await gesture.cancel();
      expect(rig.device.views, ['enter', 'leave']);
      expect(rig.chrome.hud.value, isNull);

      final again = await dragUp(tester, const Offset(600, 300));
      await tester.pumpWidget(const SizedBox());
      expect(rig.device.views, ['enter', 'leave', 'enter', 'leave']);
      expect(rig.chrome.hud.value, isNull);
      await again.up();
    });

    testWidgets('turned to full screen mid-drag, the view stays up for full screen', (tester) async {
      await rig.mountInline(tester);
      final gesture = await dragUp(tester, const Offset(600, 300));
      rig.orientation.enterLandscape();
      await gesture.up();
      expect(rig.device.views, ['enter']);
      await tester.pump(_tapSettles);
    });

    testWidgets('the hardware volume buttons show the level for a second', (tester) async {
      await rig.mountInline(tester);
      rig.device.hardware.add(0.3);
      expect(rig.chrome.hud.value, const LevelHud(LevelKind.volume, 0.3));
      await tester.pump(const Duration(milliseconds: 1100));
      expect(rig.chrome.hud.value, isNull);
    });

    testWidgets('a horizontal drag still seeks', (tester) async {
      await rig.mountInline(tester);
      await tester.timedDragFrom(const Offset(200, 300), const Offset(300, 0), thumb(300));
      expect(rig.calls.last, 'commitSeek ${thumbSeek(300)}');
      expect(rig.device.sets, isEmpty);
      expect(rig.device.views, isEmpty);
    });

    testWidgets("under the paused player's shrinking bar, a vertical drag reaches nothing", (tester) async {
      for (final progress in [0.4, 1.0]) {
        var resumes = 0;
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                height: 450,
                // As the page lays them: the bar over the player once it starts to shrink.
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    rig.player(),
                    CollapsedPlayerBar(progress: progress, onResume: () => resumes++, onBack: () {}, onMore: () {}),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.timedDragFrom(const Offset(200, 300), const Offset(0, -150), thumb(150));
        await tester.timedDragFrom(const Offset(600, 300), const Offset(0, 150), thumb(150));
        await tester.pump(_tapSettles);
        expect(rig.device.sets, isEmpty, reason: 'at $progress');
        expect(rig.device.views, isEmpty, reason: 'at $progress');
        expect(rig.chrome.hud.value, isNull, reason: 'at $progress');
        expect(resumes, 0, reason: 'a drag is no tap');
      }
    });

    testWidgets('without a back swipe to leave room for, a drag from the left edge seeks', (tester) async {
      await rig.mountInline(tester);
      await tester.timedDragFrom(const Offset(5, 200), const Offset(300, 0), thumb(300));
      expect(rig.calls.last, 'commitSeek ${thumbSeek(300)}');
      expect(rig.backs, 0, reason: "竖屏's edge swipe only");
    });
  });

  group('over a real route', () {
    Future<void> pushVideoPage(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    SwipeBackPageRoute<void>(
                      builder: (_) => Scaffold(
                        body: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            rig.player(height: 450),
                            const Expanded(child: Text('简介')),
                          ],
                        ),
                      ),
                    ),
                  ),
                  child: const Text('首页'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('首页'));
      await tester.pumpAndSettle();
      expect(find.text('简介'), findsOneWidget);
    }

    testWidgets('an edge swipe on the player goes back', (tester) async {
      await pushVideoPage(tester);
      await tester.timedDragFrom(const Offset(5, 200), const Offset(300, 0), thumb(300));
      await tester.pumpAndSettle();
      expect(find.text('简介'), findsNothing);
      expect(find.text('首页'), findsOneWidget);
      expect(rig.callsStarting('scrub'), isEmpty);
      expect(rig.backs, 0, reason: "the route's own swipe, not the player's ‹");
    });

    testWidgets('a vertical drag from the back swipe strip sets no level', (tester) async {
      await pushVideoPage(tester);
      await tester.timedDragFrom(const Offset(5, 300), const Offset(0, -150), thumb(150));
      await tester.timedDragFrom(const Offset(5, 100), const Offset(0, 150), thumb(150));
      await tester.pumpAndSettle();
      expect(find.text('简介'), findsOneWidget);
      expect(rig.device.sets, isEmpty);
      expect(rig.chrome.hud.value, isNull);

      await tester.timedDragFrom(const Offset(30, 300), const Offset(0, -150), thumb(150));
      expect(rig.device.sets, isNotEmpty, reason: 'just past the strip, the left half is brightness');
      expect(rig.device.sets.every((set) => set.startsWith('brightness')), isTrue);
      await tester.pumpAndSettle();
    });

    testWidgets('a sideways drag in the middle of the player seeks and the page stays', (tester) async {
      await pushVideoPage(tester);
      await tester.timedDragFrom(const Offset(200, 200), const Offset(300, 0), thumb(300));
      await tester.pumpAndSettle();
      expect(find.text('简介'), findsOneWidget);
      expect(rig.calls.last, 'commitSeek ${thumbSeek(300)}');
    });

    testWidgets('just past the back swipe strip, the player seeks', (tester) async {
      await pushVideoPage(tester);
      await tester.timedDragFrom(const Offset(24, 200), const Offset(300, 0), thumb(300));
      await tester.pumpAndSettle();
      expect(find.text('简介'), findsOneWidget);
      expect(rig.calls.last, 'commitSeek ${thumbSeek(300)}');
    });
  });

  group('full screen', () {
    testWidgets('up on the left half raises the brightness, with its level in the HUD', (tester) async {
      await rig.mountFullScreen(tester);
      final gesture = await tester.startGesture(const Offset(200, 400));
      for (var i = 0; i < 6; i++) {
        await gesture.moveBy(const Offset(0, -25), timeStamp: Duration(milliseconds: 16 * (i + 1)));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(rig.device.sets.last, 'brightness 0.75');
      expect(rig.chrome.hud.value, const LevelHud(LevelKind.brightness, 0.75));
      expect(rig.device.sets.where((set) => set.startsWith('volume')), isEmpty);
      await gesture.up();
      expect(rig.chrome.hud.value, isNull);
      expect(rig.calls, isEmpty);
      await tester.pump(_tapSettles);
    });

    testWidgets('down on the right half lowers the volume', (tester) async {
      await rig.mountFullScreen(tester);
      await tester.timedDragFrom(const Offset(600, 200), const Offset(0, 300), thumb(300));
      expect(rig.device.sets.last, 'volume 0.0');
      expect(rig.device.sets.where((set) => set.startsWith('brightness')), isEmpty);
      expect(rig.chrome.hud.value, isNull);
      await tester.pump(_tapSettles);
    });

    testWidgets('a level the device refuses to set clears the HUD and logs once, not once per move', (tester) async {
      final logs = MemorySink();
      Logger.shared.add(logs);
      addTearDown(() => Logger.shared.remove(logs));
      rig.device.setError = StateError('no volume slider');
      await rig.mountFullScreen(tester);
      final gesture = await tester.startGesture(const Offset(600, 400));
      for (var i = 0; i < 6; i++) {
        await gesture.moveBy(const Offset(0, -25), timeStamp: Duration(milliseconds: 16 * (i + 1)));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(rig.chrome.hud.value, isNull);
      expect(rig.device.sets, hasLength(1), reason: 'the drag stops setting after the first failure');
      expect(logs.events.where((event) => event.msg == 'volume gesture failed'), hasLength(1));
      await gesture.up();
      await tester.pump(_tapSettles);
    });

    testWidgets('a level the device cannot read shows nothing and logs once per drag', (tester) async {
      final logs = MemorySink();
      Logger.shared.add(logs);
      addTearDown(() => Logger.shared.remove(logs));
      rig.device.readError = StateError('no screen');
      await rig.mountFullScreen(tester);
      for (var drag = 0; drag < 2; drag++) {
        await tester.timedDragFrom(const Offset(200, 400), const Offset(0, -150), thumb(150));
        await tester.pump(_tapSettles);
      }
      expect(rig.chrome.hud.value, isNull);
      expect(rig.device.sets, isEmpty);
      expect(logs.events.where((event) => event.msg == 'brightness gesture failed'), hasLength(2));
      expect(logs.events.where((event) => event.msg == 'brightness gesture failed').first.level, LogLevel.warn);
    });

    testWidgets('sideways still seeks in full screen', (tester) async {
      await rig.mountFullScreen(tester);
      await tester.timedDragFrom(const Offset(200, 300), const Offset(400, 0), thumb(400));
      expect(rig.calls.last, 'commitSeek ${thumbSeek(400)}');
      expect(rig.device.sets, isEmpty);
    });

    testWidgets('touches within 25 pt of the screen edges are left to the system', (tester) async {
      rig.playing();
      await rig.mountFullScreen(tester);
      for (final (start, offset) in [
        (const Offset(10, 300), const Offset(300, 0)),
        (const Offset(790, 300), const Offset(-300, 0)),
        (const Offset(400, 10), const Offset(0, 300)),
        (const Offset(400, 590), const Offset(0, -300)),
      ]) {
        await tester.timedDragFrom(start, offset, thumb(300));
        await tester.tapAt(start);
        final hold = await tester.startGesture(start);
        await tester.pump(const Duration(milliseconds: 400));
        await hold.up();
        await tester.pump(_tapSettles);
        expect(rig.calls, isEmpty, reason: 'from $start');
        expect(rig.device.sets, isEmpty, reason: 'from $start');
        expect(rig.chrome.visible, isTrue, reason: 'from $start');
        expect(rig.backs, 0, reason: 'from $start');
      }

      await tester.timedDragFrom(const Offset(30, 300), const Offset(300, 0), thumb(300));
      expect(rig.calls.last, 'commitSeek ${thumbSeek(300)}');
    });

    testWidgets('the hardware volume buttons show the level for a second', (tester) async {
      await rig.mountFullScreen(tester);
      rig.device.hardware.add(0.3);
      expect(rig.chrome.hud.value, const LevelHud(LevelKind.volume, 0.3));
      await tester.pump(const Duration(milliseconds: 600));
      rig.device.hardware.add(0.4);
      await tester.pump(const Duration(milliseconds: 600));
      expect(rig.chrome.hud.value, const LevelHud(LevelKind.volume, 0.4), reason: 'each press restarts the second');
      await tester.pump(const Duration(milliseconds: 500));
      expect(rig.chrome.hud.value, isNull);
    });

    testWidgets('the volume drag leaves the volume view to the orientation', (tester) async {
      await rig.mountFullScreen(tester);
      await tester.timedDragFrom(const Offset(600, 200), const Offset(0, 300), thumb(300));
      expect(rig.device.sets.last, 'volume 0.0');
      expect(rig.device.views, isEmpty);
      await tester.pump(_tapSettles);
    });
  });
}

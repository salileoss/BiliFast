import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart' show nearEqual;
import 'package:flutter/widgets.dart';

/// A [PageView] whose pages scroll up and down, turned only by a drag that runs clearly sideways.
///
/// Flutter's own pager claims a drag as soon as it has gone a touch slop across, however far it has gone up or down,
/// so an upward flick that starts on a slant turned the page instead of scrolling the list (GitHub issue 8). Here
/// the view's own drag is off and [SidewaysDragRecognizer] moves its position; the wheel, the keyboard and
/// accessibility scrolling stay the view's.
///
/// A page sliding into place keeps sliding under a new touch, and its list answers at once: a swipe up made before
/// the slide lands scrolls the page coming in (GitHub issue 9), and only a sideways drag takes the pager back.
class SidewaysPager extends StatefulWidget {
  const SidewaysPager({
    super.key,
    this.viewKey,
    required this.controller,
    this.physics,
    this.onPageChanged,
    required List<Widget> this.children,
  }) : itemBuilder = null,
       itemCount = null;

  const SidewaysPager.builder({
    super.key,
    this.viewKey,
    required this.controller,
    this.physics,
    this.onPageChanged,
    required NullableIndexedWidgetBuilder this.itemBuilder,
    this.itemCount,
  }) : children = null;

  /// The [PageView]'s key.
  final Key? viewKey;
  final PageController controller;
  final ScrollPhysics? physics;
  final ValueChanged<int>? onPageChanged;
  final List<Widget>? children;
  final NullableIndexedWidgetBuilder? itemBuilder;
  final int? itemCount;

  @override
  State<SidewaysPager> createState() => _SidewaysPagerState();
}

class _SidewaysPagerState extends State<SidewaysPager> {
  late final _recognizer = SidewaysDragRecognizer(debugOwner: this)
    ..onStart = _start
    ..onUpdate = _update
    ..onEnd = _end
    ..onCancel = _cancel;
  late ScrollBehavior _behaviour;
  Drag? _drag;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _behaviour = ScrollConfiguration.of(context);
    _recognizer
      ..velocityTrackerBuilder = _behaviour.velocityTrackerBuilder(context)
      ..multitouchDragStrategy = _behaviour.getMultitouchDragStrategy(context)
      ..gestureSettings = MediaQuery.maybeGestureSettingsOf(context)
      ..supportedDevices = _behaviour.dragDevices;
  }

  @override
  void dispose() {
    _recognizer.dispose();
    super.dispose();
  }

  /// The view's position while a hand may move it, as [Scrollable] asks its physics before it listens for drags.
  ScrollPosition? _movable() {
    if (!widget.controller.hasClients) return null;
    final position = widget.controller.position;
    if (!position.hasContentDimensions || !position.physics.shouldAcceptUserOffset(position)) return null;
    _recognizer
      ..minFlingDistance = position.physics.minFlingDistance
      ..minFlingVelocity = position.physics.minFlingVelocity
      ..maxFlingVelocity = position.physics.maxFlingVelocity;
    return position;
  }

  void _pointerDown(PointerDownEvent event) {
    if (_movable() != null) _recognizer.addPointer(event);
  }

  void _panZoomStart(PointerPanZoomStartEvent event) {
    if (_movable() != null) _recognizer.addPointerPanZoom(event);
  }

  void _start(DragStartDetails details) {
    if (!widget.controller.hasClients) return;
    _drag = widget.controller.position.drag(details, () => _drag = null);
  }

  void _update(DragUpdateDetails details) => _drag?.update(details);

  void _end(DragEndDetails details) {
    final drag = _drag;
    if (drag == null) return;
    final position = widget.controller.hasClients ? widget.controller.position : null;
    if (position is! ScrollPositionWithSingleContext) {
      drag.end(details);
      return;
    }
    // Flutter keeps a scrollable's children deaf to touches through the settle that follows a drag, and passes that
    // on from whatever came before the settle. A hold doesn't ask for it, so the settle starts from one.
    final velocity = details.primaryVelocity ?? 0;
    position.hold(() {});
    position.goBallistic(axisDirectionIsReversed(position.axisDirection) ? velocity : -velocity);
  }

  void _cancel() => _drag?.cancel();

  @override
  Widget build(BuildContext context) {
    // For this view alone: the lists in its pages keep the inherited behaviour.
    final still = _behaviour.copyWith(scrollbars: false, dragDevices: const <PointerDeviceKind>{});
    final children = widget.children;
    return Listener(
      onPointerDown: _pointerDown,
      onPointerPanZoomStart: _panZoomStart,
      child: children != null
          ? PageView(
              key: widget.viewKey,
              controller: widget.controller,
              physics: widget.physics,
              scrollBehavior: still,
              onPageChanged: widget.onPageChanged,
              children: children,
            )
          : PageView.builder(
              key: widget.viewKey,
              controller: widget.controller,
              physics: widget.physics,
              scrollBehavior: still,
              onPageChanged: widget.onPageChanged,
              itemBuilder: widget.itemBuilder!,
              itemCount: widget.itemCount,
            ),
    );
  }
}

extension SidewaysPagerSlide on PageController {
  /// [animateToPage] for a [SidewaysPager]'s tab tap: the pages keep taking touches while they slide, so a swipe up
  /// before the slide lands scrolls the page coming in, as after a swipe (GitHub issue 9).
  Future<void> slideToPage(int page, {required Duration duration, required Curve curve}) {
    final position = this.position;
    // A view laid out at no width keeps its page for later; only animateToPage reaches that.
    if (position is! ScrollPositionWithSingleContext ||
        !position.hasViewportDimension ||
        position.viewportDimension == 0 ||
        !position.hasPixels) {
      return animateToPage(page, duration: duration, curve: curve);
    }
    // PageView's own page-to-pixels, which it keeps private.
    final extent = position.viewportDimension;
    final to = page * extent * viewportFraction + math.max(0.0, extent * (viewportFraction - 1) / 2);
    if (nearEqual(to, position.pixels, position.physics.toleranceFor(position).distance)) {
      position.jumpTo(to);
      return Future<void>.value();
    }
    final slide = _TouchableSlide(
      position,
      from: position.pixels,
      to: to,
      duration: duration,
      curve: curve,
      vsync: position.context.vsync,
    );
    position.beginActivity(slide);
    return slide.done;
  }
}

/// Flutter's driven scroll keeps the children deaf until it ends, and the settle after it inherits that.
class _TouchableSlide extends DrivenScrollActivity {
  _TouchableSlide(
    super.delegate, {
    required super.from,
    required super.to,
    required super.duration,
    required super.curve,
    required super.vsync,
  });

  @override
  bool get shouldIgnorePointer => false;
}

/// A sideways drag that counts only once it has gone past the slop and over [lean] times as far across as up or
/// down, Android ViewPager's rule. Until then a list under the finger can take the drag; with no list there, the
/// drag still starts only when it is that sideways.
class SidewaysDragRecognizer extends HorizontalDragGestureRecognizer {
  SidewaysDragRecognizer({super.debugOwner}) {
    onlyAcceptDragOnThreshold = true;
  }

  static const lean = 2.0;

  Offset _travel = Offset.zero;
  bool _tracking = false;

  void _begin() {
    if (_tracking) return;
    _tracking = true;
    _travel = Offset.zero;
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _begin();
    super.addAllowedPointer(event);
  }

  @override
  void addAllowedPointerPanZoom(PointerPanZoomStartEvent event) {
    _begin();
    super.addAllowedPointerPanZoom(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) {
      _travel += event.delta;
    } else if (event is PointerPanZoomUpdateEvent) {
      _travel += event.panDelta;
    }
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(PointerDeviceKind pointerDeviceKind, double? deviceTouchSlop) =>
      super.hasSufficientGlobalDistanceToAccept(pointerDeviceKind, deviceTouchSlop) &&
      _travel.dx.abs() > lean * _travel.dy.abs();

  @override
  void didStopTrackingLastPointer(int pointer) {
    _tracking = false;
    super.didStopTrackingLastPointer(pointer);
  }
}

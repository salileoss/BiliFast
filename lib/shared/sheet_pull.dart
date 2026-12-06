import 'package:flutter/widgets.dart';

import 'theme.dart';

/// Whether a sheet let go [pulled] points below its place, [height] tall, moving [velocity] points a second (down
/// positive), closes: flung down fast however short the pull, or let go past half its height unless flung back up.
/// Otherwise it springs back.
bool sheetPullCloses({required double pulled, required double height, required double velocity}) {
  if (velocity >= SheetPullTheme.flingClose) return true;
  if (velocity <= -SheetPullTheme.flingClose) return false;
  return height > 0 && pulled > height * SheetPullTheme.closeShare;
}

/// Hands a sheet's list's pull to the sheet: a drag that begins with a vertical list at its top and pulls down moves
/// the sheet through [onStart], [onUpdate] (points, down positive) and [onEnd] (the let-go's velocity, down positive),
/// the same three its grabber drag calls.
///
/// The lists under it never bounce at their top. A drag that begins further down stops there, and a fling's
/// momentum reaching the top stops there too: neither moves the sheet. While the sheet is below its place the list
/// holds still, so the same finger pushing back up brings the sheet back before the list scrolls; that ends the pull
/// ([onEnd] with no velocity), and the rest of the drag is the list's, its fling included, unless it pulls down from
/// the top again. Horizontal lists, and lists nested in another, are left alone.
class SheetPull extends StatefulWidget {
  const SheetPull({
    super.key,
    required this.onStart,
    required this.onUpdate,
    required this.onEnd,
    this.physics,
    this.depth = 0,
    required this.child,
  });

  final VoidCallback onStart;
  final ValueChanged<double> onUpdate;
  final ValueChanged<double> onEnd;

  /// What the lists do away from their top; null keeps the platform's.
  final ScrollPhysics? physics;

  /// How many scrollables stand between this and the lists it hands over: 1 for lists inside a sideways pager.
  final int depth;

  final Widget child;

  @override
  State<SheetPull> createState() => _SheetPullState();
}

class _SheetPullState extends State<SheetPull> {
  final _pull = _Pull();
  late ScrollBehavior _lists;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _configure();
  }

  @override
  void didUpdateWidget(SheetPull oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.physics != widget.physics) _configure();
  }

  void _configure() {
    final behavior = ScrollConfiguration.of(context);
    // No glow or stretch either: a pull at the top is the sheet's.
    _lists = behavior.copyWith(
      physics: SheetPullPhysics._(pull: _pull, parent: widget.physics ?? behavior.getScrollPhysics(context)),
      overscroll: false,
    );
  }

  bool _scrolled(ScrollNotification notification) {
    if (notification.depth != widget.depth || notification.metrics.axis != Axis.vertical) return false;
    final pull = _pull;
    switch (notification) {
      case ScrollStartNotification(dragDetails: _?, :final metrics):
        pull.armed = metrics.pixels <= metrics.minScrollExtent;
      case OverscrollNotification(:final overscroll, dragDetails: _?) when pull.armed:
        if (!pull.holding) {
          if (overscroll >= 0) return false;
          if (!pull.pulled) {
            pull.pulled = true;
            widget.onStart();
          }
          pull.holding = true;
        }
        final delta = -overscroll;
        if (pull.offset + delta <= 0) {
          widget.onUpdate(-pull.offset);
          // Over here rather than at the lift: a finger that then scrolls the list and lets go moving down must
          // not close the sheet, and the list keeps its own fling and bounce.
          pull
            ..offset = 0
            ..holding = false
            ..pulled = false;
          widget.onEnd(0);
        } else {
          widget.onUpdate(delta);
          pull.offset += delta;
        }
        // An outer sheet's pull, if any, never sees what this one took.
        return true;
      case ScrollEndNotification(:final dragDetails):
        final pulled = pull.pulled;
        pull.reset();
        if (pulled) widget.onEnd(dragDetails?.primaryVelocity ?? 0);
      default:
        break;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) => ScrollConfiguration(
    behavior: _lists,
    child: NotificationListener<ScrollNotification>(onNotification: _scrolled, child: widget.child),
  );
}

/// A sheet that had no drag of its own, given the player's sheets' one: the finger pulls it down by any part that
/// doesn't scroll, or by its list from the list's top ([SheetPull]); let go, it closes through [onClose] by
/// [sheetPullCloses] or springs back over [SheetPullTheme.springBack].
class SheetPullDown extends StatefulWidget {
  const SheetPullDown({
    super.key,
    required this.open,
    required this.onClose,
    this.physics,
    this.depth = 0,
    required this.child,
  });

  /// Whether the sheet is up: opened again, a sheet pulled away starts from its place.
  final bool open;
  final VoidCallback onClose;

  /// As [SheetPull]'s.
  final ScrollPhysics? physics;
  final int depth;

  final Widget child;

  @override
  State<SheetPullDown> createState() => _SheetPullDownState();
}

class _SheetPullDownState extends State<SheetPullDown> with SingleTickerProviderStateMixin {
  final _drag = ValueNotifier<double>(0);
  late final AnimationController _back = AnimationController(vsync: this, duration: SheetPullTheme.springBack);
  double _from = 0;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _back.addListener(() => _drag.value = _from * (1 - Curves.easeOutCubic.transform(_back.value)));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _back.duration = MediaQuery.disableAnimationsOf(context) ? Duration.zero : SheetPullTheme.springBack;
  }

  @override
  void didUpdateWidget(SheetPullDown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.open && !oldWidget.open) {
      _back.stop();
      _drag.value = 0;
      _closing = false;
    }
  }

  @override
  void dispose() {
    _back.dispose();
    _drag.dispose();
    super.dispose();
  }

  void _start() => _back.stop();

  void _update(double delta) {
    if (_closing) return;
    _back.stop();
    _drag.value = (_drag.value + delta).clamp(0.0, double.infinity);
  }

  void _end(double velocity) {
    if (_closing) return;
    if (sheetPullCloses(pulled: _drag.value, height: context.size?.height ?? 0, velocity: velocity)) {
      _closing = true;
      widget.onClose();
      return;
    }
    if (_drag.value <= 0) return;
    _from = _drag.value;
    _back.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
    valueListenable: _drag,
    builder: (context, drag, child) => Transform.translate(offset: Offset(0, drag), child: child),
    child: GestureDetector(
      behavior: HitTestBehavior.translucent,
      // The sheet's own close serves VoiceOver; a drag's scroll actions would move nothing.
      excludeFromSemantics: true,
      onVerticalDragStart: (_) => _start(),
      onVerticalDragUpdate: (details) => _update(details.delta.dy),
      onVerticalDragEnd: (details) => _end(details.primaryVelocity ?? 0),
      onVerticalDragCancel: () => _end(0),
      child: SheetPull(
        onStart: _start,
        onUpdate: _update,
        onEnd: _end,
        physics: widget.physics,
        depth: widget.depth,
        child: widget.child,
      ),
    ),
  );
}

/// Where a list's drag stands with the sheet.
class _Pull {
  /// The drag began with the list at its top, so a pull down there is the sheet's.
  bool armed = false;

  /// The drag has the sheet below its place: its end lets the sheet go.
  bool pulled = false;

  /// The sheet is below its place, so the list holds still and every move is the sheet's.
  bool holding = false;

  /// How far below its place this drag has taken the sheet.
  double offset = 0;

  void reset() {
    armed = false;
    pulled = false;
    holding = false;
    offset = 0;
  }
}

/// A vertical list's physics under a [SheetPull]: it never bounces at its top, so a pull there reaches the sheet as
/// overscroll, it holds still while the sheet is below its place, and it doesn't fling when let go there. Always
/// scrollable, so a short list still hands its pulls over. The rest is [parent]'s.
class SheetPullPhysics extends ScrollPhysics {
  const SheetPullPhysics._({required this._pull, super.parent});

  final _Pull _pull;

  @override
  SheetPullPhysics applyTo(ScrollPhysics? ancestor) => SheetPullPhysics._(pull: _pull, parent: buildParent(ancestor));

  @override
  bool shouldAcceptUserOffset(ScrollMetrics position) =>
      position.axis == Axis.vertical || super.shouldAcceptUserOffset(position);

  @override
  double applyBoundaryConditions(ScrollMetrics position, double value) {
    if (position.axis != Axis.vertical) return super.applyBoundaryConditions(position, value);
    if (_pull.holding) {
      final move = value - position.pixels;
      if (move <= _pull.offset) return move;
      // Pushed up past the sheet's place: the rest scrolls the list in the same frame.
      return _pull.offset + super.applyBoundaryConditions(position, position.pixels + move - _pull.offset);
    }
    if (value < position.pixels && position.pixels <= position.minScrollExtent) return value - position.pixels;
    if (value < position.minScrollExtent && position.minScrollExtent < position.pixels) {
      return value - position.minScrollExtent;
    }
    return super.applyBoundaryConditions(position, value);
  }

  @override
  Simulation? createBallisticSimulation(ScrollMetrics position, double velocity) {
    if (position.axis == Axis.vertical && _pull.pulled) return null;
    return super.createBallisticSimulation(position, velocity);
  }
}

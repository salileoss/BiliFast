import 'dart:async';

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Asks for a list's next page once its end comes within [ahead] of the bottom (a screen when null): one ask at a
/// time, and only while [canAsk], which a list makes false while loading, at its end and after a failure, so a failed
/// page waits for 重试.
///
/// It reads the list's live position after the frame rather than a notification's copy: metrics notifications arrive
/// in a microtask, and a page answered just before one would be judged by the layout from before it landed.
///
/// After an ask it asks again only once the end has moved, the user has scrolled, or [rows] has changed with the end
/// on screen. A page appended past the rows laid out leaves the list's extent where it was until the list is next
/// laid out, and the end would look as near as before it landed. A list whose last row is laid out is laid out again
/// when rows are added, so with the end on screen the extent is current, and a page that left it unchanged, such as
/// one filling a grid's last row or one still short of the screen, asks for the next.
class NearEnd {
  NearEnd({required this.canAsk, required this.ask, this.ahead, this.rows});

  final bool Function() canAsk;
  final Future<void> Function() ask;

  /// How far below the screen the end may be when it asks; null is one screen.
  final double? ahead;

  /// How many rows the list holds; without it only a moved end or a scroll asks again after an ask.
  final int Function()? rows;

  /// The scroll view [listen] last heard from, whose position is the live one.
  ScrollableState? _scrollable;

  /// The position [check] was last given, for a list in a scroll view [listen] doesn't wrap.
  ScrollPosition? _position;

  bool _queued = false;
  bool _asking = false;
  bool _disposed = false;

  /// The position, its max scroll extent and [rows] when the last ask went out; null once it may ask again.
  (ScrollPosition, double, int?)? _askedAt;

  /// The changed [rows] a check last saw. The next check judges them, from a layout made after they were built.
  int? _rowsSeen;

  /// The user has scrolled since the last ask answered.
  bool _scrolled = false;

  /// Watches [scrollView]: scrolling, and its content growing or shrinking without a scroll, as when a page arrives
  /// that still leaves the end on screen.
  Widget listen(Widget scrollView) => NotificationListener<ScrollMetricsNotification>(
    onNotification: (notification) {
      if (notification.depth == 0) _heard(notification.context);
      return false;
    },
    child: NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification.depth != 0) return false;
        if (notification is ScrollUpdateNotification && notification.dragDetails != null) _scrolled = true;
        _heard(notification.context);
        return false;
      },
      child: scrollView,
    ),
  );

  /// Checks after the next frame whether the end is in view, as when a list is unfolded or a tab switched to.
  /// [position] is the list's when it is a section of a scroll view that [listen] doesn't wrap.
  void check({ScrollPosition? position}) {
    if (position != null) _position = position;
    _soon();
  }

  void dispose() {
    _disposed = true;
    _scrollable = null;
    _position = null;
  }

  void _heard(BuildContext? context) {
    if (context?.findAncestorStateOfType<ScrollableState>() case final scrollable?) _scrollable = scrollable;
    _soon();
  }

  void _soon() {
    if (_queued || _disposed) return;
    _queued = true;
    SchedulerBinding.instance
      ..addPostFrameCallback((_) {
        _queued = false;
        _check();
      })
      ..ensureVisualUpdate();
  }

  ScrollPosition? get _live {
    if (_position case final position?) return position;
    final scrollable = _scrollable;
    return scrollable != null && scrollable.mounted ? scrollable.position : null;
  }

  void _check() {
    if (_asking || _disposed || !canAsk()) return;
    final position = _live;
    if (position == null || !position.hasPixels || !position.hasContentDimensions || !position.hasViewportDimension) {
      return;
    }
    // A position given to [check] tells of no drag; its user scroll direction does, while the drag lasts.
    if (position.userScrollDirection != ScrollDirection.idle) _scrolled = true;
    final rows = this.rows?.call();
    if (_askedAt case (final asked, final extent, final askedRows)
        when identical(asked, position) && extent == position.maxScrollExtent && !_scrolled) {
      if (rows == askedRows) return;
      if (rows != _rowsSeen) {
        _rowsSeen = rows;
        _soon();
        return;
      }
      if (position.extentAfter > precisionErrorTolerance) return;
    }
    _askedAt = null;
    if (position.extentAfter > (ahead ?? position.viewportDimension)) return;
    _asking = true;
    _askedAt = (position, position.maxScrollExtent, rows);
    _rowsSeen = null;
    unawaited(
      ask().whenComplete(() {
        _asking = false;
        _scrolled = false;
        // A page that leaves the extent where it was sends no metrics to hear.
        _soon();
      }),
    );
  }
}

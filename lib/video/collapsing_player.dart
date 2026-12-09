import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/widgets.dart';

import '../player_ui/portrait_controls.dart' show BackGlyph, ChromeTap, MoreDots, PlayPausePainter;
import '../shared/theme.dart';
import 'page_details.dart' show PageTab;
import 'page_tabs.dart';
import 'player_box.dart';
import 'player_session.dart';

/// The room each tab's scroll view leaves above its content for the shrinking player. Each tab's list starts with a
/// gap this tall and scrolls with the page's primary scroll controller.
class PlayerReserve extends InheritedWidget {
  const PlayerReserve({super.key, required this.height, required super.child});

  final double height;

  /// 0 outside a video page. Read it in a Builder of the gap's own: it changes every frame of a change of shape, and
  /// whatever reads it rebuilds.
  static double of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<PlayerReserve>()?.height ?? 0;

  @override
  bool updateShouldNotify(PlayerReserve oldWidget) => oldWidget.height != height;
}

/// Room after a tab's content so it can always scroll its reserve away: a short list (评论's first page still out, a
/// few comments) then takes the offset that holds the box at the other tab's height, where it would sit at its top
/// and spring the box back to full (30, the first visit to 评论).
class ReserveRoom extends StatelessWidget {
  const ReserveRoom({super.key});

  @override
  Widget build(BuildContext context) => SliverLayoutBuilder(
    builder: (context, constraints) {
      final room = PlayerReserve.of(context) + constraints.viewportMainAxisExtent - constraints.precedingScrollExtent;
      return SliverToBoxAdapter(child: SizedBox(height: math.max(0, room)));
    },
  );
}

/// [PlayerReserve] at [collapse]'s reserve, following it through a change of shape without rebuilding [child]: only
/// the lists' gaps (each tab reads it in a Builder around its gap) rebuild, in the frame the box changes and their
/// offsets are kept.
class CollapseReserve extends StatelessWidget {
  const CollapseReserve({super.key, required this.collapse, required this.child});

  final CollapsingPlayer collapse;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
    valueListenable: collapse.reserveListenable,
    builder: (context, reserve, child) => PlayerReserve(height: reserve, child: child!),
    child: child,
  );
}

/// The small player's height as the shown tab scrolls (11, 12, 21). Its full height is 16:9, or an upright video's own
/// shape (17) until the end screen takes 16:9 again (18). Playing, an upright video's box gives up its height above
/// 16:9 one for one with the scroll and then stays 16:9 as the tab scrolls under it; paused, it gives up whatever the
/// tab scrolls after the pause, down to the bar, and once it plays it grows back to its playing height. It notifies
/// only when the height or the progress changes.
class CollapsingPlayer extends ChangeNotifier {
  CollapsingPlayer({required this.tabs, required TickerProvider vsync})
    : _grow = AnimationController(vsync: vsync, duration: CollapseTheme.resume),
      _reshape = AnimationController(vsync: vsync, duration: CollapseTheme.reshape) {
    tabs.motion.addListener(_scrolled);
    _grow.addListener(_update);
    _reshape.addListener(_reshaped);
  }

  final PageTabsController tabs;

  /// How much of the paused height is still in the player as it grows back after the pause: 1 as it starts playing,
  /// 0 once it has its playing height.
  final AnimationController _grow;

  /// [full] on its way from [_shapeFrom] to [shape].
  final AnimationController _reshape;
  double _shapeFrom = 0;
  final _shape = ValueNotifier<double>(0);

  /// What [shape] was last taken from.
  ({int width, int height})? _shapeVideo;
  bool _shapeEnded = false;

  int? _retargetFrame;
  bool _applyQueued = false;
  bool _disposed = false;

  /// Each tab's offset when playback paused: the player shrinks only by what is scrolled after it, so a pause halfway
  /// down a tab doesn't snap it to the bar, and switching to a tab scrolled while playing doesn't either.
  final _from = <PageTab, double>{};

  /// How far each tab's content is scrolled past the offset its height is read at. Above 16:9 an upright box's height
  /// comes from the offset alone, so a tab further down than that height asks takes it by its lead and keeps its
  /// content where it is (30); the lead gives way as the tab scrolls back up, or as the box shrinks again.
  final _lead = <PageTab, double>{};

  /// How far [_keepInStep] has scrolled each tab on with the box since the tab last scrolled itself. As the box grows
  /// back the tab goes back up by as much before it holds the height, so what it was carried with doesn't stay hidden
  /// under the box.
  final _stepped = <PageTab, double>{};

  /// Each tab's offset and list as [_scrolled] last saw them, to tell the tab's own scrolling and a new list (the next
  /// video's) from a step.
  final _seen = <PageTab, (double, ScrollPosition?)>{};

  PlayerSession? _session;
  double _width = 0;

  /// 16:9 for the width, below which only the pause shrinks the box.
  double _floor = 0;
  double _full = 0;
  double _height = 0;
  double _progress = 0;
  bool _paused = false;
  final _reserve = ValueNotifier<double>(0);

  /// With Reduce Motion the player grows back and changes shape at once.
  bool still = false;

  /// How tall the bar it shrinks to is: the iPhone's, or the iPad's pink 立即播放 bar (05). Set as the page lays out,
  /// like [width], it notifies nobody.
  double get barHeight => _bar;
  double _bar = CollapseTheme.barHeight;
  set barHeight(double value) {
    if (value == _bar) return;
    _bar = value;
    _reserve.value = reserve;
    _recompute();
  }

  /// The one tab whose scrolling the height follows, whatever the pager shows: the iPad's sideways column scrolls
  /// 简介's controller with no pager around it. Null follows the pager. Set as the page lays out; it notifies nobody.
  PageTab? get only => _only;
  PageTab? _only;
  set only(PageTab? value) {
    if (value == _only) return;
    _only = value;
    _recompute();
  }

  /// An upright video's box is at most this tall for its width: the iPhone's 4:3 (17), the iPad's 16:9. Set as the
  /// page lays out, before [width]; it notifies nobody.
  double get uprightLimit => _limit;
  double _limit = CollapseTheme.uprightLimit;
  set uprightLimit(double value) {
    if (value == _limit) return;
    _limit = value;
    if (_width > 0) _relayout(_width, keepScrolled: true);
  }

  void _recompute() {
    final (height, progress) = _compute();
    _height = height;
    _progress = progress;
  }

  /// The player's full height under the status bar, on its way to a new shape while it changes.
  double get full => _full;

  /// The page's width as it lays out: the box takes its shape for it at once. It notifies nobody.
  set width(double value) {
    if (value == _width) return;
    _relayout(value, keepScrolled: true);
  }

  void _relayout(double width, {required bool keepScrolled}) {
    _width = width;
    _floor = inlinePlayerHeight(width);
    _reshape.stop();
    _shape.value = _shapeFor();
    _shapeFrom = _shape.value;
    if (keepScrolled) {
      _setFull(_shape.value);
    } else {
      _full = _shape.value;
      _reserve.value = reserve;
    }
    _recompute();
  }

  /// The iPad turned between its one column and two, its lists about to be rebuilt for a column [width] wide:
  /// 简介's offset and pause point go with it (inside the reserve in proportion, past it one for one, so the head keeps
  /// its place under the bar), and 评论 keeps its own, which the sideways column has no list for. Sideways the height
  /// follows 简介 alone. It notifies nobody.
  void turn(double width, {required bool sideways}) {
    final was = reserve;
    final intro = tabs.offsetOf(PageTab.intro);
    final comments = tabs.offsetOf(PageTab.comments);
    _relayout(width, keepScrolled: false);
    final now = reserve;
    double carried(double offset) {
      if (offset > was) return offset - was + now;
      return was > 0 ? offset * now / was : offset;
    }

    tabs
      ..carry(PageTab.intro, carried(intro))
      ..carry(PageTab.comments, comments);
    if (_from[PageTab.intro] case final from?) _from[PageTab.intro] = carried(from);
    _only = sideways ? PageTab.intro : null;
    _recompute();
  }

  /// The session whose video shape and end the box follows, changing shape over [CollapseTheme.reshape] once laid
  /// out; null while the page has none. An in-page open keeps the shape the box has until the next video's is known.
  set session(PlayerSession? value) {
    if (identical(value, _session)) return;
    _session?.removeListener(_sessionChanged);
    _session = value;
    value?.addListener(_sessionChanged);
    _sessionChanged();
  }

  /// Loaded, paused and not at the end: only then does scrolling shrink the player past 16:9.
  bool get paused => _paused;
  set paused(bool value) {
    if (value == _paused) return;
    // Every change to the grow notifies, so the pause points and the flag are in place before it.
    if (value) {
      for (final tab in PageTab.values) {
        _from[tab] = _offset(tab);
      }
      _paused = true;
      _grow.value = 0;
    } else {
      _paused = false;
      _grow.value = still ? 0 : 1;
      if (!still) unawaited(_grow.animateTo(0, duration: CollapseTheme.resume, curve: Curves.easeOutCubic));
    }
    _update();
  }

  double get height => _height;

  /// The height the pause's shrink started from, which the iPad's video keeps as its box shrinks over it (20).
  double get shrinkStart {
    double of(PageTab tab) => playingHeight(full: _full, floor: _floor, offset: _from[tab] ?? 0);
    if (_only case final tab?) return of(tab);
    return lerpDouble(of(PageTab.intro), of(PageTab.comments), tabs.position.clamp(0.0, 1.0))!;
  }

  /// 0 at the height the shrink started from, 1 once it is the bar. Only the pause shrinks it: a playing upright
  /// video's box going down to 16:9 stays at 0.
  double get progress => _progress;

  /// What each tab's scroll view leaves free above its content, so it starts under the full-height player.
  double get reserve => math.max(0, _full - _bar);

  /// [reserve] as it changes.
  ValueListenable<double> get reserveListenable => _reserve;

  /// The full height the box is taking: [full] once a change of shape is over, its end while it runs. What lays out
  /// once at the box's full height (the danmaku) can follow this rather than every frame of the change.
  ValueListenable<double> get shape => _shape;

  /// Playing: what the tab has scrolled comes off [full] down to [floor], and the tab scrolls on under it (21).
  static double playingHeight({required double full, required double floor, required double offset}) =>
      (full - math.max(0.0, offset)).clamp(math.min(floor, full), full);

  /// Paused: what the tab scrolls after the pause point [from] comes off [start], the height it had there ([full]
  /// unless given), down to the bar.
  static double heightFor({
    required double full,
    required double offset,
    required double from,
    double? start,
    double bar = CollapseTheme.barHeight,
  }) {
    if (full <= bar) return full;
    return ((start ?? full) - (offset - from)).clamp(bar, full);
  }

  /// How far [height] has gone from [full], the height the shrink started at, to the bar.
  static double progressOf({required double full, required double height, double bar = CollapseTheme.barHeight}) {
    final reserve = full - bar;
    if (reserve <= 0) return 0;
    return ((full - height) / reserve).clamp(0.0, 1.0);
  }

  double _shapeFor() {
    final session = _session;
    // An in-page open (合集's next, 选集, a related video) clears the last video's shape before the next one's is in;
    // following that would take the box to 16:9 and back.
    if (session == null || !session.opening || session.videoShape != null) {
      _shapeVideo = session?.videoShape;
      _shapeEnded = session?.ended ?? false;
    }
    return inlinePlayerHeight(_width, video: _shapeVideo, ended: _shapeEnded, limit: _limit);
  }

  /// Retargets once per frame, at its start: a related video from the end screen lifts the end before its open
  /// clears the shape, and taking each change as it came would grow the box for the old video meanwhile.
  void _sessionChanged() {
    _retargetFrame ??= SchedulerBinding.instance.scheduleFrameCallback((_) {
      _retargetFrame = null;
      _retarget();
    });
  }

  void _retarget() {
    final target = _shapeFor();
    if (target == _shape.value) return;
    _shape.value = target;
    if (still) {
      _reshape.stop();
      _shapeFrom = target;
      _reshaped();
    } else {
      _shapeFrom = _full;
      unawaited(_reshape.forward(from: 0));
    }
  }

  /// The reshape's ticks and the retarget come at the frame's start, among the scroll positions' own ticks; [_apply]
  /// waits for the microtasks after them all, since a fling sets its position outright on each tick and would undo a
  /// correction made before it.
  void _reshaped() {
    if (_applyQueued) return;
    _applyQueued = true;
    scheduleMicrotask(_apply);
  }

  void _apply() {
    _applyQueued = false;
    if (_disposed) return;
    _setFull(lerpDouble(_shapeFrom, _shape.value, CollapseTheme.reshapeCurve.transform(_reshape.value))!);
    _update();
  }

  void _setFull(double value) {
    if (value == _full) return;
    _keepScrolled(value - _full);
    _full = value;
    _reserve.value = reserve;
  }

  /// A tab scrolled down keeps its content where it is on screen as the reserve above it changes, as far as its top
  /// allows; a tab at its top rides the box's bottom edge.
  void _keepScrolled(double change) {
    for (final tab in PageTab.values) {
      if (_only != null && _only != tab) continue;
      final offset = tabs.offsetOf(tab);
      if (offset <= 0) continue;
      final moved = math.max(0.0, offset + change) - offset;
      for (final position in tabs.scrollOf(tab).positions) {
        // A layout-time correction, which the new gap's layout in this frame takes up; a fling restarts from it.
        if (position.hasPixels) position.correctBy(moved);
      }
      _from[tab] = math.max(0, (_from[tab] ?? 0) + moved);
      final now = tabs.offsetOf(tab);
      if (_lead[tab] case final lead?) _lead[tab] = math.min(lead, now);
      if (_stepped[tab] case final stepped?) _stepped[tab] = math.min(stepped, now);
      _seen[tab] = (now, _seen[tab]?.$2);
    }
  }

  /// [tab]'s offset less its lead: what its height follows.
  double _offset(PageTab tab) {
    final offset = tabs.offsetOf(tab);
    return offset - (_lead[tab] ?? 0).clamp(0.0, math.max(0.0, offset));
  }

  void _scrolled() {
    for (final tab in PageTab.values) {
      // A tab with no list in this layout keeps its pause point for when it has one again.
      if (_only != null && _only != tab) continue;
      final offset = tabs.offsetOf(tab);
      final positions = tabs.scrollOf(tab).positions;
      final list = positions.isEmpty ? null : positions.last;
      if (_seen[tab] case (final seen, final was)?) {
        if (was != null && list != null && !identical(was, list)) {
          _lead.remove(tab);
          _stepped.remove(tab);
        } else if (!_steppingIn && offset != seen) {
          _stepped.remove(tab);
        }
      }
      _seen[tab] = (offset, list);
      if (_lead[tab] case final lead? when offset < lead) _lead[tab] = math.max(0, offset);
      final at = _offset(tab);
      if (at < (_from[tab] ?? 0)) _from[tab] = math.max(0, at);
    }
    _update();
  }

  /// The tab out of sight scrolls on with the shown one as far as it must to be at the box's height, so switching
  /// tabs never grows the box back: the official page keeps it small whichever tab shrank it. A tab further down
  /// keeps its content where it is and takes the box's height by its pause point or its lead instead, so a swipe to it
  /// doesn't shrink the box either (30): the box is one height whichever tab shows. A tab at the end of its list,
  /// which can scroll on no further, holds the smaller height the same way.
  void _keepInStep() {
    if (_only != null || _steppingIn) return;
    final position = tabs.position;
    if ((position - position.roundToDouble()).abs() > 1e-6) return;
    final shown = PageTab.values[position.round().clamp(0, PageTab.values.length - 1)];
    // While the box grows back after a pause, a carried tab only comes back up, toward the playing height the box is
    // growing to, so a swipe begun meanwhile finds it there; stepping on and holding wait for the grow to end.
    final growing = !_paused && _grow.value > 0;
    final height = growing ? playingHeight(full: _full, floor: _floor, offset: _offset(shown)) : _following(shown).$1;
    for (final tab in PageTab.values) {
      if (tab == shown) continue;
      final needed = _offsetAt(tab, height);
      final offset = _offset(tab);
      if (offset > needed + 1e-6) {
        final back = math.min(_stepped[tab] ?? 0, offset - needed);
        if (back > 0) {
          final before = tabs.offsetOf(tab);
          if (!_step(tab, before - back)) continue;
          _stepped[tab] = math.max(0, (_stepped[tab] ?? 0) - (before - tabs.offsetOf(tab)));
        }
        if (!growing && _following(tab).$1 < height - 1e-6) _hold(tab, height);
        continue;
      }
      if (growing || offset >= needed - 1e-6) continue;
      final lead = tabs.offsetOf(tab) - offset;
      if (lead > 0) {
        _lead[tab] = math.max(0, lead - (needed - offset));
        if (lead >= needed - offset) continue;
      }
      final before = tabs.offsetOf(tab);
      if (!_step(tab, before + needed - _offset(tab))) continue;
      _stepped[tab] = (_stepped[tab] ?? 0) + tabs.offsetOf(tab) - before;
      // Short of it only at the list's end; there it holds the height unless the box would leave a gap above it.
      if (_following(tab).$1 > height + 1e-6 && tabs.offsetOf(tab) >= _full - height - 1e-6) _hold(tab, height);
    }
  }

  bool _steppingIn = false;

  /// Moves [tab], out of sight, to [offset] within its list, or carries it to a list not yet built; false while its
  /// list has no size yet.
  bool _step(PageTab tab, double offset) {
    final positions = tabs.scrollOf(tab).positions;
    if (positions.isEmpty) {
      tabs.carry(tab, offset);
      _seen[tab] = (offset, null);
      return true;
    }
    final scroll = positions.last;
    if (!scroll.hasContentDimensions) return false;
    _steppingIn = true;
    try {
      scroll.jumpTo(offset.clamp(scroll.minScrollExtent, scroll.maxScrollExtent));
    } finally {
      _steppingIn = false;
    }
    return true;
  }

  /// Holds [tab], further down than the box's [height] asks or at its list's end, at that height with its content where
  /// it is. At 16:9 or below its pause point does it: past `full - floor` the start is the floor, so the height is the
  /// floor less what is scrolled after the point. Above it, its lead reads its offset back to where the box has that
  /// height.
  void _hold(PageTab tab, double height) {
    if (height <= _floor) {
      _from[tab] = height + _offset(tab) - _floor;
      return;
    }
    final at = _full - height;
    _lead[tab] = tabs.offsetOf(tab) - at;
    _from[tab] = at;
  }

  /// The offset at which [tab] would hold the box at [height], less its lead.
  double _offsetAt(PageTab tab, double height) {
    if (!_paused) return _full - height;
    final from = _from[tab] ?? 0;
    return from + playingHeight(full: _full, floor: _floor, offset: from) - height;
  }

  (double, double) _compute() {
    if (_only case final tab?) return _following(tab);
    final intro = _following(PageTab.intro);
    final comments = _following(PageTab.comments);
    // Through a sideways swipe the height passes from one tab's to the other's with the finger.
    final swipe = tabs.position.clamp(0.0, 1.0);
    return (lerpDouble(intro.$1, comments.$1, swipe)!, lerpDouble(intro.$2, comments.$2, swipe)!);
  }

  /// [tab]'s height and progress.
  (double, double) _following(PageTab tab) {
    final offset = _offset(tab);
    final from = _from[tab] ?? 0;
    final start = playingHeight(full: _full, floor: _floor, offset: from);
    final paused = heightFor(full: _full, offset: offset, from: from, start: start, bar: _bar);
    final shrink = progressOf(full: start, height: paused, bar: _bar);
    if (_paused) return (paused, shrink);
    // Growing back from the paused height, never below it: a scroll back to the top raises it, and falling behind
    // would open a gap under the tab row.
    final left = _grow.value;
    return (lerpDouble(playingHeight(full: _full, floor: _floor, offset: offset), paused, left)!, shrink * left);
  }

  /// Puts the tab out of sight in step first: the box changes height with the grow after a pause and with a change of
  /// shape as well as with a scroll, and a swipe begun after either finds the tabs at one height.
  void _update() {
    _keepInStep();
    final (height, progress) = _compute();
    if (height == _height && progress == _progress) return;
    _height = height;
    _progress = progress;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_retargetFrame case final id?) SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    _session?.removeListener(_sessionChanged);
    tabs.motion.removeListener(_scrolled);
    _grow.dispose();
    _reshape.dispose();
    _reserve.dispose();
    _shape.dispose();
    super.dispose();
  }
}

/// Over the shrinking player (11, 12): the video darkens and ▶ 继续播放 fades in where the bar will be; once it is the
/// bar, ‹ and ⋮ join it. Any other tap on it resumes, as the official bar does.
class CollapsedPlayerBar extends StatelessWidget {
  const CollapsedPlayerBar({
    super.key,
    required this.progress,
    required this.onResume,
    required this.onBack,
    required this.onMore,
  });

  /// 0 where the pause's shrink started, 1 once it is the bar.
  final double progress;
  final VoidCallback onResume;
  final VoidCallback onBack;
  final VoidCallback onMore;

  static const _rowHeight = CollapseTheme.barHeight - CollapseTheme.rowLift * 2;

  @override
  Widget build(BuildContext context) {
    final barred = progress >= 1;
    final fade = MediaQuery.disableAnimationsOf(context) ? Duration.zero : CollapseTheme.controlsFade;
    return Stack(
      fit: StackFit.expand,
      children: [
        Semantics(
          key: const ValueKey('collapse-resume'),
          button: true,
          label: '继续播放',
          onTap: onResume,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onResume,
            child: ColoredBox(color: CollapseTheme.shade.withValues(alpha: CollapseTheme.shade.a * progress)),
          ),
        ),
        Positioned(
          key: const ValueKey('collapse-label'),
          left: 0,
          right: 0,
          top: 0,
          height: _rowHeight,
          // The tap under it carries 继续播放 for VoiceOver.
          child: IgnorePointer(
            child: ExcludeSemantics(
              child: Opacity(opacity: math.min(1, progress * CollapseTheme.labelFade), child: const _Label()),
            ),
          ),
        ),
        Positioned(
          left: CollapseTheme.backLeft + CollapseTheme.backGlyphWidth / 2 - BiliMetrics.chromeButton / 2,
          top: 0,
          height: _rowHeight,
          child: _Corner(
            shown: barred,
            fade: fade,
            child: ChromeTap(
              key: const ValueKey('collapse-back'),
              label: '返回',
              onTap: onBack,
              child: const BackGlyph(width: CollapseTheme.backGlyphWidth, height: CollapseTheme.backGlyphHeight),
            ),
          ),
        ),
        Positioned(
          right: CollapseTheme.moreRight + BiliMetrics.moreDot / 2 - BiliMetrics.chromeButton / 2,
          top: 0,
          height: _rowHeight,
          child: _Corner(
            shown: barred,
            fade: fade,
            child: ChromeTap(key: const ValueKey('collapse-more'), label: '更多', onTap: onMore, child: const MoreDots()),
          ),
        ),
      ],
    );
  }
}

class _Label extends StatelessWidget {
  const _Label();

  @override
  Widget build(BuildContext context) => Center(
    child: Transform.translate(offset: const Offset(CollapseTheme.labelShift, 0), child: _row()),
  );

  Widget _row() => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      CustomPaint(
        size: const Size(CollapseTheme.playGlyphWidth, CollapseTheme.playGlyphHeight),
        painter: PlayPausePainter(kAlwaysDismissedAnimation, color: CollapseTheme.label),
      ),
      const SizedBox(width: CollapseTheme.labelGap),
      Text(
        '继续播放',
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontFamily: BiliFonts.family,
          fontSize: CollapseTheme.labelText,
          color: CollapseTheme.label,
          height: 1.2,
          letterSpacing: 0,
        ),
      ),
    ],
  );
}

class _Corner extends StatelessWidget {
  const _Corner({required this.shown, required this.fade, required this.child});

  final bool shown;
  final Duration fade;
  final Widget child;

  @override
  Widget build(BuildContext context) => Center(
    child: AnimatedOpacity(
      opacity: shown ? 1 : 0,
      duration: fade,
      curve: Curves.easeOut,
      child: IgnorePointer(
        ignoring: !shown,
        child: ExcludeSemantics(excluding: !shown, child: child),
      ),
    ),
  );
}

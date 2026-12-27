import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:bili_core/api.dart' show Chapter;
import 'package:bili_core/logic.dart' show TimeFormat;
import 'package:flutter/foundation.dart' show ValueListenable, listEquals;
import 'package:flutter/widgets.dart';
import 'package:lottie/lottie.dart';

import '../app/form_factor.dart';
import '../shared/theme.dart';
import 'bar_marks.dart';
import 'chapter_crossing.dart';

enum SeekBarStyle {
  /// The small player and landscape, as 15 and 04 show: pink played part, white buffered part and the TV face.
  tv,

  /// 竖屏 full screen, as 09 shows: a white played part and a small dot, no buffered part. Held, as 19 and 20 show, the
  /// bar thickens upward to 6 pt, its played part turns pink and a larger TV takes the dot's place.
  dot,

  /// 竖屏 paused, as 118 shows: the dot's track and travel, the played part pink and the TV over its end; held, as
  /// [dot].
  pausedDot;

  /// How much of the bar the thumb keeps from its travel. 竖屏's keeps none: at 0:00 its dot is centred on the bar's
  /// start (270 at 2.0 s, 185 at 10.5 s).
  double get thumbWidth => this == tv ? BiliMetrics.thumbWidth : 0;

  /// Draws the TV for its thumb at rest; every style draws it while held.
  bool get face => this != dot;
}

/// The seek bar: played in pink, buffered in white at 40%, the rest at 20%, 空降助手's segments over them in their
/// colours, a dot where each chapter starts (272), and the official TV thumb, or the 竖屏 [SeekBarStyle.dot]. It paints
/// from [repaint] and [marks] without rebuilding. As in the official app (302), a touch further than [thumbReach] from
/// the thumb jumps it to the finger at touch-down through [onScrub], with no held look, and a tap there seeks through
/// [onCommit] when it lifts. A touch on the thumb takes hold of the current position: a drag moves it by the distance
/// dragged and commits when it lifts, and a tap there seeks nowhere. While held the bar thickens, the TV's eyes look
/// the way it is dragged and each move across a chapter's dot ticks the hand; the iPad keeps the dark ticks and the
/// chapter's title over the thumb, and no tick of the hand.
class SeekBar extends StatefulWidget {
  const SeekBar({
    super.key,
    required this.position,
    required this.duration,
    required this.buffered,
    required this.repaint,
    required this.onScrub,
    required this.onCommit,
    required this.onCancel,
    this.onRest,
    this.onHold,
    this.chapters = const [],
    this.marks,
    this.style = SeekBarStyle.tv,
    this.enabled = true,
  });

  /// How long the finger must stay put for [onRest].
  static const restDelay = Duration(milliseconds: 150);

  /// A finger never stays exactly still; moving less than this many logical pixels is still resting.
  static const restSlop = 3.0;

  /// How far from the thumb's centre a touch still lands on it. 302 can't show the finger: this is a square as tall as
  /// the bar's touch area on the thumb, the TV's 15 pt of ink with a fingertip's slack either side.
  static const thumbReach = BiliMetrics.barTouchHeight / 2;

  static const _grow = Duration(milliseconds: 160);

  /// How far one VoiceOver swipe seeks, in seconds.
  static const step = 10.0;

  /// The official TV, the APK's two Lotties: its eyes sliding from the left at 0 to the right at 1, and its blink.
  static const lookingAsset = 'assets/lottie/player_seek_bar_tv_1.json';
  static const blinkingAsset = 'assets/lottie/player_seek_bar_tv_2.json';

  /// 竖屏's (118, 19), the APK's story pair: the same TV with a #333 body where the player's is black.
  static const storyLookingAsset = 'assets/lottie/story_seek_bar_icon_1.json';
  static const storyBlinkingAsset = 'assets/lottie/story_seek_bar_icon_2.json';

  /// Parses the Lotties once for every bar. Until they are in, or if they failed, the TV draws as a plain round handle;
  /// 竖屏's draws the player's TV when only its own pair failed.
  static Future<void> precache() => _TvFaces.load();

  /// Drops the parsed Lotties, or their failure, so the next [precache] loads them again from [bundle].
  @visibleForTesting
  static void debugForgetFaces({AssetBundle? bundle}) {
    _TvFaces.player = null;
    _TvFaces.story = null;
    _TvFaces.done = false;
    _TvFaces._loading = null;
    _TvFaces._bundle = bundle;
  }

  /// The official player (`PlayerSeekWidget`) moves the eyes one [eyesStep] toward each change of the dragged position,
  /// and one back toward [eyesAtRest] for a change of none.
  static const eyesAtRest = 0.5;
  static const eyesStep = 0.05;
  static const _lookSteps = 10;

  /// The eyes' way back to the centre from an end, when a drag lifts, before the blink. 102 shows them back from 0.85
  /// in 0.2 s, and from nearer sooner.
  static const eyesReturn = Duration(milliseconds: 285);

  /// A way back that ends this much later than planned was held up (the app left, a frame stalled): no blink then.
  static const _eyesLate = Duration(milliseconds: 500);

  /// The eyes' place in steps from the centre ([-10, 10]) after the dragged position changed by [change] seconds.
  @visibleForTesting
  static int lookAfter(int look, double change) {
    if (change > 0) return math.min(look + 1, _lookSteps);
    if (change < 0) return math.max(look - 1, -_lookSteps);
    return look - look.sign;
  }

  /// The looking Lottie's progress for [look] steps from the centre.
  @visibleForTesting
  static double eyesOf(int look) => eyesAtRest + look * eyesStep;

  /// Seconds, read when painting.
  final double Function() position;
  final double Function() duration;
  final double Function() buffered;
  final Listenable repaint;
  final ValueChanged<double> onScrub;
  final ValueChanged<double> onCommit;

  /// The touch turned out to be something else, such as a vertical swipe.
  final VoidCallback onCancel;

  /// The finger has stayed at one spot for [restDelay] while on the bar, where the user is likely to let go.
  final ValueChanged<double>? onRest;

  /// True once a drag starts moving the position, false when it lifts or gives way.
  final ValueChanged<bool>? onHold;

  /// 章节: a dot (the iPad: a tick) at each start but the first; empty, nothing is drawn or ticked.
  final List<Chapter> chapters;

  /// 空降助手's segments in their colours; null or empty, nothing is drawn.
  final ValueListenable<List<BarMark>>? marks;
  final SeekBarStyle style;

  /// Off, the bar takes no touch, and one already on it is let go through [onCancel] without a seek: the rest of that
  /// finger's drag moves nothing.
  final bool enabled;

  @override
  State<SeekBar> createState() => SeekBarState();

  /// The chapter holding [position], when it has a title.
  static String? chapterTitle(List<Chapter> chapters, double position) {
    final title = chapters.lastWhere((chapter) => chapter.from <= position, orElse: _none).title;
    return title.isEmpty ? null : title;
  }

  static Chapter _none() => const Chapter(from: 0, to: 0, title: '');
}

class SeekBarState extends State<SeekBar> with TickerProviderStateMixin {
  late final _drag = AnimationController(vsync: this, duration: SeekBar._grow);
  late final _dragCurve = CurvedAnimation(parent: _drag, curve: Curves.easeOutBack, reverseCurve: Curves.easeIn);
  late final _eyes = AnimationController(vsync: this, value: SeekBar.eyesAtRest);
  late final _blink = AnimationController(vsync: this);
  Timer? _restTimer;

  /// Where the finger last came to rest.
  double? _anchor;

  /// The position and the finger's x when it touched down; null while no finger is on the bar.
  double? _from;
  double _fromX = 0;

  /// The touch landed away from the thumb and jumped it to the finger.
  bool _jumped = false;

  /// The finger has left the screen: a drag giving up now is a tap, not a touch taken by something else.
  bool _lifting = false;

  /// The touch on the bar was let go as [SeekBar.enabled] turned off, or came while it was off.
  bool _dropped = false;

  /// The latest scrubbed position, committed when the finger lifts.
  double _scrubbed = 0;

  final _ticker = ChapterTicker();

  /// The eyes in steps from the centre, and the position they last moved for.
  int _look = 0;
  double _lookedFrom = 0;

  bool _holding = false;

  /// Reduce Motion and TickerMode, read where the dependencies change: the drag recognizer can let go of a finger as
  /// the bar unmounts, when the tree above can no longer be asked.
  bool _still = false;
  bool _ticking = true;

  /// Deactivated: out of the tree, perhaps for good.
  bool _gone = false;

  /// The frame the eyes' way back first ticked in.
  Duration? _glideFrom;

  /// The looking Lottie's progress.
  @visibleForTesting
  double get eyes => _eyes.value;

  /// The blink Lottie's progress while it plays, else null.
  @visibleForTesting
  double? get blink => _blink.status == AnimationStatus.forward ? _blink.value : null;

  @override
  void initState() {
    super.initState();
    _eyes.addListener(_eyesMoved);
    _awaitFaces();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _ticking = TickerMode.valuesOf(context).enabled;
    // Frozen while covered, the way back would finish and blink only when shown again.
    if (!_ticking && (_eyes.isAnimating || _blink.isAnimating)) _rest();
  }

  @override
  void didUpdateWidget(SeekBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled && !widget.enabled) _drop();
  }

  /// Lets go of the touch on the bar without a seek. The owner hears of it just after, as it may be building.
  void _drop() {
    if (_from == null) return;
    final held = _holding;
    _holding = false;
    _dropped = true;
    _lifted();
    final onHold = widget.onHold, onCancel = widget.onCancel;
    scheduleMicrotask(() {
      if (held) onHold?.call(false);
      onCancel();
    });
  }

  @override
  void deactivate() {
    _gone = true;
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _gone = false;
  }

  void _awaitFaces() {
    if (_TvFaces.done) return;
    _TvFaces.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    // The tree is locked while it unmounts, so the hold is let go just after.
    if (_holding) {
      final onHold = widget.onHold;
      scheduleMicrotask(() => onHold?.call(false));
    }
    _restTimer?.cancel();
    _dragCurve.dispose();
    _drag.dispose();
    _eyes.dispose();
    _blink.dispose();
    super.dispose();
  }

  double get _thumbWidth => widget.style.thumbWidth;

  /// The position a touch at [x] jumps to, or null when it lands on the thumb (or nothing is known to jump in).
  double? _jumpTo(double x, double travel) {
    final duration = widget.duration();
    if (duration <= 0) return null;
    final thumb = travel * _fraction(widget.position(), duration) + _thumbWidth / 2;
    if ((x - thumb).abs() <= SeekBar.thumbReach) return null;
    return ((x - _thumbWidth / 2) / travel * duration).clamp(0.0, duration);
  }

  void _follow(double x, double seconds) {
    if (widget.onRest == null) return;
    final anchor = _anchor;
    if (anchor != null && (x - anchor).abs() <= SeekBar.restSlop) return;
    _anchor = x;
    _restTimer?.cancel();
    _restTimer = Timer(SeekBar.restDelay, () {
      _restTimer = null;
      if (mounted) widget.onRest?.call(seconds);
    });
  }

  void _lifted({bool blink = false}) {
    _restTimer?.cancel();
    _restTimer = null;
    _anchor = null;
    _from = null;
    _jumped = false;
    _drag.reverse();
    _settle(blink: blink);
    if (_holding) {
      _holding = false;
      widget.onHold?.call(false);
    }
  }

  void _touched(double position) {
    _look = 0;
    _lookedFrom = position;
    _blink.reset();
    _eyes.value = SeekBar.eyesAtRest;
  }

  void _looked(double position) {
    _look = SeekBar.lookAfter(_look, position - _lookedFrom);
    _lookedFrom = position;
    _eyes.value = SeekBar.eyesOf(_look);
  }

  /// The eyes back to the centre, then the blink, as 102 shows; Reduce Motion puts them back at once and skips the
  /// blink.
  void _settle({required bool blink}) {
    if (!mounted) return;
    if (_still || !_ticking) {
      _rest();
      return;
    }
    _look = 0;
    final away = (_eyes.value - SeekBar.eyesAtRest).abs() / SeekBar.eyesAtRest;
    final planned = SeekBar.eyesReturn * away;
    _glideFrom = null;
    // A touch before the eyes are back stops them, and the blink with them: the future never completes.
    _eyes.animateTo(SeekBar.eyesAtRest, duration: planned).then((_) {
      final faces = _TvFaces.of(widget.style);
      if (!blink || !mounted || faces == null || !widget.style.face) return;
      final from = _glideFrom;
      if (from != null && WidgetsBinding.instance.currentFrameTimeStamp - from > planned + SeekBar._eyesLate) return;
      _blink.duration = faces.blinkDuration;
      _blink.forward(from: 0).then((_) {
        if (mounted) _blink.reset();
      });
    });
  }

  void _eyesMoved() {
    if (_eyes.isAnimating) _glideFrom ??= WidgetsBinding.instance.currentFrameTimeStamp;
  }

  void _rest() {
    _look = 0;
    _eyes.value = SeekBar.eyesAtRest;
    _blink.reset();
  }

  static String _readout(double seconds, double duration) =>
      '${TimeFormat.clock(seconds)} / ${TimeFormat.clock(duration)}';

  void _step(double by) {
    final duration = widget.duration();
    if (duration <= 0) return;
    widget.onCommit((widget.position() + by).clamp(0.0, duration));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.repaint,
      builder: (context, child) {
        final duration = widget.duration();
        final position = widget.position();
        final known = duration > 0;
        return Semantics(
          label: '进度',
          slider: true,
          value: known ? _readout(position, duration) : null,
          increasedValue: known ? _readout(math.min(position + SeekBar.step, duration), duration) : null,
          decreasedValue: known ? _readout(math.max(position - SeekBar.step, 0), duration) : null,
          onIncrease: known ? () => _step(SeekBar.step) : null,
          onDecrease: known ? () => _step(-SeekBar.step) : null,
          child: child,
        );
      },
      child: SizedBox(
        height: BiliMetrics.barTouchHeight,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            final travel = math.max(width - _thumbWidth, 1.0);
            final pad = FormFactor.of(context).isPad;
            void scrub(Offset local) {
              final duration = math.max(widget.duration(), 0.0);
              final from = _from ?? widget.position();
              final was = _scrubbed;
              _scrubbed = (from + (local.dx - _fromX) / travel * duration).clamp(0.0, duration);
              if (!pad && _ticker.moved(widget.chapters, was, _scrubbed, secondsPerPoint: duration / travel)) {
                ChapterCrossing.tick();
              }
              _looked(_scrubbed);
              widget.onScrub(_scrubbed);
              _follow(local.dx, _scrubbed);
            }

            // Seen before the drag recognizer hears of the lift, which it answers by giving up.
            return Listener(
              onPointerUp: (_) => _lifting = true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                // Anchored where the finger lands, so the slop the drag waits for still moves the thumb.
                onHorizontalDragDown: (details) {
                  _dropped = !widget.enabled;
                  if (_dropped) return;
                  final x = details.localPosition.dx;
                  final jump = _jumpTo(x, travel);
                  final from = jump ?? widget.position();
                  _from = from;
                  _fromX = x;
                  _scrubbed = from;
                  _jumped = jump != null;
                  _lifting = false;
                  _ticker.reset();
                  _touched(from);
                  if (jump == null) {
                    _drag.forward();
                    return;
                  }
                  widget.onScrub(jump);
                  _follow(x, jump);
                },
                onHorizontalDragStart: (details) {
                  if (_dropped) return;
                  _holding = true;
                  if (_jumped) _drag.forward();
                  widget.onHold?.call(true);
                  scrub(details.localPosition);
                },
                onHorizontalDragUpdate: (details) {
                  if (!_dropped) scrub(details.localPosition);
                },
                onHorizontalDragEnd: (_) {
                  if (_dropped) return;
                  _lifted(blink: true);
                  widget.onCommit(_scrubbed);
                },
                onHorizontalDragCancel: () {
                  if (_dropped) return;
                  if (_jumped && _lifting && !_gone) {
                    _lifted(blink: true);
                    widget.onCommit(_scrubbed);
                    return;
                  }
                  _lifted();
                  // A finger resting on the bar as it goes is let go while the tree is locked, so the owner hears of
                  // it just after, as with the hold in dispose.
                  if (_gone) {
                    scheduleMicrotask(widget.onCancel);
                  } else {
                    widget.onCancel();
                  }
                },
                // Held by the bar, so a tap on it never reaches the player under it. The drag has given up on the lift
                // first, seeking for a jump.
                onTapUp: (_) {
                  if (_from != null && !_dropped) _lifted();
                },
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    CustomPaint(
                      size: Size(width, BiliMetrics.barTouchHeight),
                      painter: _SeekBarPainter(
                        position: widget.position,
                        duration: widget.duration,
                        buffered: widget.buffered,
                        chapters: widget.chapters,
                        marks: widget.marks,
                        ticks: pad,
                        style: widget.style,
                        drag: _dragCurve,
                        faces: _TvFaces.of(widget.style),
                        eyes: _eyes,
                        blink: _blink,
                        repaint: Listenable.merge([widget.repaint, _drag, _eyes, _blink, widget.marks]),
                      ),
                    ),
                    // The phone's bar names no chapter while held (272); the iPad's inline controls count on it.
                    if (pad && widget.chapters.isNotEmpty)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: BiliMetrics.barTouchHeight + BiliMetrics.chapterTitleGap,
                        height: BiliMetrics.chapterTitleHeight,
                        child: IgnorePointer(child: _chapterLabel(width)),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _chapterLabel(double width) {
    return AnimatedBuilder(
      animation: Listenable.merge([widget.repaint, _drag]),
      builder: (context, _) {
        if (_drag.isDismissed) return const SizedBox.shrink();
        final position = widget.position();
        final title = SeekBar.chapterTitle(widget.chapters, position);
        if (title == null) return const SizedBox.shrink();
        final travel = math.max(width - _thumbWidth, 1.0);
        final centre = travel * _fraction(position, widget.duration()) + _thumbWidth / 2;
        final shown = _drag.value;
        return CustomSingleChildLayout(
          delegate: _AboveThumb(centre),
          child: Opacity(
            opacity: shown,
            child: Transform.translate(
              offset: Offset(0, (1 - shown) * BiliMetrics.chapterTitleGap),
              child: AnimatedSwitcher(
                duration: SeekBar._grow,
                layoutBuilder: (current, previous) =>
                    Stack(alignment: Alignment.center, children: [...previous, ?current]),
                child: _ChapterTitle(key: ValueKey(title), title: title),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ChapterTitle extends StatelessWidget {
  const _ChapterTitle({super.key, required this.title});

  final String title;

  static const _style = TextStyle(color: BiliColors.onVideo, fontSize: BiliMetrics.chapterTitleFont, height: 1);

  @override
  Widget build(BuildContext context) {
    return Container(
      height: BiliMetrics.chapterTitleHeight,
      padding: const EdgeInsets.symmetric(horizontal: BiliMetrics.chapterTitlePadding),
      decoration: BoxDecoration(
        color: BiliColors.chapterFill,
        borderRadius: BorderRadius.circular(BiliMetrics.chapterTitleRadius),
      ),
      child: Center(
        widthFactor: 1,
        child: Text(title, maxLines: 1, softWrap: false, style: _style, strutStyle: BiliFonts.strutOf(context, _style)),
      ),
    );
  }
}

/// Centres the title over the thumb, kept inside the bar's ends.
class _AboveThumb extends SingleChildLayoutDelegate {
  const _AboveThumb(this.centre);

  final double centre;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => BoxConstraints(
    maxWidth: constraints.maxWidth,
    minHeight: constraints.maxHeight,
    maxHeight: constraints.maxHeight,
  );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final left = (centre - childSize.width / 2).clamp(0.0, math.max(size.width - childSize.width, 0.0)).toDouble();
    return Offset(left, 0);
  }

  @override
  bool shouldRelayout(_AboveThumb oldDelegate) => oldDelegate.centre != centre;
}

double _fraction(double seconds, double duration) {
  if (duration <= 0 || !seconds.isFinite) return 0;
  return (seconds / duration).clamp(0.0, 1.0);
}

class _SeekBarPainter extends CustomPainter {
  _SeekBarPainter({
    required this.position,
    required this.duration,
    required this.buffered,
    required this.chapters,
    required this.marks,
    required this.ticks,
    required this.style,
    required this.drag,
    required this.faces,
    required this.eyes,
    required this.blink,
    required Listenable repaint,
  }) : super(repaint: repaint);

  final double Function() position;
  final double Function() duration;
  final double Function() buffered;
  final List<Chapter> chapters;

  /// Read as it paints: [repaint] carries its changes.
  final ValueListenable<List<BarMark>>? marks;

  /// The iPad's dark square ticks in place of the dots.
  final bool ticks;
  final SeekBarStyle style;
  final Animation<double> drag;
  final _TvFace? faces;
  final Animation<double> eyes;
  final Animation<double> blink;

  @override
  void paint(Canvas canvas, Size size) {
    final tv = style == SeekBarStyle.tv;
    final dot = style == SeekBarStyle.dot;
    final thumbWidth = style.thumbWidth;
    final width = size.width;
    final travel = math.max(width - thumbWidth, 1.0);
    final duration = this.duration();
    final playedTo = travel * _fraction(position(), duration) + thumbWidth / 2;
    final bufferedTo = math.min(math.max(travel * _fraction(buffered(), duration) + thumbWidth / 2, playedTo), width);

    final grown = drag.value;
    final shown = grown.clamp(0.0, 1.0);
    final held = tv ? BiliMetrics.tvBarDragHeight : BiliMetrics.verticalBarDragHeight;
    final barHeight = lerpDouble(BiliMetrics.barHeight, held, shown)!;
    // 竖屏's keeps its bottom edge as it thickens (09 against 19 and 20); landscape's grows about its middle.
    final top = tv ? (size.height - barHeight) / 2 : (size.height + BiliMetrics.barHeight) / 2 - barHeight;
    final radius = Radius.circular(barHeight / 2);
    RRect capsule(double to) => RRect.fromLTRBR(0, top, to, top + barHeight, radius);
    canvas.drawRRect(capsule(width), Paint()..color = tv ? BiliColors.chromeTrack : BiliColors.verticalTrack);
    if (tv) canvas.drawRRect(capsule(bufferedTo), Paint()..color = BiliColors.chromeBuffered);
    canvas.drawRRect(
      capsule(math.max(playedTo, 0)),
      Paint()
        ..color = switch (style) {
          SeekBarStyle.tv => BiliColors.videoPink,
          SeekBarStyle.dot => Color.lerp(BiliColors.verticalPlayed, BiliColors.verticalPink, shown)!,
          SeekBarStyle.pausedDot => BiliColors.verticalPink,
        },
    );

    final marks = this.marks?.value ?? const <BarMark>[];
    if (duration > 0 && marks.isNotEmpty) {
      double along(double seconds) => travel * _fraction(seconds, duration) + thumbWidth / 2;
      canvas
        ..save()
        // 竖屏's thumb keeps no travel, so a mark can reach the capsule's round ends.
        ..clipRRect(capsule(width));
      for (final mark in marks) {
        // Wholly outside the part; written so a NaN end is skipped too.
        if (!(mark.from <= duration && mark.to >= 0)) continue;
        final from = along(mark.from);
        final to = mark.point ? from : along(mark.to);
        final least = mark.point ? SponsorTheme.pointWidth : SponsorTheme.rangeMinWidth;
        final grow = math.max(least - (to - from), 0.0) / 2;
        final (left, right) = (from - grow, to + grow);
        final rect = Rect.fromLTRB(math.max(left, 0), top, math.min(right, width), top + barHeight);
        if (rect.width > 0) canvas.drawRect(rect, Paint()..color = mark.color);
      }
      canvas.restore();
    }

    if (duration > 0 && ticks) {
      final tick = Paint()..color = BiliColors.chromeTick;
      for (final chapter in chapters) {
        if (chapter.from <= 0 || chapter.from >= duration) continue;
        final x = travel * _fraction(chapter.from, duration) + thumbWidth / 2;
        canvas.drawRect(Rect.fromLTWH(x - barHeight / 2, top, barHeight, barHeight), tick);
      }
    } else if (duration > 0) {
      final dot = Paint()..color = ChapterDotTheme.color;
      final radius = barHeight * ChapterDotTheme.barShare / 2;
      // 272 places them along the whole bar, not the thumb's travel: 108 s of 241 sits at 434.7 pt, not 435.7.
      for (final chapter in chapters.skip(1)) {
        if (chapter.from <= 0 || chapter.from >= duration) continue;
        final x = width * _fraction(chapter.from, duration);
        canvas.drawCircle(Offset(x, top + barHeight / 2), radius, dot);
      }
    }

    final centre = Offset(playedTo, top + barHeight / 2);
    if (dot && shown < 1) {
      canvas.drawCircle(centre, BiliMetrics.verticalDot * (1 - shown) / 2, Paint()..color = BiliColors.verticalThumb);
    }
    // With the bar's growth, overshoot included; the dot's TV grows from nothing.
    final face = switch (style) {
      SeekBarStyle.tv => BiliMetrics.thumbWidth,
      SeekBarStyle.pausedDot => lerpDouble(BiliMetrics.thumbWidth, BiliMetrics.verticalThumbHeld, grown)!,
      SeekBarStyle.dot => BiliMetrics.verticalThumbHeld * grown,
    };
    if (face <= 0) return;
    final faces = this.faces;
    if (faces == null) {
      final handle = BiliMetrics.thumbHandle * face / BiliMetrics.thumbWidth;
      canvas.drawCircle(centre, handle / 2, Paint()..color = BiliColors.thumbHandle);
    } else {
      final blinking = blink.status == AnimationStatus.forward;
      faces.draw(
        canvas,
        Rect.fromCenter(center: centre, width: face, height: face * BiliMetrics.thumbHeight / BiliMetrics.thumbWidth),
        progress: blinking ? blink.value : eyes.value,
        blinking: blinking,
      );
    }
  }

  @override
  bool shouldRepaint(_SeekBarPainter oldDelegate) =>
      oldDelegate.position != position ||
      oldDelegate.duration != duration ||
      oldDelegate.buffered != buffered ||
      !listEquals(oldDelegate.chapters, chapters) ||
      oldDelegate.marks != marks ||
      oldDelegate.ticks != ticks ||
      oldDelegate.style != style ||
      oldDelegate.faces != faces;
}

/// Both pairs of Lotties, parsed once for the whole app, each on its own so one failing leaves the other.
abstract final class _TvFaces {
  static _TvFace? player;
  static _TvFace? story;
  static bool done = false;
  static Future<void>? _loading;
  static AssetBundle? _bundle;

  /// 竖屏's styles take the story TV, or the player's once the story pair has failed; null draws the round handle.
  static _TvFace? of(SeekBarStyle style) => style == SeekBarStyle.tv ? player : story ?? (done ? player : null);

  // A failure is kept: the assets ship with the app, so a retry per bar would only report it again.
  static Future<void> load() => _loading ??= Future.wait([
    _pair(SeekBar.lookingAsset, SeekBar.blinkingAsset).then((face) => player = face),
    _pair(SeekBar.storyLookingAsset, SeekBar.storyBlinkingAsset).then((face) => story = face),
  ]).then((_) => done = true);

  static Future<_TvFace?> _pair(String looking, String blinking) async {
    try {
      final faces = await Future.wait([
        AssetLottie(looking, bundle: _bundle).load(),
        AssetLottie(blinking, bundle: _bundle).load(),
      ]);
      return _TvFace(faces[0], faces[1]);
    } catch (error, stack) {
      FlutterError.reportError(FlutterErrorDetails(exception: error, stack: stack, library: 'seek bar'));
      return null;
    }
  }
}

/// One TV's eyes and blink. Every bar with this TV paints through the same drawables, one at a time.
final class _TvFace {
  _TvFace(LottieComposition looking, LottieComposition blinking)
    // Frames in between, as the iPhone draws the eyes sliding, rather than the files' 30 fps steps.
    : _looking = LottieDrawable(looking, frameRate: FrameRate.max),
      _blinking = LottieDrawable(blinking, frameRate: FrameRate.max),
      blinkDuration = blinking.duration;

  final LottieDrawable _looking;
  final LottieDrawable _blinking;
  final Duration blinkDuration;

  void draw(Canvas canvas, Rect rect, {required double progress, required bool blinking}) {
    final face = blinking ? _blinking : _looking;
    face.setProgress(progress);
    // The files are 18 pt; 竖屏's held TV draws them larger.
    face.draw(canvas, rect, fit: BoxFit.contain);
  }
}

/// The thin line along the bottom edge while the controls are hidden: only the played part and no track, as 03 shows.
class HiddenProgressLine extends StatelessWidget {
  const HiddenProgressLine({super.key, required this.position, required this.duration, required this.repaint});

  final double Function() position;
  final double Function() duration;
  final Listenable repaint;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: SizedBox(
        height: BiliMetrics.hiddenLine,
        width: double.infinity,
        child: CustomPaint(
          painter: _LinePainter(position: position, duration: duration, repaint: repaint),
        ),
      ),
    );
  }
}

class _LinePainter extends CustomPainter {
  _LinePainter({required this.position, required this.duration, required Listenable repaint}) : super(repaint: repaint);

  final double Function() position;
  final double Function() duration;

  @override
  void paint(Canvas canvas, Size size) {
    final played = size.width * _fraction(position(), duration());
    if (played <= 0) return;
    canvas.drawRRect(
      RRect.fromLTRBR(0, 0, played, size.height, Radius.circular(size.height / 2)),
      Paint()..color = BiliColors.videoPink,
    );
  }

  @override
  bool shouldRepaint(_LinePainter oldDelegate) => oldDelegate.position != position || oldDelegate.duration != duration;
}

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/physics.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/widgets.dart';

import '../../shared/sheet_pull.dart';
import '../../shared/theme.dart';
import '../../shared/toast.dart';
import 'play_queue.dart';
import 'queue_bar.dart';
import 'queue_row.dart';

/// Whether the queue's sheet is up or folded into its bar. The page keeps it, so the small player finds the sheet as
/// it was left after full screen or 竖屏.
class QueueSheetController extends ChangeNotifier {
  QueueSheetController({this._open = true});

  bool _open;

  bool get isOpen => _open;

  void open() => _set(true);

  void fold() => _set(false);

  /// Back folds an open sheet; a folded bar isn't back's to close.
  bool back() {
    if (!_open) return false;
    fold();
    return true;
  }

  void _set(bool open) {
    if (open == _open) return;
    _open = open;
    notifyListeners();
  }
}

/// A finger moving the sheet, from its header, its list pulled down at the top, or the bar.
abstract interface class _SheetDrag {
  void start();
  void update(double delta);
  void end(double velocity);

  /// The sheet is all the way up.
  bool get up;
}

/// The queue over the small player's page (296, 297, 303-305): the sheet from the player's bottom [top] down, the
/// body under it dimmed, or folded, the bar over the page's bottom. Placed over the page's body, filling it; touches
/// outside the sheet and the bar reach the page. It rises as the page opens, as 303's does.
class QueueSheetLayer extends StatefulWidget {
  const QueueSheetLayer({
    super.key,
    required this.queue,
    required this.controller,
    required this.top,
    required this.onPlay,
    this.barLift,
    this.barLiftChanges,
  });

  final PlayQueue queue;
  final QueueSheetController controller;

  /// The player's bottom, where the open sheet's top meets it.
  final double top;

  /// A row tapped: the page plays it ([PlayerSession.playQueued]).
  final ValueChanged<QueueItem> onPlay;

  /// How far above its place at the safe area's top (297) the folded bar stands, read again whenever
  /// [barLiftChanges] fires. The video page stands it on 评论's write bar, as far as the tabs have slid to 评论, so the
  /// write pill stays reachable. Ours: 297 shows the bar on 简介 only, and no reference shows it on 评论.
  final double Function()? barLift;
  final Listenable? barLiftChanges;

  @override
  State<QueueSheetLayer> createState() => _QueueSheetLayerState();
}

class _QueueSheetLayerState extends State<QueueSheetLayer> with SingleTickerProviderStateMixin implements _SheetDrag {
  /// 0 with the sheet up, 1 folded into the bar; a let-go's spring carries it a little past either end.
  late final AnimationController _fold = AnimationController.unbounded(vsync: this, value: 1);

  /// Built once per queue: the page rebuilds this layer every frame the player shrinks, grows or turns, and only the
  /// queue changes what the rows show.
  late Widget _sheet;
  late Widget _bar;

  /// How far the sheet's top travels between up and folded.
  double _travel = 0;
  bool _dragging = false;

  /// A let-go's speed, for the spring the change it asks of the controller starts.
  double? _letGo;

  /// The fold and the bar's lift, which both move the sheet's frame.
  late Listenable _moves;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_wanted);
    _build();
    _moves = Listenable.merge([_fold, widget.barLiftChanges]);
    if (widget.controller.isOpen) WidgetsBinding.instance.addPostFrameCallback((_) => _settle());
  }

  void _build() {
    _sheet = _QueueSheet(queue: widget.queue, drag: this, onFold: _foldWanted, onPlay: _play);
    _bar = QueueBar(queue: widget.queue, onOpen: _openWanted, onDragStart: start, onDrag: update, onDragEnd: end);
  }

  void _foldWanted() => widget.controller.fold();

  void _openWanted() => widget.controller.open();

  void _play(QueueItem item) => widget.onPlay(item);

  @override
  void didUpdateWidget(QueueSheetLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.queue, widget.queue)) _build();
    if (!identical(oldWidget.barLiftChanges, widget.barLiftChanges)) {
      _moves = Listenable.merge([_fold, widget.barLiftChanges]);
    }
    if (identical(oldWidget.controller, widget.controller)) return;
    oldWidget.controller.removeListener(_wanted);
    widget.controller.addListener(_wanted);
    _settle();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_wanted);
    _fold.dispose();
    super.dispose();
  }

  void _wanted() {
    if (mounted) _settle();
  }

  /// To where the controller wants the sheet: by the finger's spring after a let-go, else 303's moves.
  void _settle() {
    if (!mounted) return;
    final target = widget.controller.isOpen ? 0.0 : 1.0;
    final velocity = _letGo;
    _letGo = null;
    _dragging = false;
    if (MediaQuery.disableAnimationsOf(context) || _travel <= 0) {
      _fold.value = target;
      return;
    }
    if (velocity != null) {
      final spring = SpringDescription.withDampingRatio(
        mass: 1,
        stiffness: QueueTheme.snapFrequency * QueueTheme.snapFrequency,
        ratio: QueueTheme.snapDampingRatio,
      );
      final landing = _fold.animateWith(
        SpringSimulation(spring, _fold.value, target, velocity / _travel, tolerance: _landed),
      );
      // The spring ends within its tolerance; an interrupted one never completes and leaves the sheet where it is.
      unawaited(landing.then((_) => _fold.value = target));
      return;
    }
    if (_fold.value == target) return;
    final opening = target == 0;
    unawaited(
      _fold.animateTo(
        target,
        duration: opening ? QueueTheme.unfold : QueueTheme.fold,
        curve: opening ? QueueTheme.unfoldCurve : QueueTheme.foldCurve,
      ),
    );
  }

  static const _landed = Tolerance(distance: 0.001, velocity: 0.01);

  @override
  bool get up => _fold.value <= 0;

  @override
  void start() {
    _fold.stop();
    _dragging = true;
  }

  @override
  void update(double delta) {
    if (!_dragging || _travel <= 0) return;
    _fold.value = (_fold.value + delta / _travel).clamp(0.0, 1.0);
  }

  @override
  void end(double velocity) {
    if (!_dragging) return;
    final open = velocity <= -QueueTheme.flingVelocity
        ? true
        : velocity >= QueueTheme.flingVelocity
        ? false
        : _fold.value < 0.5;
    _letGo = velocity;
    if (open == widget.controller.isOpen) {
      _settle();
    } else if (open) {
      widget.controller.open();
    } else {
      widget.controller.fold();
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.paddingOf(context).bottom;
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight;
        final top = widget.top;
        final sheet = _sheet;
        final bar = _bar;
        return AnimatedBuilder(
          animation: _moves,
          builder: (context, _) {
            final lift = widget.barLift?.call() ?? 0;
            _travel = math.max(0, height - bottom - lift - QueueTheme.barHeight - top);
            final t = _fold.value;
            final sheetTop = top + math.max(0.0, t) * _travel;
            final dim = (1 - t).clamp(0.0, 1.0);
            // Over the last of the way the sheet gives way to the bar, which then rides its bounce.
            final shown = ((1 - t) / QueueTheme.handOver).clamp(0.0, 1.0);
            final folded = shown == 0;
            return Stack(
              children: [
                if (dim > 0)
                  Positioned(
                    key: const ValueKey('queue-sheet-dim'),
                    left: 0,
                    right: 0,
                    top: top,
                    bottom: 0,
                    child: IgnorePointer(
                      child: Opacity(
                        opacity: dim,
                        child: const ColoredBox(color: QueueTheme.dim),
                      ),
                    ),
                  ),
                Positioned(
                  key: const ValueKey('queue-sheet'),
                  left: 0,
                  right: 0,
                  top: sheetTop,
                  height: math.max(0, height - top),
                  child: Offstage(
                    offstage: folded,
                    child: TickerMode(
                      enabled: !folded,
                      child: IgnorePointer(
                        ignoring: shown < 1 && !_dragging,
                        child: Opacity(opacity: shown, child: sheet),
                      ),
                    ),
                  ),
                ),
                // A drag that started on the bar keeps it, invisible, to its end: taken away, its recognizer would go
                // with it and the sheet would stop where the finger left it.
                if (shown < 1 || _dragging)
                  Positioned(
                    left: QueueTheme.barInset,
                    right: QueueTheme.barInset,
                    top: sheetTop,
                    height: QueueTheme.barHeight,
                    child: IgnorePointer(
                      ignoring: !folded,
                      child: Opacity(opacity: 1 - shown, child: bar),
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }
}

/// Room after a tab's list for the folded bar over it, so its last rows scroll clear of the bar: [QueueTheme.barRoom]
/// while a queue's bar is folded over the page, 0 without a queue or with the sheet up. Read it in a Builder of the
/// gap's own, so only the gap rebuilds as the sheet folds and opens.
class QueueBarRoom extends InheritedWidget {
  const QueueBarRoom({super.key, required this.height, required super.child});

  final double height;

  static double of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<QueueBarRoom>()?.height ?? 0;

  @override
  bool updateShouldNotify(QueueBarRoom oldWidget) => oldWidget.height != height;
}

/// The sheet itself: the grabber and the title row, pinned, then the list. A 收藏夹's count and 创建者 float above
/// its pinned 选集 row (305); 稍后再看 has its count and the order control on the title row (304).
class _QueueSheet extends StatefulWidget {
  const _QueueSheet({required this.queue, required this.drag, required this.onFold, required this.onPlay});

  final PlayQueue queue;
  final _SheetDrag drag;
  final VoidCallback onFold;
  final ValueChanged<QueueItem> onPlay;

  @override
  State<_QueueSheet> createState() => _QueueSheetState();
}

class _QueueSheetState extends State<_QueueSheet> {
  final _scroll = ScrollController();

  bool get _folder => widget.queue.kind == QueueKind.folder;

  /// Where the rows start in the list's scroll, and how much of the list stays pinned over them.
  double get _rowsStart => _folder ? QueueTheme.infoHeight + QueueTheme.sectionHeight : 0;
  double get _pinned => _folder ? QueueTheme.sectionHeight : 0;

  @override
  void initState() {
    super.initState();
    widget.queue.addListener(_queueChanged);
    _order = widget.queue.order;
    _playing = widget.queue.playing;
    _playingAt = _indexOfPlaying();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealPlaying();
      _nearEnd();
    });
  }

  @override
  void didUpdateWidget(_QueueSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.queue, widget.queue)) return;
    oldWidget.queue.removeListener(_queueChanged);
    widget.queue.addListener(_queueChanged);
  }

  @override
  void dispose() {
    widget.queue.removeListener(_queueChanged);
    _scroll.dispose();
    super.dispose();
  }

  QueueOrder? _order;
  String? _playing;

  /// The playing row's place when the queue last changed.
  int _playingAt = -1;

  /// A finger has moved the list since the order last changed: rows coming in above the one playing then move it.
  bool _userScrolled = false;

  /// A scroll gesture is under way, and whether it has asked what only a gesture asks.
  bool _scrolling = false;
  bool _askedThisGesture = false;

  int _indexOfPlaying() {
    final queue = widget.queue;
    return queue.items.indexWhere((item) => item.bvid == queue.playing);
  }

  void _queueChanged() {
    final queue = widget.queue;
    final order = queue.order;
    final playing = queue.playing;
    final at = _indexOfPlaying();
    if (order != _order) {
      // A new order keeps the offset, which would leave the one playing anywhere.
      _userScrolled = false;
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealPlaying(fromTop: true));
    } else if (playing != _playing) {
      // Picked elsewhere (landscape's 选集, the next one ending): bring it in if it isn't.
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealPlaying());
    } else if (at >= 0 && _playingAt >= 0 && at != _playingAt && !_userScrolled) {
      // 倒序's pages land above the one playing: it stays where it is.
      _keepPlaying(at - _playingAt);
    }
    _order = order;
    _playing = playing;
    _playingAt = at;
    // A 正序 page that leaves the list short still has the next asked for, unless it added nothing or failed: then only
    // a scroll asks on. 倒序 and 随机 ask whole runs, so one run never starts the next by itself.
    if (order == QueueOrder.forward && !queue.stalled && !queue.failed) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _nearEnd());
    }
  }

  /// Before the rows are laid out: a jump would be judged against the old, shorter list and spring back.
  void _keepPlaying(int rows) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    position.correctPixels(math.max(0, position.pixels + rows * QueueTheme.rowExtent));
  }

  /// The row playing in sight, just under the pinned rows, if it's below the list's first screen. [fromTop]: a row
  /// that fits the first screen takes the list back to its top, 收藏夹's count and 创建者 with it.
  void _revealPlaying({bool fromTop = false}) {
    if (!mounted || !_scroll.hasClients) return;
    final index = _indexOfPlaying();
    if (index < 0) return;
    final position = _scroll.position;
    final rowTop = _rowsStart + index * QueueTheme.rowExtent;
    if (fromTop && rowTop + QueueTheme.rowExtent <= position.viewportDimension) {
      if (position.pixels != 0) position.jumpTo(0);
      return;
    }
    final inSight =
        rowTop - _pinned >= position.pixels &&
        rowTop + QueueTheme.rowExtent <= position.pixels + position.viewportDimension;
    if (inSight) return;
    position.jumpTo(math.min(rowTop - _pinned, position.maxScrollExtent));
  }

  /// Near the list's end, the next page. Past a page that added no row, and for 倒序's and 随机's next run, only a
  /// finger's scroll asks, once a gesture.
  void _nearEnd({bool scrolled = false}) {
    if (!mounted || !_scroll.hasClients) return;
    final queue = widget.queue;
    if (!queue.hasMore || queue.loading || _scroll.position.extentAfter >= QueueTheme.loadMoreReach) return;
    if (queue.stalled || queue.order != QueueOrder.forward) {
      if (!scrolled || _askedThisGesture) return;
      _askedThisGesture = true;
    }
    unawaited(queue.loadMore());
  }

  /// A list's drag, for paging; its pull at the top is the sheet's ([SheetPull]).
  bool _scrolled(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) return false;
    switch (notification) {
      case ScrollStartNotification(dragDetails: _?):
        _scrolling = true;
        _userScrolled = true;
        _askedThisGesture = false;
      // Pushed on past the end, a list that can't scroll further still asks; pushing the pulled sheet back up doesn't.
      case OverscrollNotification(:final overscroll, dragDetails: _?) when overscroll > 0 && widget.drag.up:
        _nearEnd(scrolled: _scrolling);
      case ScrollEndNotification():
        _scrolling = false;
      case ScrollUpdateNotification():
        _nearEnd(scrolled: _scrolling);
      default:
        break;
    }
    return false;
  }

  void _turnOrder() => widget.queue.setOrder(nextQueueOrder(widget.queue.order));

  void _notYet() => showToast(context, '暂未开放');

  @override
  Widget build(BuildContext context) {
    final queue = widget.queue;
    final drag = widget.drag;
    final insets = MediaQuery.paddingOf(context);
    return Semantics(
      key: const ValueKey('queue-sheet-card'),
      container: true,
      explicitChildNodes: true,
      customSemanticsActions: {const CustomSemanticsAction(label: '收起'): widget.onFold},
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: QueueTheme.fill,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(QueueTheme.radius)),
        ),
        child: ListenableBuilder(
          listenable: queue,
          builder: (context, _) {
            final items = queue.items;
            final playing = queue.playing;
            final inks = QueueRowInks.sheet();
            return Stack(
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  top: _folder ? QueueTheme.titleRowHeight : QueueTheme.watchLaterListTop,
                  bottom: 0,
                  child: MediaQuery.removePadding(
                    context: context,
                    removeTop: true,
                    removeBottom: true,
                    child: SheetPull(
                      onStart: drag.start,
                      onUpdate: drag.update,
                      onEnd: drag.end,
                      child: NotificationListener<ScrollNotification>(
                        onNotification: _scrolled,
                        child: CustomScrollView(
                          key: const ValueKey('queue-sheet-list'),
                          controller: _scroll,
                          slivers: [
                            if (_folder) ...[
                              SliverFloatingHeader(
                                snapMode: FloatingHeaderSnapMode.scroll,
                                child: _Info(queue: queue, onLike: _notYet),
                              ),
                              PinnedHeaderSliver(
                                child: _Section(order: queue.order, onOrder: _turnOrder),
                              ),
                            ],
                            SliverFixedExtentList(
                              itemExtent: QueueTheme.rowExtent,
                              delegate: SliverChildBuilderDelegate((context, index) {
                                final item = items[index];
                                final now = item.bvid == playing;
                                return QueueRow(
                                  key: ValueKey('queue-row-${item.bvid}'),
                                  item: item,
                                  playing: now,
                                  divider: index > 0,
                                  inks: inks,
                                  onTap: () {
                                    if (!now) widget.onPlay(item);
                                  },
                                  onMore: _notYet,
                                );
                              }, childCount: items.length),
                            ),
                            SliverToBoxAdapter(
                              child: QueueFooter(
                                queue: queue,
                                ink: inks.footer,
                                link: inks.link,
                                spinner: const CupertinoActivityIndicator(),
                              ),
                            ),
                            SliverPadding(padding: EdgeInsets.only(bottom: insets.bottom)),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  height: QueueTheme.titleRowHeight,
                  child: GestureDetector(
                    key: const ValueKey('queue-sheet-header'),
                    behavior: HitTestBehavior.translucent,
                    // The sheet's own 收起 serves VoiceOver; a drag's scroll actions would move nothing.
                    excludeFromSemantics: true,
                    onVerticalDragStart: (_) => drag.start(),
                    onVerticalDragUpdate: (details) => drag.update(details.delta.dy),
                    onVerticalDragEnd: (details) => drag.end(details.primaryVelocity ?? 0),
                    onVerticalDragCancel: () => drag.end(0),
                    child: _TitleRow(queue: queue, onFold: widget.onFold, onOrder: _turnOrder),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// A line of text centred [centre] down, from [left].
Widget _centred({required double centre, required Widget child, double left = BiliMetrics.gutter, double? right}) =>
    Positioned(
      left: left,
      right: right,
      top: centre - _lineBox / 2,
      height: _lineBox,
      child: Align(alignment: Alignment.centerLeft, widthFactor: right == null ? 1 : null, child: child),
    );

const _lineBox = 30.0;

/// The grabber, the queue's name and ⌄; 稍后再看's count after the name and the order control before ⌄.
class _TitleRow extends StatelessWidget {
  const _TitleRow({required this.queue, required this.onFold, required this.onOrder});

  final PlayQueue queue;
  final VoidCallback onFold;
  final VoidCallback onOrder;

  @override
  Widget build(BuildContext context) {
    final watchLater = queue.kind == QueueKind.watchLater;
    final title = watchLater
        ? TextStyle(
            fontSize: QueueTheme.watchLaterTitleText,
            fontWeight: QueueTheme.watchLaterTitleWeight,
            color: QueueTheme.titleInk,
          )
        : TextStyle(fontSize: QueueTheme.titleText, color: QueueTheme.titleInk);
    const disc = QueueTheme.buttonRight + QueueTheme.button;
    return Stack(
      children: [
        Positioned(
          left: 0,
          right: 0,
          top: BiliMetrics.sheetGrabberTop,
          height: BiliMetrics.sheetGrabberHeight,
          child: Center(
            child: Container(
              width: BiliMetrics.sheetGrabberWidth,
              decoration: BoxDecoration(
                color: BiliColors.sheetGrabber,
                borderRadius: BorderRadius.circular(BiliMetrics.sheetGrabberHeight / 2),
              ),
            ),
          ),
        ),
        _centred(
          centre: QueueTheme.titleCentre,
          right: watchLater ? disc + QueueTheme.watchLaterOrderGap + _OrderControl.width : disc + BiliMetrics.gutter,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  queue.title,
                  key: const ValueKey('queue-sheet-title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: title,
                ),
              ),
              if (watchLater) ...[
                const SizedBox(width: QueueTheme.watchLaterCountGap),
                Text(
                  '(${queue.total}个视频)',
                  style: TextStyle(fontSize: QueueTheme.infoText, color: QueueTheme.infoInk),
                ),
              ],
            ],
          ),
        ),
        if (watchLater)
          Positioned(
            right: disc + QueueTheme.watchLaterOrderGap,
            top: QueueTheme.buttonCentre - QueueTheme.buttonTouch / 2,
            height: QueueTheme.buttonTouch,
            child: _OrderControl(order: queue.order, onTap: onOrder),
          ),
        Positioned(
          right: QueueTheme.buttonRight - (QueueTheme.buttonTouch - QueueTheme.button) / 2,
          top: QueueTheme.buttonCentre - QueueTheme.buttonTouch / 2,
          width: QueueTheme.buttonTouch,
          height: QueueTheme.buttonTouch,
          child: _Disc(
            key: const ValueKey('queue-sheet-fold'),
            label: '收起',
            onTap: onFold,
            child: QueueChevron(
              up: false,
              size: QueueTheme.foldGlyph,
              stroke: QueueTheme.foldStroke,
              color: QueueTheme.infoInk,
            ),
          ),
        ),
      ],
    );
  }
}

/// A 24 pt grey disc in a 44 pt touch box.
class _Disc extends StatelessWidget {
  const _Disc({super.key, required this.label, required this.onTap, required this.child});

  final String label;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: label,
    onTap: onTap,
    excludeSemantics: true,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Center(
        child: Container(
          width: QueueTheme.button,
          height: QueueTheme.button,
          alignment: Alignment.center,
          decoration: ShapeDecoration(color: QueueTheme.buttonFill, shape: const CircleBorder()),
          child: child,
        ),
      ),
    ),
  );
}

/// A 收藏夹's count, 创建者 and 👍, which scroll away and float back (305).
class _Info extends StatelessWidget {
  const _Info({required this.queue, required this.onLike});

  final PlayQueue queue;
  final VoidCallback onLike;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(fontSize: QueueTheme.infoText, color: QueueTheme.infoInk);
    final creator = queue.creator;
    return Container(
      key: const ValueKey('queue-sheet-info'),
      height: QueueTheme.infoHeight,
      color: QueueTheme.fill,
      child: Stack(
        children: [
          _centred(
            centre: QueueTheme.countCentre,
            child: Text('${queue.total}个视频', style: style),
          ),
          if (creator != null && creator.isNotEmpty)
            _centred(
              centre: QueueTheme.creatorCentre,
              right: QueueTheme.buttonRight + QueueTheme.buttonTouch,
              child: Text('创建者：$creator', maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
            ),
          Positioned(
            right: QueueTheme.buttonRight - (QueueTheme.buttonTouch - QueueTheme.button) / 2,
            top: QueueTheme.thumbCentre - QueueTheme.buttonTouch / 2,
            width: QueueTheme.buttonTouch,
            height: QueueTheme.buttonTouch,
            child: _Disc(
              key: const ValueKey('queue-sheet-like'),
              label: '点赞',
              onTap: onLike,
              child: Image.asset(
                QueueTheme.thumbAsset,
                width: QueueTheme.thumbWidth,
                color: QueueTheme.thumbInk,
                colorBlendMode: BlendMode.srcIn,
                excludeFromSemantics: true,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 选集 and the order control, pinned under the title row.
class _Section extends StatelessWidget {
  const _Section({required this.order, required this.onOrder});

  final QueueOrder order;
  final VoidCallback onOrder;

  @override
  Widget build(BuildContext context) => Container(
    height: QueueTheme.sectionHeight,
    color: QueueTheme.fill,
    padding: const EdgeInsets.only(left: BiliMetrics.gutter, right: QueueTheme.orderRight),
    child: Row(
      children: [
        Text(
          '选集',
          style: TextStyle(fontSize: QueueTheme.sectionText, color: BiliColors.text),
        ),
        const Spacer(),
        _OrderControl(order: order, onTap: onOrder),
      ],
    ),
  );
}

/// The order's glyph and name; a tap turns 正序 → 倒序 → 随机 → 正序.
class _OrderControl extends StatelessWidget {
  const _OrderControl({required this.order, required this.onTap});

  final QueueOrder order;
  final VoidCallback onTap;

  /// Its width with two characters of 12 pt, for the title row to keep clear of.
  static const width = BiliMetrics.sheetOrderGlyphWidth + QueueTheme.orderGap + 2 * QueueTheme.orderText;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: order.label,
    hint: '切换顺序',
    onTap: onTap,
    excludeSemantics: true,
    child: GestureDetector(
      key: const ValueKey('queue-sheet-order'),
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          QueueOrderGlyph(order: order, color: QueueTheme.orderInk),
          const SizedBox(width: QueueTheme.orderGap),
          Text(
            order.label,
            style: TextStyle(fontSize: QueueTheme.orderText, color: QueueTheme.orderInk),
          ),
        ],
      ),
    ),
  );
}

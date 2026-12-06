import 'package:flutter/widgets.dart';

import '../../shared/theme.dart';
import '../intro/collection_row.dart' show PlayingBars;
import 'play_queue.dart';

/// The queue's sheet folded (297): a white card over the page's bottom with the queue's name, the moving bars while
/// one of its videos plays, `N个视频` and ⌃. A tap opens the sheet again; a drag up lifts it.
class QueueBar extends StatelessWidget {
  const QueueBar({
    super.key,
    required this.queue,
    required this.onOpen,
    required this.onDragStart,
    required this.onDrag,
    required this.onDragEnd,
  });

  final PlayQueue queue;
  final VoidCallback onOpen;
  final VoidCallback onDragStart;
  final ValueChanged<double> onDrag;

  /// The let-go's speed in points a second, down positive.
  final ValueChanged<double> onDragEnd;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: queue,
    builder: (context, _) {
      final count = '${queue.total}个视频';
      // The session names any video the page opens, a related one outside the queue too.
      final playing = queue.playing;
      final playsOne = playing != null && queue.itemOf(playing) != null;
      final title = TextStyle(fontSize: QueueTheme.barTitleText, color: QueueTheme.titleInk);
      return Semantics(
        button: true,
        label: '${queue.title} $count',
        hint: '展开',
        onTap: onOpen,
        excludeSemantics: true,
        child: GestureDetector(
          key: const ValueKey('queue-bar'),
          behavior: HitTestBehavior.opaque,
          onTap: onOpen,
          onVerticalDragStart: (_) => onDragStart(),
          onVerticalDragUpdate: (details) => onDrag(details.delta.dy),
          onVerticalDragEnd: (details) => onDragEnd(details.primaryVelocity ?? 0),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: QueueTheme.fill,
              borderRadius: BorderRadius.circular(QueueTheme.barRadius),
              boxShadow: const [BoxShadow(color: QueueTheme.barShadow, blurRadius: QueueTheme.barShadowBlur)],
            ),
            child: Padding(
              padding: const EdgeInsets.only(
                left: QueueTheme.barTitleLead,
                right: QueueTheme.barChevronRight,
                bottom: 2 * QueueTheme.barRise,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(queue.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: title),
                  ),
                  Text.rich(
                    TextSpan(
                      children: [
                        if (playsOne)
                          WidgetSpan(
                            alignment: PlaceholderAlignment.aboveBaseline,
                            baseline: TextBaseline.alphabetic,
                            child: Transform.translate(
                              offset: const Offset(0, QueueTheme.barBarsDrop),
                              child: Padding(
                                padding: const EdgeInsets.only(right: QueueTheme.barBarsGap),
                                // The bars draw 30 frames a second, and the page under the bar none.
                                child: RepaintBoundary(
                                  key: const ValueKey('queue-bar-bars'),
                                  child: PlayingBars.standing(
                                    color: QueueTheme.barsInk,
                                    height: QueueTheme.barsHeight,
                                    pitch: QueueTheme.barBarsPitch,
                                    barWidth: QueueTheme.barWidth,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        TextSpan(text: count),
                      ],
                    ),
                    style: TextStyle(fontSize: QueueTheme.barCountText, color: QueueTheme.infoInk),
                  ),
                  const SizedBox(width: QueueTheme.barChevronGap),
                  QueueChevron(
                    up: true,
                    size: QueueTheme.barChevron,
                    stroke: QueueTheme.barChevronStroke,
                    color: QueueTheme.infoInk,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// A thin ⌃ or ⌄ with round ends: the bar's and the sheet's fold button's.
class QueueChevron extends StatelessWidget {
  const QueueChevron({super.key, required this.up, required this.size, required this.stroke, required this.color});

  final bool up;
  final Size size;
  final double stroke;
  final Color color;

  @override
  Widget build(BuildContext context) => CustomPaint(size: size, painter: _ChevronPainter(up, stroke, color));
}

class _ChevronPainter extends CustomPainter {
  const _ChevronPainter(this.up, this.stroke, this.color);

  final bool up;
  final double stroke;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final inset = stroke / 2;
    final top = inset;
    final bottom = size.height - inset;
    final path = Path()
      ..moveTo(inset, up ? bottom : top)
      ..lineTo(size.width / 2, up ? top : bottom)
      ..lineTo(size.width - inset, up ? bottom : top);
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_ChevronPainter oldDelegate) =>
      oldDelegate.up != up || oldDelegate.stroke != stroke || oldDelegate.color != color;
}

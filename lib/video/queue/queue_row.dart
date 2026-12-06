import 'dart:async';

import 'package:bili_core/logic.dart' show CountFormat, TimeFormat;
import 'package:flutter/widgets.dart';

import '../../player_ui/panels/panel_glyphs.dart';
import '../../shared/remote_image.dart';
import '../../shared/theme.dart';
import '../intro/collection_row.dart' show PlayingBars;
import 'play_queue.dart';

/// The inks a row draws in: the sheet's follow the app's palette (296), landscape's 选集 keeps the night one (298).
@immutable
final class QueueRowInks {
  const QueueRowInks({
    required this.text,
    required this.meta,
    required this.playing,
    required this.rule,
    required this.progress,
    required this.footer,
    required this.bars,
    required this.link,
  });

  QueueRowInks.sheet()
    : text = BiliColors.text,
      meta = BiliColors.secondaryText,
      playing = QueueTheme.playing,
      rule = BiliColors.divider,
      progress = QueueTheme.progress,
      footer = QueueTheme.footerInk,
      bars = QueueTheme.barsInk,
      link = BiliColors.link;

  static const panel = QueueRowInks(
    text: QueueTheme.panelText,
    meta: QueueTheme.panelMeta,
    playing: QueueTheme.panelPlaying,
    rule: QueueTheme.panelRule,
    progress: QueueTheme.panelProgress,
    footer: QueueTheme.panelFooter,
    bars: QueueTheme.panelPlaying,
    link: QueueTheme.panelLink,
  );

  final Color text;
  final Color meta;
  final Color playing;
  final Color rule;
  final Color progress;
  final Color footer;
  final Color bars;

  /// 点击重试's.
  final Color link;
}

/// A video of the queue as 296 and 298 draw it, [QueueTheme.rowExtent] tall: the cover with its duration and watched
/// line, the title in two lines (pink after the moving bars while it plays), the uploader, the counts and, in the
/// sheet, ⋮. Every row but the first has the hairline over it.
class QueueRow extends StatelessWidget {
  const QueueRow({
    super.key,
    required this.item,
    required this.playing,
    required this.divider,
    required this.inks,
    required this.onTap,
    this.onMore,
    this.danmaku = true,
    this.textRight = BiliMetrics.gutter,
  });

  final QueueItem item;
  final bool playing;
  final bool divider;
  final QueueRowInks inks;
  final VoidCallback onTap;

  /// ⋮, drawn only with it.
  final VoidCallback? onMore;

  /// The danmaku count after the plays; landscape's 选集 has none.
  final bool danmaku;

  /// Where the text ends before the row's right edge.
  final double textRight;

  @override
  Widget build(BuildContext context) {
    final meta = TextStyle(fontSize: BiliMetrics.sheetMetaText, height: BiliMetrics.sheetLineHeight, color: inks.meta);
    final titleStyle = TextStyle(
      fontSize: BiliMetrics.sheetEpisodeTitleText,
      height: BiliMetrics.sheetEpisodeTitleLine / BiliMetrics.sheetEpisodeTitleText,
      color: playing ? inks.playing : inks.text,
    );
    final onMore = this.onMore;
    return Semantics(
      button: true,
      selected: playing,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: QueueTheme.rowExtent,
          margin: const EdgeInsets.only(left: BiliMetrics.gutter),
          padding: const EdgeInsets.only(top: BiliMetrics.sheetRowPad),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: divider ? inks.rule : BiliColors.clear, width: BiliMetrics.panelHairline),
            ),
          ),
          child: Stack(
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: BiliMetrics.sheetCoverGap,
                children: [
                  _QueueCover(item: item, progressInk: inks.progress),
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.only(right: textRight),
                      child: SizedBox(
                        height: BiliMetrics.sheetCoverHeight,
                        child: Stack(
                          children: [
                            Positioned(
                              top: BiliMetrics.sheetEpisodeTitleTop,
                              left: 0,
                              right: 0,
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    if (playing)
                                      WidgetSpan(
                                        alignment: PlaceholderAlignment.aboveBaseline,
                                        baseline: TextBaseline.alphabetic,
                                        child: Padding(
                                          padding: const EdgeInsets.only(
                                            left: QueueTheme.barsLead,
                                            right: QueueTheme.barsGap,
                                            bottom: QueueTheme.barsLift,
                                          ),
                                          // The bars draw 30 frames a second; the rest of the list draws none.
                                          child: RepaintBoundary(
                                            key: const ValueKey('queue-row-bars'),
                                            child: PlayingBars.standing(
                                              color: inks.bars,
                                              height: QueueTheme.barsHeight,
                                              pitch: QueueTheme.barPitch,
                                              barWidth: QueueTheme.barWidth,
                                            ),
                                          ),
                                        ),
                                      ),
                                    TextSpan(text: item.title),
                                  ],
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: titleStyle,
                                strutStyle: BiliFonts.strutOf(context, titleStyle),
                              ),
                            ),
                            if (item.ownerName.isNotEmpty)
                              _line(
                                QueueTheme.upCentre,
                                Row(
                                  children: [
                                    const SizedBox(width: BiliMetrics.sheetCountLead),
                                    Image.asset(
                                      QueueTheme.upAsset,
                                      width: QueueTheme.upWidth,
                                      height: QueueTheme.upHeight,
                                      color: inks.meta,
                                      colorBlendMode: BlendMode.srcIn,
                                      excludeFromSemantics: true,
                                    ),
                                    const SizedBox(width: QueueTheme.upGap),
                                    Flexible(
                                      child: Text(
                                        item.ownerName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: meta,
                                        strutStyle: BiliFonts.strutOf(context, meta),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            _line(
                              BiliMetrics.sheetCountsCentre,
                              Row(
                                children: [
                                  const SizedBox(width: BiliMetrics.sheetCountLead),
                                  PanelGlyph(PanelGlyphKind.views, color: inks.meta),
                                  const SizedBox(width: BiliMetrics.sheetCountGap),
                                  Text(CountFormat.short(item.views ?? 0), style: meta),
                                  if (danmaku) ...[
                                    const SizedBox(width: BiliMetrics.sheetCountSpacing),
                                    PanelGlyph(PanelGlyphKind.danmaku, color: inks.meta),
                                    const SizedBox(width: BiliMetrics.sheetCountGap),
                                    Text(CountFormat.short(item.danmaku ?? 0), style: meta),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (onMore != null)
                Positioned(
                  right: QueueTheme.moreRight - QueueTheme.buttonTouch / 2,
                  top: BiliMetrics.sheetCountsCentre - QueueTheme.buttonTouch / 2,
                  width: QueueTheme.buttonTouch,
                  height: QueueTheme.buttonTouch,
                  child: Semantics(
                    button: true,
                    label: '更多',
                    onTap: onMore,
                    excludeSemantics: true,
                    child: GestureDetector(
                      key: ValueKey('queue-row-more-${item.bvid}'),
                      behavior: HitTestBehavior.opaque,
                      onTap: onMore,
                      child: CustomPaint(painter: _MorePainter(QueueTheme.moreInk)),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// A line of text centred [centre] below the cover's top.
  static Widget _line(double centre, Widget child) => Positioned(
    left: 0,
    right: 0,
    top: centre - BiliMetrics.sheetMetaLine / 2,
    height: BiliMetrics.sheetMetaLine,
    child: Align(alignment: Alignment.centerLeft, child: child),
  );
}

class _QueueCover extends StatelessWidget {
  const _QueueCover({required this.item, required this.progressInk});

  final QueueItem item;
  final Color progressInk;

  /// The share of the video watched: all of it at -1, nothing without a duration.
  static double? watched(QueueItem item) {
    final progress = item.progress;
    final duration = item.duration;
    if (progress == null || progress == 0) return null;
    if (progress < 0) return 1;
    if (duration == null || duration <= 0) return null;
    return (progress / duration).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final duration = item.duration;
    final share = watched(item);
    return SizedBox(
      width: BiliMetrics.sheetCoverWidth,
      height: BiliMetrics.sheetCoverHeight,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(BiliMetrics.cardRadius),
        child: Stack(
          fit: StackFit.expand,
          children: [
            RemoteImage(
              item.cover,
              size: const Size(BiliMetrics.sheetCoverWidth, BiliMetrics.sheetCoverHeight),
              cover: true,
            ),
            if (duration != null && duration > 0)
              Positioned(
                right: BiliMetrics.sheetBadgeInsetX,
                bottom: BiliMetrics.sheetBadgeInsetY,
                height: QueueTheme.badgeHeight,
                child: Container(
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(horizontal: QueueTheme.badgePad),
                  decoration: BoxDecoration(
                    color: BiliColors.coverShade,
                    borderRadius: BorderRadius.circular(BiliMetrics.sheetBadgeRadius),
                  ),
                  child: Text(
                    TimeFormat.clock(duration.toDouble()),
                    style: const TextStyle(fontSize: BiliMetrics.sheetBadgeText, height: 1, color: BiliColors.onCover),
                  ),
                ),
              ),
            if (share != null)
              Positioned(
                key: const ValueKey('queue-row-progress'),
                left: 0,
                right: 0,
                bottom: 0,
                height: QueueTheme.progressHeight,
                child: ColoredBox(
                  color: QueueTheme.progressTrack,
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: share,
                    child: ColoredBox(color: progressInk),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// ⋮, centred in its touch box.
class _MorePainter extends CustomPainter {
  const _MorePainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final centre = size.center(Offset.zero);
    final paint = Paint()..color = color;
    for (final step in const [-1, 0, 1]) {
      canvas.drawCircle(centre.translate(0, step * QueueTheme.morePitch), QueueTheme.moreDot / 2, paint);
    }
  }

  @override
  bool shouldRepaint(_MorePainter oldDelegate) => oldDelegate.color != color;
}

/// The end of the list: 内容到底啦 under the last row (296, 298), the small spinner while a page is on its way, after
/// a failed page the app's 加载失败，点击重试, a tap asking for that page once, and 搜索's 加载更多 where only the user
/// asks on (past a page that added nothing, or before 倒序's or 随机's next run).
class QueueFooter extends StatelessWidget {
  const QueueFooter({super.key, required this.queue, required this.ink, required this.link, this.spinner});

  final PlayQueue queue;
  final Color ink;
  final Color link;

  /// What shows while a page is on its way.
  final Widget? spinner;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(fontSize: BiliMetrics.sheetFooterText, height: BiliMetrics.sheetLineHeight, color: ink);
    return SizedBox(
      height: 2 * (QueueTheme.footerCentre - BiliMetrics.sheetRowPad),
      child: queue.failed && !queue.loading
          ? Semantics(
              button: true,
              label: '加载失败，点击重试',
              onTap: _retry,
              excludeSemantics: true,
              child: GestureDetector(
                key: const ValueKey('queue-retry'),
                behavior: HitTestBehavior.opaque,
                onTap: _retry,
                child: Center(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        const TextSpan(text: '加载失败，'),
                        TextSpan(
                          text: '点击重试',
                          style: TextStyle(color: link),
                        ),
                      ],
                    ),
                    style: style,
                  ),
                ),
              ),
            )
          : queue.loading
          ? Center(child: spinner)
          : !queue.hasMore
          ? Center(
              child: Text('内容到底啦', key: const ValueKey('queue-end'), style: style),
            )
          : queue.stalled || queue.order != QueueOrder.forward
          ? Semantics(
              button: true,
              label: '加载更多',
              onTap: _loadMore,
              excludeSemantics: true,
              child: GestureDetector(
                key: const ValueKey('queue-load-more'),
                behavior: HitTestBehavior.opaque,
                onTap: _loadMore,
                child: Center(
                  child: Text('加载更多', style: style.copyWith(color: link)),
                ),
              ),
            )
          : null,
    );
  }

  void _retry() => unawaited(queue.retry());

  void _loadMore() => unawaited(queue.loadMore());
}

/// The order control's glyph: 正序 and 倒序 share the sort lines, their arrow pointing down (296) or up (304); 随机
/// has the icon font's shuffle.
class QueueOrderGlyph extends StatelessWidget {
  const QueueOrderGlyph({super.key, required this.order, required this.color});

  final QueueOrder order;
  final Color color;

  @override
  Widget build(BuildContext context) => switch (order) {
    QueueOrder.forward => PanelGlyph(PanelGlyphKind.order, key: const ValueKey('queue-order-forward'), color: color),
    QueueOrder.reverse => PanelGlyph(
      PanelGlyphKind.reverseOrder,
      key: const ValueKey('queue-order-reverse'),
      color: color,
    ),
    QueueOrder.shuffle => Image.asset(
      QueueTheme.shuffleAsset,
      key: const ValueKey('queue-order-shuffle'),
      width: BiliMetrics.sheetOrderGlyphWidth,
      color: color,
      colorBlendMode: BlendMode.srcIn,
      excludeFromSemantics: true,
    ),
  };
}

/// The next order a tap on the control turns to: 正序, 倒序, 随机, then 正序 again.
QueueOrder nextQueueOrder(QueueOrder order) => QueueOrder.values[(order.index + 1) % QueueOrder.values.length];

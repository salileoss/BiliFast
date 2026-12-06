import 'dart:async';
import 'dart:math' as math;

import 'package:bili_core/api.dart' show UgcSeason;
import 'package:bili_core/logic.dart' show CountFormat, TimeFormat;
import 'package:flutter/cupertino.dart' show CupertinoActivityIndicator;
import 'package:flutter/material.dart' show Icons;
import 'package:flutter/widgets.dart';

import '../../app/form_factor.dart';
import '../../shared/action_glyphs.dart';
import '../../shared/remote_image.dart';
import '../../shared/theme.dart';
import '../../video/actions/video_actions.dart';
import '../../video/page_details.dart';
import '../../video/player_session.dart';
import '../../video/queue/play_queue.dart';
import '../../video/queue/queue_row.dart';
import 'panel_glyphs.dart';
import 'panel_parts.dart';

/// 选集: the parts of a video in parts, or else the 合集 section holding it (port of BiliNative `EpisodesPanel.swift`).
/// Dark cards at the right in landscape, or the page's queue there when it plays through one (298); in portrait the
/// official app's light sheet (19), which this fills below its grabber, with the 合集's share circle and 收藏 once the
/// page's actions exist.
class EpisodesPanel extends StatefulWidget {
  const EpisodesPanel({super.key, required this.session, required this.close, this.details, this.light = false});

  final PlayerSession session;
  final VoidCallback close;
  final bool light;

  /// The page's actions for the 合集's share and 收藏; null outside a video page.
  final PageDetails? details;

  /// The cover rows' date: month and day this year, with the year before that.
  static String date(int unix, {DateTime? now}) {
    final day = DateTime.fromMillisecondsSinceEpoch(unix * 1000);
    final year = (now ?? DateTime.now()).year == day.year ? '' : '${day.year}年';
    return '$year${day.month}月${day.day}日';
  }

  @override
  State<EpisodesPanel> createState() => _EpisodesPanelState();
}

class _EpisodesPanelState extends State<EpisodesPanel> {
  final _current = GlobalKey();
  var _reversed = false;
  var _introOpen = false;

  @override
  void initState() {
    super.initState();
    // A long list opens on the one playing rather than at P1.
    _revealCurrent();
  }

  void _revealCurrent() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (_current.currentContext case final current? when mounted) {
      Scrollable.ensureVisible(current, alignment: 0.3);
    }
  });

  /// Turned round, the list keeps its offset, which would leave the one playing out of view.
  void _toggleOrder() {
    setState(() => _reversed = !_reversed);
    _revealCurrent();
  }

  void _choose(Episode episode) {
    if (!episode.current) widget.session.playEpisode(episode);
    widget.close();
  }

  void _chooseQueued(PlayQueue queue, QueueItem item) {
    if (item.bvid != queue.playing) widget.session.playQueued(item);
    widget.close();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.light) return _light();
    // The iPad keeps its parts and 合集 here: 298 is the phone's.
    return switch (widget.session.queue) {
      final queue? when !FormFactor.of(context).isPad => _QueueList(
        queue: queue,
        onChoose: (item) => _chooseQueued(queue, item),
      ),
      _ => _dark(),
    };
  }

  Widget _dark() => Padding(
    padding: const EdgeInsets.only(top: BiliMetrics.panelHeaderTop),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const PanelHeader(title: '选集'),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: BiliMetrics.panelGap,
          children: [
            for (final (index, episode) in widget.session.episodes.indexed)
              PanelReveal(
                key: episode.current ? _current : null,
                order: index,
                child: PanelCardRow(
                  title: episode.title,
                  selected: episode.current,
                  trailing: switch (episode.duration) {
                    final seconds? when seconds > 0 => Text(
                      TimeFormat.clock(seconds.toDouble()),
                      style: const TextStyle(fontSize: BiliMetrics.panelDetailText, color: BiliColors.panelSecondary),
                    ),
                    _ => null,
                  },
                  onTap: () => _choose(episode),
                ),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _light() {
    final session = widget.session;
    final UgcSeason? season = session.episodesAreParts ? null : session.detail?.season;
    final episodes = _reversed ? session.episodes.reversed.toList() : session.episodes;
    final title = season == null || season.title.isEmpty ? '选集' : season.title;
    final header = EpisodesSheetHeader(title: title, close: widget.close);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (season == null)
          header
        else
          // The list starts a little into the header's empty bottom, so the share circle's top isn't clipped.
          SizedBox(
            height: BiliMetrics.sheetHeaderHeight - VerticalActionTheme.sheetLift,
            child: OverflowBox(alignment: Alignment.topCenter, maxHeight: BiliMetrics.sheetHeaderHeight, child: header),
          ),
        Expanded(
          child: SingleChildScrollView(
            padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom + BiliMetrics.gutter),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (season != null) ...[_seasonTop(season.intro), _section()],
                for (final (index, episode) in episodes.indexed)
                  PanelReveal(
                    key: episode.current ? _current : null,
                    order: index,
                    child: season == null
                        ? _PartRow(episode: episode, divider: index > 0, onTap: () => _choose(episode))
                        : _CoverRow(
                            episode: episode,
                            top: index == 0 ? BiliMetrics.sheetListTop : BiliMetrics.sheetRowPad,
                            divider: index > 0,
                            onTap: () => _choose(episode),
                          ),
                  ),
                if (season != null) ...[
                  const SizedBox(height: BiliMetrics.sheetFooterTop),
                  Text('内容到底啦', textAlign: TextAlign.center, style: _footer),
                  const SizedBox(height: BiliMetrics.sheetFooterGap),
                  Text('仅展示本App中可查看的稿件', textAlign: TextAlign.center, style: _footer),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  static TextStyle get _footer => TextStyle(
    fontSize: BiliMetrics.sheetFooterText,
    height: BiliMetrics.sheetLineHeight,
    color: BiliColors.sheetHint,
  );

  static TextStyle get _introStyle => TextStyle(
    fontSize: BiliMetrics.sheetIntroText,
    height: BiliMetrics.sheetLineHeight,
    color: BiliColors.secondaryText,
  );

  static TextStyle get _more => TextStyle(color: BiliColors.text);

  /// The description with the share circle and 收藏 at the right of its first line, which keeps their height even
  /// with no description.
  Widget _seasonTop(String intro) => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: VerticalActionTheme.sheetShare),
    child: Stack(
      children: [
        if (intro.isEmpty) const SizedBox(width: double.infinity) else _intro(intro),
        Positioned(
          top: 0,
          right: BiliMetrics.gutter,
          height: VerticalActionTheme.sheetShare,
          child: _SeasonActions(details: widget.details),
        ),
      ],
    ),
  );

  /// The 合集's description on one line ending in 展开, leaving the right for the share circle and 收藏.
  Widget _intro(String intro) => Padding(
    padding: const EdgeInsets.only(
      left: BiliMetrics.gutter,
      right: BiliMetrics.sheetIntroTrailing,
      top: BiliMetrics.sheetIntroTop + VerticalActionTheme.sheetLift,
    ),
    child: Semantics(
      button: true,
      child: GestureDetector(
        key: const ValueKey('sheet-intro'),
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() => _introOpen = !_introOpen),
        child: _introOpen
            ? Text.rich(
                TextSpan(
                  children: [
                    TextSpan(text: '$intro '),
                    TextSpan(text: '收起', style: _more),
                  ],
                ),
                style: _introStyle,
                strutStyle: BiliFonts.strutOf(context, _introStyle),
              )
            : Row(
                children: [
                  Flexible(
                    child: Text(
                      intro,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _introStyle,
                      strutStyle: BiliFonts.strutOf(context, _introStyle),
                    ),
                  ),
                  Text('展开', style: _introStyle.merge(_more)),
                ],
              ),
      ),
    ),
  );

  Widget _section() => Padding(
    padding: const EdgeInsets.only(
      left: BiliMetrics.sheetSectionLead,
      right: BiliMetrics.sheetOrderTrailing,
      top: BiliMetrics.sheetSectionTop,
    ),
    child: SizedBox(
      height: BiliMetrics.sheetSectionHeight,
      child: Row(
        children: [
          Text(
            '选集',
            style: TextStyle(
              fontSize: BiliMetrics.sheetSectionText,
              height: BiliMetrics.sheetLineHeight,
              color: BiliColors.text,
            ),
          ),
          const Spacer(),
          Semantics(
            button: true,
            child: GestureDetector(
              key: const ValueKey('sheet-order'),
              behavior: HitTestBehavior.opaque,
              onTap: _toggleOrder,
              child: SizedBox(
                height: BiliMetrics.sheetSectionHeight,
                child: Row(
                  spacing: BiliMetrics.sheetOrderGap,
                  children: [
                    PanelGlyph(PanelGlyphKind.order, color: BiliColors.secondaryText),
                    Text(_reversed ? '倒序' : '正序', style: _introStyle),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Landscape's 选集 on a page playing through a 收藏夹 or 稍后再看 (298): the black header, then the queue's rows in
/// the night palette, the one playing pink after the moving bars, and 内容到底啦, in a strip of its own height
/// ([PanelFrame.ownScroll]) where the rows scroll under the header, built as they come into sight. It opens on the one
/// playing; the list's end asks for the queue's next page.
class _QueueList extends StatefulWidget {
  const _QueueList({required this.queue, required this.onChoose});

  final PlayQueue queue;
  final ValueChanged<QueueItem> onChoose;

  @override
  State<_QueueList> createState() => _QueueListState();
}

class _QueueListState extends State<_QueueList> {
  final _scroll = ScrollController();

  /// A finger's scroll is under way, and whether it has asked what only a gesture asks.
  bool _scrolling = false;
  bool _askedThisGesture = false;

  /// A finger has moved the list since the order last changed: rows coming in above the one playing then move it.
  bool _userScrolled = false;

  /// The order, the one playing and its place when the queue last changed.
  QueueOrder? _order;
  String? _playing;
  int _playingAt = -1;

  int _indexOfPlaying() {
    final queue = widget.queue;
    return queue.items.indexWhere((item) => item.bvid == queue.playing);
  }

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
  void didUpdateWidget(_QueueList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.queue, widget.queue)) return;
    oldWidget.queue.removeListener(_queueChanged);
    widget.queue.addListener(_queueChanged);
    _order = widget.queue.order;
    _playing = widget.queue.playing;
    _playingAt = _indexOfPlaying();
  }

  @override
  void dispose() {
    widget.queue.removeListener(_queueChanged);
    _scroll.dispose();
    super.dispose();
  }

  /// A 正序 page that leaves the list short has the next asked for, unless it added nothing or failed; 倒序 and 随机 ask
  /// whole runs, so one run never starts the next by itself.
  void _queueChanged() {
    final queue = widget.queue;
    final order = queue.order;
    final playing = queue.playing;
    final at = _indexOfPlaying();
    if (order != _order) {
      _userScrolled = false;
    } else if (playing == _playing && at >= 0 && _playingAt >= 0 && at != _playingAt && !_userScrolled) {
      // 倒序's pages land above the one playing: it stays where it is.
      _keepPlaying(at - _playingAt);
    }
    _order = order;
    _playing = playing;
    _playingAt = at;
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

  /// The one playing about a third of the way down, as [Scrollable.ensureVisible] at 0.3 would put it.
  void _revealPlaying() {
    if (!mounted || !_scroll.hasClients) return;
    final queue = widget.queue;
    final index = queue.items.indexWhere((item) => item.bvid == queue.playing);
    if (index < 0) return;
    final position = _scroll.position;
    final target = index * QueueTheme.rowExtent - 0.3 * (position.viewportDimension - QueueTheme.rowExtent);
    position.jumpTo(target.clamp(0.0, position.maxScrollExtent));
  }

  /// Near the end, the next page. Past a page that added no row, and for 倒序's and 随机's next run, only a finger's
  /// scroll asks, once a gesture.
  void _nearEnd({bool scrolled = false}) {
    if (!mounted || !_scroll.hasClients) return;
    final queue = widget.queue;
    final position = _scroll.position;
    if (!position.hasContentDimensions || !queue.hasMore || queue.loading) return;
    if (position.extentAfter >= QueueTheme.loadMoreReach) return;
    if (queue.stalled || queue.order != QueueOrder.forward) {
      if (!scrolled || _askedThisGesture) return;
      _askedThisGesture = true;
    }
    unawaited(queue.loadMore());
  }

  bool _scrolled(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    switch (notification) {
      case ScrollStartNotification(dragDetails: _?):
        _scrolling = true;
        _userScrolled = true;
        _askedThisGesture = false;
      case ScrollEndNotification():
        _scrolling = false;
      // Pushed on past the end, a list that can't scroll further still asks.
      case ScrollUpdateNotification() || OverscrollNotification():
        _nearEnd(scrolled: _scrolling);
      default:
        break;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final header = Container(
      height: QueueTheme.panelHeaderHeight,
      color: QueueTheme.panelHeader,
      padding: const EdgeInsets.only(left: QueueTheme.panelTitleLead),
      alignment: Alignment.centerLeft,
      child: Transform.translate(
        offset: const Offset(0, QueueTheme.panelTitleCentre - QueueTheme.panelHeaderHeight / 2),
        child: const Text(
          '选集',
          style: TextStyle(fontSize: QueueTheme.panelTitleText, color: QueueTheme.panelTitleInk),
        ),
      ),
    );
    final bottom = MediaQuery.paddingOf(context).bottom;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: _scrolled,
            child: ListenableBuilder(
              listenable: widget.queue,
              builder: (context, _) {
                final queue = widget.queue;
                final items = queue.items;
                return CustomScrollView(
                  key: const ValueKey('queue-panel-list'),
                  controller: _scroll,
                  slivers: [
                    SliverFixedExtentList(
                      itemExtent: QueueTheme.rowExtent,
                      delegate: SliverChildBuilderDelegate((context, index) {
                        final item = items[index];
                        final playing = item.bvid == queue.playing;
                        return PanelReveal(
                          order: index,
                          child: QueueRow(
                            key: ValueKey('queue-panel-row-${item.bvid}'),
                            item: item,
                            playing: playing,
                            divider: index > 0,
                            inks: QueueRowInks.panel,
                            danmaku: false,
                            textRight: QueueTheme.panelTextRight,
                            onTap: () => widget.onChoose(item),
                          ),
                        );
                      }, childCount: items.length),
                    ),
                    SliverToBoxAdapter(
                      child: QueueFooter(
                        queue: queue,
                        ink: QueueRowInks.panel.footer,
                        link: QueueRowInks.panel.link,
                        spinner: const CupertinoActivityIndicator(color: QueueTheme.panelTitleInk),
                      ),
                    ),
                    SliverPadding(padding: EdgeInsets.only(bottom: bottom)),
                  ],
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// 19's grey share circle and pink 收藏 (★ 已收藏 once subscribed), once the actions exist. Until the relation says
/// subscribed, 收藏 reads as not, and a tap is always the actions' to judge: logged out they ask for a login.
class _SeasonActions extends StatelessWidget {
  const _SeasonActions({required this.details});

  final PageDetails? details;

  @override
  Widget build(BuildContext context) {
    final details = this.details;
    if (details == null) return const SizedBox.shrink();
    final still = MediaQuery.disableAnimationsOf(context);
    return ListenableBuilder(
      listenable: details,
      builder: (context, _) {
        final actions = details.actions;
        return AnimatedSwitcher(
          duration: still ? Duration.zero : const Duration(milliseconds: 220),
          switchInCurve: Curves.easeOut,
          layoutBuilder: (current, previous) =>
              Stack(alignment: Alignment.centerRight, children: [...previous, ?current]),
          child: actions == null
              ? const SizedBox.shrink()
              : ListenableBuilder(
                  key: ObjectKey(actions),
                  listenable: actions,
                  builder: (context, _) => _row(actions, still: still),
                ),
        );
      },
    );
  }

  Widget _row(VideoActions actions, {required bool still}) {
    final on = actions.seasonFavourited ?? false;
    final label = on ? '已收藏' : '收藏';
    final colour = on ? VerticalActionTheme.sheetSubscribedLabel : VerticalActionTheme.sheetPillLabel;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _SheetTap(
          key: const ValueKey('sheet-share'),
          label: '分享',
          onTap: () => actions.ask(ActionPrompt.share),
          child: Container(
            width: VerticalActionTheme.sheetShare,
            height: VerticalActionTheme.sheetShare,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: BiliColors.sheetCloseFill, shape: BoxShape.circle),
            child: ActionIcon(
              ActionGlyph.share,
              solid: false,
              size: VerticalActionTheme.sheetShareGlyph,
              color: BiliColors.text,
            ),
          ),
        ),
        const SizedBox(width: VerticalActionTheme.sheetGap),
        _SheetTap(
          key: const ValueKey('sheet-favourite'),
          label: label,
          onTap: actions.toggleSeasonFavourite,
          child: AnimatedContainer(
            duration: still ? Duration.zero : const Duration(milliseconds: 220),
            curve: Curves.easeOut,
            height: VerticalActionTheme.sheetPillHeight,
            padding: const EdgeInsets.symmetric(horizontal: VerticalActionTheme.sheetPillPad),
            decoration: ShapeDecoration(
              color: on ? VerticalActionTheme.sheetSubscribedFill : VerticalActionTheme.sheetPill,
              shape: const StadiumBorder(),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ActionIcon(ActionGlyph.favourite, solid: on, size: VerticalActionTheme.sheetStar, color: colour),
                const SizedBox(width: VerticalActionTheme.sheetStarGap),
                Text(
                  label,
                  style: TextStyle(fontSize: VerticalActionTheme.sheetPillText, height: 1, color: colour),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// A button in the light sheet: shrinks under the finger and answers accessibility presses.
class _SheetTap extends StatefulWidget {
  const _SheetTap({super.key, required this.label, required this.onTap, required this.child});

  final String label;
  final VoidCallback onTap;
  final Widget child;

  @override
  State<_SheetTap> createState() => _SheetTapState();
}

class _SheetTapState extends State<_SheetTap> {
  var _pressed = false;

  void _press(bool pressed) {
    if (_pressed != pressed) setState(() => _pressed = pressed);
  }

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: widget.label,
    onTap: widget.onTap,
    excludeSemantics: true,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _press(true),
      onTapUp: (_) => _press(false),
      onTapCancel: () => _press(false),
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _pressed ? BiliMetrics.chromePressedScale : 1,
        duration: Duration(milliseconds: _pressed ? 90 : 260),
        curve: _pressed ? Curves.easeOut : Curves.elasticOut,
        child: widget.child,
      ),
    ),
  );
}

/// A 合集 episode as 19 draws it: the cover with its duration, then the title, the date and the counts.
class _CoverRow extends StatelessWidget {
  const _CoverRow({required this.episode, required this.top, required this.divider, required this.onTap});

  final Episode episode;
  final double top;
  final bool divider;
  final VoidCallback onTap;

  static TextStyle get _meta => TextStyle(
    fontSize: BiliMetrics.sheetMetaText,
    height: BiliMetrics.sheetLineHeight,
    color: BiliColors.secondaryText,
  );

  @override
  Widget build(BuildContext context) {
    final playing = episode.current;
    final duration = episode.duration;
    final pubdate = episode.pubdate;
    final titleStyle = TextStyle(
      fontSize: BiliMetrics.sheetEpisodeTitleText,
      height: BiliMetrics.sheetEpisodeTitleLine / BiliMetrics.sheetEpisodeTitleText,
      color: playing ? VerticalActionTheme.sheetPlaying : BiliColors.text,
    );
    return Semantics(
      button: true,
      selected: playing,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          margin: const EdgeInsets.only(left: BiliMetrics.gutter),
          padding: EdgeInsets.only(top: top, bottom: BiliMetrics.sheetRowPad, right: BiliMetrics.gutter),
          decoration: divider ? BoxDecoration(border: Border(top: _divider)) : null,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: BiliMetrics.sheetCoverGap,
            children: [
              SizedBox(
                width: BiliMetrics.sheetCoverWidth,
                height: BiliMetrics.sheetCoverHeight,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(BiliMetrics.cardRadius),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      RemoteImage(
                        episode.cover,
                        size: const Size(BiliMetrics.sheetCoverWidth, BiliMetrics.sheetCoverHeight),
                        cover: true,
                      ),
                      if (duration != null && duration > 0)
                        Positioned(
                          right: BiliMetrics.sheetBadgeInsetX,
                          bottom: BiliMetrics.sheetBadgeInsetY,
                          height: BiliMetrics.sheetBadgeHeight,
                          child: Container(
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: BiliMetrics.sheetBadgePad),
                            decoration: BoxDecoration(
                              color: BiliColors.coverShade,
                              borderRadius: BorderRadius.circular(BiliMetrics.sheetBadgeRadius),
                            ),
                            child: Text(
                              TimeFormat.clock(duration.toDouble()),
                              style: const TextStyle(
                                fontSize: BiliMetrics.sheetBadgeText,
                                height: 1,
                                color: BiliColors.onCover,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              Expanded(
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
                                const WidgetSpan(
                                  alignment: PlaceholderAlignment.middle,
                                  child: Padding(
                                    padding: EdgeInsets.only(
                                      top: BiliMetrics.sheetPlayingDrop,
                                      left: BiliMetrics.sheetPlayingLead,
                                      right: BiliMetrics.sheetPlayingGap,
                                    ),
                                    child: PanelGlyph(PanelGlyphKind.playing, color: VerticalActionTheme.sheetPlaying),
                                  ),
                                ),
                              TextSpan(text: episode.title),
                            ],
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: titleStyle,
                          strutStyle: BiliFonts.strutOf(context, titleStyle),
                        ),
                      ),
                      if (pubdate != null && pubdate > 0)
                        _line(
                          BiliMetrics.sheetDateCentre,
                          Text(
                            EpisodesPanel.date(pubdate),
                            style: _meta,
                            strutStyle: BiliFonts.strutOf(context, _meta),
                          ),
                        ),
                      _line(
                        BiliMetrics.sheetCountsCentre,
                        Row(
                          children: [
                            const SizedBox(width: BiliMetrics.sheetCountLead),
                            PanelGlyph(PanelGlyphKind.views, color: BiliColors.secondaryText),
                            const SizedBox(width: BiliMetrics.sheetCountGap),
                            _count(episode.views),
                            const SizedBox(width: BiliMetrics.sheetCountSpacing),
                            PanelGlyph(PanelGlyphKind.danmaku, color: BiliColors.secondaryText),
                            const SizedBox(width: BiliMetrics.sheetCountGap),
                            _count(episode.danmaku),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Widget _count(int? count) => Text(CountFormat.short(count ?? 0), style: _meta);

  /// A line of text centred [centre] below the cover's top.
  static Widget _line(double centre, Widget child) => Positioned(
    left: 0,
    right: 0,
    top: centre - BiliMetrics.sheetMetaLine / 2,
    height: BiliMetrics.sheetMetaLine,
    child: Align(alignment: Alignment.centerLeft, child: child),
  );
}

BorderSide get _divider => BorderSide(color: BiliColors.divider, width: BiliMetrics.panelHairline);

/// A part: no cover, its title and duration.
class _PartRow extends StatelessWidget {
  const _PartRow({required this.episode, required this.divider, required this.onTap});

  final Episode episode;
  final bool divider;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final playing = episode.current;
    final color = playing ? VerticalActionTheme.sheetPlaying : BiliColors.text;
    final titleStyle = TextStyle(fontSize: BiliMetrics.sheetEpisodeTitleText, color: color);
    final duration = episode.duration;
    return Semantics(
      button: true,
      selected: playing,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: BiliMetrics.sheetRowHeight),
          margin: const EdgeInsets.only(left: BiliMetrics.gutter),
          padding: const EdgeInsets.only(right: BiliMetrics.gutter),
          decoration: divider ? BoxDecoration(border: Border(top: _divider)) : null,
          child: Row(
            children: [
              if (playing) ...[
                const PanelGlyph(PanelGlyphKind.playing, color: VerticalActionTheme.sheetPlaying),
                const SizedBox(width: BiliMetrics.sheetPlayingGap),
              ],
              Expanded(
                child: Text(
                  episode.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: titleStyle,
                  strutStyle: BiliFonts.strutOf(context, titleStyle),
                ),
              ),
              if (duration != null && duration > 0) ...[
                const SizedBox(width: BiliMetrics.rowGap),
                Text(
                  TimeFormat.clock(duration.toDouble()),
                  style: TextStyle(fontSize: BiliMetrics.sheetMetaText, color: BiliColors.secondaryText),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// The light sheet's title row: the 合集's name (选集 for parts) and the grey round close button, its touch 44 square.
class EpisodesSheetHeader extends StatelessWidget {
  const EpisodesSheetHeader({super.key, required this.title, required this.close});

  final String title;
  final VoidCallback close;

  static TextStyle get _style => TextStyle(fontSize: BiliMetrics.sheetTitleText, color: BiliColors.text);

  @override
  Widget build(BuildContext context) => SizedBox(
    height: BiliMetrics.sheetHeaderHeight,
    child: Padding(
      padding: const EdgeInsets.only(
        left: BiliMetrics.gutter,
        right: BiliMetrics.gutter - (BiliMetrics.panelHitBox - BiliMetrics.sheetClose) / 2,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _style,
              strutStyle: BiliFonts.strutOf(context, _style),
            ),
          ),
          Semantics(
            button: true,
            label: '关闭',
            child: GestureDetector(
              key: const ValueKey('sheet-close'),
              behavior: HitTestBehavior.opaque,
              onTap: close,
              child: SizedBox.square(
                dimension: BiliMetrics.panelHitBox,
                child: Center(
                  child: Container(
                    width: BiliMetrics.sheetClose,
                    height: BiliMetrics.sheetClose,
                    decoration: BoxDecoration(color: BiliColors.sheetCloseFill, shape: BoxShape.circle),
                    child: Icon(Icons.close, size: BiliMetrics.sheetCloseGlyph, color: BiliColors.sheetCloseGlyph),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

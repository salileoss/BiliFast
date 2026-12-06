import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/logic.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;

import '../app/form_factor.dart';
import '../app/zoom_back_route.dart';
import '../shared/cover_placeholder.dart';
import '../shared/cover_preset.dart';
import '../shared/remote_image.dart';
import '../shared/theme.dart';
import '../space/uploader_tap.dart';
import '../video/video_route.dart';
import 'feed_dislike.dart';
import 'feed_model.dart' show CardDislike;
import 'feed_more_sheet.dart';
import 'feed_share.dart';

/// Card sizes that depend on the text size, so the grid can give every card the same height.
abstract final class FeedCardSize {
  static const _lineHeight = BiliMetrics.cardTitleLine / BiliMetrics.cardTitleText;

  static double titleHeight(TextScaler scaler) => scaler.scale(BiliMetrics.cardTitleText) * _lineHeight * 2;

  /// The tag, uploader and ⋮ row with its gaps. Its text keeps one size, as Swift's fixed `.system(size:)` did.
  static const footerHeight = BiliMetrics.cardFooterInset * 2 + BiliMetrics.cardTagHeight;

  /// The whole card for a column [width] wide: 4:3 cover, two title lines, the footer and their gaps.
  static double height(double width, TextScaler scaler) =>
      width / BiliMetrics.coverAspect + BiliMetrics.cardTitleTop + titleHeight(scaler) + footerHeight;

  /// The cover's box on a card [width] wide: what its picture is decoded to cover, and a precache's size.
  static Size cover(double width) => Size(width, width / BiliMetrics.coverAspect);
}

/// One 推荐 card (01, port of FeedCard.swift): the cover with counts and duration, a two-line title, and the tag,
/// uploader and ⋮ footer. It gives a little under the finger. [onOpen] gets the card's [ZoomSource], for the swipe
/// back into it. ⋮ opens its sheet (90); after 不感兴趣 ([dislike] set) the card shows [FeedDislikedCard] (91) instead.
class FeedCardView extends StatefulWidget {
  const FeedCardView({
    super.key,
    required this.card,
    required this.onOpen,
    required this.onWatchLater,
    this.dislike,
    this.onDislike,
    this.onUndo,
    this.onReason,
  });

  final FeedCard card;
  final ValueChanged<ZoomSource> onOpen;
  final VoidCallback onWatchLater;

  /// The card's 不感兴趣 while it stands.
  final CardDislike? dislike;

  /// 不感兴趣 with one of the card's reasons (the video's or the uploader's).
  final ValueChanged<FeedReason>? onDislike;
  final VoidCallback? onUndo;

  /// The reasons sheet's pick.
  final ValueChanged<FeedReason>? onReason;

  /// Gets [url] ready as a card with a [size] cover box asks for it (the same preset), so the card draws it the frame
  /// it comes.
  static Future<bool> precacheCover(BuildContext context, String? url, Size size) =>
      RemoteImage.precache(context, url, size: size, cover: true, preset: _preset(context));

  /// The iPhone app's 4:3 preset; the iPad's 16:9 boxes take [CoverPreset.forBox]'s.
  static CoverPreset? _preset(BuildContext context) => FormFactor.of(context).isPad ? null : CoverPreset.feed;

  /// The iPad's line under the title: the uploader, and the date where the card has one.
  static String padByline(FeedCard card, {required DateTime now}) {
    if (card.published <= 0) return card.ownerName;
    return '${card.ownerName} · ${padDate(card.published, now: now)}';
  }

  /// As comments read it, but two and three days back as N天前 (02's 3天前 beside 10月24日 five days back).
  static String padDate(int unix, {required DateTime now}) {
    final then = DateTime.fromMillisecondsSinceEpoch(unix * 1000);
    final days = DateTime.utc(now.year, now.month, now.day).difference(DateTime.utc(then.year, then.month, then.day));
    if (now.difference(then) >= const Duration(days: 1) && (days.inDays == 2 || days.inDays == 3)) {
      return '${days.inDays}天前';
    }
    return TimeFormat.comment(unix, now: now);
  }

  /// Covers say 0:18, not 00:18 (01).
  static String duration(int seconds) {
    final clock = TimeFormat.clock(seconds.toDouble());
    return clock.startsWith('0') && clock.length == 5 ? clock.substring(1) : clock;
  }

  @override
  State<FeedCardView> createState() => _FeedCardViewState();
}

class _FeedCardViewState extends State<FeedCardView> {
  bool _pressed = false;

  /// A finger on the uploader: the card's own tap still sees it (and may pass its press-down deadline), but it neither
  /// shrinks the card nor opens the video.
  bool _onUploader = false;

  static TextStyle get _title =>
      TextStyle(fontSize: BiliMetrics.cardTitleText, color: BiliColors.text, height: FeedCardSize._lineHeight);
  static TextStyle get _owner =>
      TextStyle(fontSize: BiliMetrics.cardFooterText, color: BiliColors.secondaryText, height: 1);

  void _press(bool pressed) {
    if (pressed && _onUploader) return;
    if (_pressed != pressed) setState(() => _pressed = pressed);
  }

  /// The footer shows the uploader unless a reason tag stands in its place (01's 2万点赞); a 竖屏 tag keeps it.
  static bool _showsUploader(FeedCard card) => card.reason?.isNotEmpty != true;

  /// The iPad's byline always names the uploader; the phone's footer only when no reason tag stands in its place.
  VoidCallback? _uploaderTap(FeedCard card, {bool pad = false}) {
    if (card.ownerMid <= 0 || card.ownerName.isEmpty || (!pad && !_showsUploader(card))) return null;
    return () => openUploader(
      context,
      UploaderRef(mid: card.ownerMid, name: card.ownerName, face: card.ownerFace.isEmpty ? null : card.ownerFace),
    );
  }

  Future<void> _more() async {
    final card = widget.card;
    final choice = await showFeedMoreSheet(context, card);
    if (!mounted) return;
    final dislike = card.dislike;
    switch (choice) {
      case null:
        return;
      case FeedMoreChoice.copyLink:
        await copyFeedLink(context, card);
      case FeedMoreChoice.watchLater:
        widget.onWatchLater();
      case FeedMoreChoice.dislikeVideo:
        if (dislike?.video case final reason?) widget.onDislike?.call(reason);
      case FeedMoreChoice.dislikeUploader:
        if (dislike?.uploader case final reason?) widget.onDislike?.call(reason);
    }
  }

  Future<void> _reasons() async {
    final dislike = widget.card.dislike;
    if (dislike == null) return;
    final picked = await showFeedReasonsSheet(context, dislike);
    if (picked != null) widget.onReason?.call(picked);
  }

  @override
  Widget build(BuildContext context) {
    final dislike = widget.dislike;
    final data = widget.card.dislike;
    final offersReasons = data != null && (data.tiles.isNotEmpty || data.repeated != null);
    final pad = FormFactor.of(context).isPad;
    final disliked = dislike == null
        ? null
        : FeedDislikedCard(
            key: const ValueKey('feed-card-disliked'),
            card: widget.card,
            onUndo: () => widget.onUndo?.call(),
            onReasons: offersReasons ? () => unawaited(_reasons()) : null,
          );
    return AnimatedSwitcher(
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : FeedDislikeTheme.fadeIn,
      child: disliked == null
          ? ZoomSourceBox(key: const ValueKey('feed-card-live'), builder: pad ? _padCard : _card)
          // The phone's 4:3 card, shrunk into the iPad's slot until it has a shape of its own.
          : pad
          ? LayoutBuilder(
              key: const ValueKey('feed-card-disliked-pad'),
              builder: (context, box) => FittedBox(
                alignment: Alignment.topCenter,
                child: SizedBox(width: box.maxWidth, child: disliked),
              ),
            )
          : disliked,
    );
  }

  Widget _card(BuildContext context, ZoomSource source) {
    final card = widget.card;
    final scaler = MediaQuery.textScalerOf(context);
    final openUploader = _uploaderTap(card);
    // Passthrough keeps the grid's tight size on the card.
    return Stack(
      fit: StackFit.passthrough,
      children: [
        _body(context, card, scaler, source, openUploader),
        // The uploader's own element, for the same reason as ⋮'s below; it spans the footer up to ⋮.
        if (openUploader != null)
          Positioned(
            left: BiliMetrics.cardInset,
            right: BiliMetrics.cardMoreTarget,
            bottom: 0,
            height: FeedCardSize.footerHeight,
            child: Semantics(
              key: const ValueKey('card-uploader-semantics'),
              container: true,
              button: true,
              label: card.ownerName,
              onTap: openUploader,
            ),
          ),
        // ⋮'s own element, over the footer's ⋮: inside the card's excluded subtree it could only be a custom action,
        // which Windows UIA (and so ghosthand) doesn't offer. Touches pass through it to the ⋮ under it.
        Positioned(
          right: 0,
          bottom: (FeedCardSize.footerHeight - BiliMetrics.cardMoreTarget) / 2,
          width: BiliMetrics.cardMoreTarget,
          height: BiliMetrics.cardMoreTarget,
          child: Semantics(
            key: const ValueKey('card-more-semantics'),
            container: true,
            button: true,
            label: '更多',
            onTap: () => unawaited(_more()),
          ),
        ),
      ],
    );
  }

  Widget _body(BuildContext context, FeedCard card, TextScaler scaler, ZoomSource source, VoidCallback? openUploader) {
    // One element for VoiceOver, named by the title, with 稍后再看 as its action.
    return Semantics(
      button: true,
      label: card.title,
      onTap: () => widget.onOpen(source),
      customSemanticsActions: {const CustomSemanticsAction(label: '稍后再看'): widget.onWatchLater},
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => _press(true),
        onTapUp: (_) => _press(false),
        onTapCancel: () => _press(false),
        onTap: () => widget.onOpen(source),
        child: AnimatedScale(
          scale: _pressed ? BiliMetrics.pressedScale : 1,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(BiliMetrics.cardRadius),
            child: ColoredBox(
              color: BiliColors.card,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _Cover(card: card),
                  Padding(
                    padding: const EdgeInsets.only(
                      left: BiliMetrics.cardInset,
                      right: BiliMetrics.cardInset,
                      top: BiliMetrics.cardTitleTop,
                    ),
                    child: SizedBox(
                      height: FeedCardSize.titleHeight(scaler),
                      child: Text(
                        card.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: _title,
                        strutStyle: BiliFonts.strutOf(context, _title),
                      ),
                    ),
                  ),
                  MediaQuery.withClampedTextScaling(
                    maxScaleFactor: 1,
                    child: SizedBox(
                      height: FeedCardSize.footerHeight,
                      child: Padding(
                        padding: const EdgeInsets.only(left: BiliMetrics.cardInset),
                        child: Row(
                          children: [
                            if (card.reason case final reason? when reason.isNotEmpty) ...[
                              _Tag(reason),
                              const Spacer(),
                            ] else ...[
                              if (card.isVertical) ...[
                                const _Tag('竖屏', pad: _Tag.verticalPad),
                                const SizedBox(width: 4),
                              ],
                              Expanded(child: _uploader(context, card, openUploader)),
                            ],
                            GestureDetector(
                              key: const ValueKey('card-more'),
                              behavior: HitTestBehavior.opaque,
                              onTap: () => unawaited(_more()),
                              child: SizedBox.square(
                                dimension: BiliMetrics.cardMoreTarget,
                                child: Transform.translate(
                                  offset: const Offset(0, BiliMetrics.cardMoreDrop),
                                  child: Icon(
                                    Icons.more_vert,
                                    size: BiliMetrics.cardFooterText + 4,
                                    color: BiliColors.secondaryText,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// The UP icon (none beside a 竖屏 tag) and the name, one tap to the space, only as wide as they are drawn.
  Widget _uploader(BuildContext context, FeedCard card, VoidCallback? open) {
    final name = Text(
      card.ownerName,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: _owner,
      strutStyle: BiliFonts.strutOf(context, _owner),
    );
    final drawn = card.isVertical
        ? name
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const _UpIcon(),
              const SizedBox(width: _UpIcon.gap),
              Flexible(child: name),
            ],
          );
    if (open == null) return Align(alignment: Alignment.centerLeft, child: drawn);
    void lift() => _onUploader = false;
    return Align(
      alignment: Alignment.centerLeft,
      child: Listener(
        onPointerDown: (_) => _onUploader = true,
        onPointerUp: (_) => lift(),
        onPointerCancel: (_) => lift(),
        child: GestureDetector(
          key: const ValueKey('card-uploader'),
          behavior: HitTestBehavior.opaque,
          onTap: open,
          child: SizedBox(
            height: FeedCardSize.footerHeight,
            child: Center(widthFactor: 1, child: drawn),
          ),
        ),
      ),
    );
  }

  /// [FeedCardView.padByline], the dot set a little wider than spaces make it (02).
  static InlineSpan _padByline(FeedCard card) {
    if (card.published <= 0) return TextSpan(text: card.ownerName);
    const gap = WidgetSpan(child: SizedBox(width: PadHomeTheme.bylineDotGap));
    return TextSpan(
      children: [
        TextSpan(text: card.ownerName),
        gap,
        const TextSpan(text: ' · '),
        gap,
        TextSpan(text: FeedCardView.padDate(card.published, now: DateTime.now())),
      ],
    );
  }

  /// The iPad's card (ipad/01, 02): a 16:9 cover with rounded corners on the page's white, then the uploader's face,
  /// the title after its reason tag, the uploader and date, and ⋮.
  Widget _padCard(BuildContext context, ZoomSource source) {
    final card = widget.card;
    final title = TextStyle(
      fontSize: PadHomeTheme.titleText,
      color: BiliColors.text,
      height: PadHomeTheme.titleLine / PadHomeTheme.titleText,
    );
    final byline = TextStyle(fontSize: PadHomeTheme.subText, color: PadHomeTheme.subInk, height: 1.2);
    final reason = card.reason;
    final openUploader = _uploaderTap(card, pad: true);
    return LayoutBuilder(
      builder: (context, box) {
        final cover = PadHomeTheme.coverHeight(box.maxWidth);
        const more = PadHomeTheme.moreTarget;
        final textWidth = box.maxWidth - PadHomeTheme.titleLeft - PadHomeTheme.titleRight;
        return Stack(
          fit: StackFit.passthrough,
          children: [
            Semantics(
              button: true,
              label: card.title,
              onTap: () => widget.onOpen(source),
              customSemanticsActions: {const CustomSemanticsAction(label: '稍后再看'): widget.onWatchLater},
              excludeSemantics: true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (_) => _press(true),
                onTapUp: (_) => _press(false),
                onTapCancel: () => _press(false),
                onTap: () => widget.onOpen(source),
                child: AnimatedScale(
                  scale: _pressed ? BiliMetrics.pressedScale : 1,
                  duration: const Duration(milliseconds: 120),
                  curve: Curves.easeOut,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        height: cover,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(PadHomeTheme.coverRadius),
                          child: _PadCover(card: card, size: Size(box.maxWidth, cover)),
                        ),
                      ),
                      SizedBox(
                        height: PadHomeTheme.footer,
                        child: Stack(
                          children: [
                            Positioned(
                              left: 0,
                              top: PadHomeTheme.faceTop,
                              width: PadHomeTheme.face,
                              height: PadHomeTheme.face,
                              child: ClipOval(
                                key: const ValueKey('feed-card-face'),
                                child: RemoteImage.avatar(card.ownerFace),
                              ),
                            ),
                            Positioned(
                              left: PadHomeTheme.titleLeft,
                              right: PadHomeTheme.titleRight,
                              top: PadHomeTheme.titleTop,
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    if (reason != null && reason.isNotEmpty) ...[
                                      WidgetSpan(alignment: PlaceholderAlignment.middle, child: _PadTag(reason)),
                                      const WidgetSpan(child: SizedBox(width: PadHomeTheme.tagGap)),
                                    ],
                                    TextSpan(text: card.title),
                                  ],
                                ),
                                key: const ValueKey('feed-card-title'),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: title,
                                strutStyle: BiliFonts.strutOf(context, title),
                              ),
                            ),
                            Positioned(
                              left: PadHomeTheme.titleLeft,
                              right: PadHomeTheme.titleRight,
                              top: PadHomeTheme.subTop,
                              child: Text.rich(
                                _padByline(card),
                                key: const ValueKey('feed-card-byline'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: byline,
                                strutStyle: BiliFonts.strutOf(context, byline),
                              ),
                            ),
                            Positioned(
                              right: PadHomeTheme.moreRight - more / 2,
                              top: PadHomeTheme.moreCentre - more / 2,
                              width: more,
                              height: more,
                              child: GestureDetector(
                                key: const ValueKey('card-more'),
                                behavior: HitTestBehavior.opaque,
                                onTap: () => unawaited(_more()),
                                child: const CustomPaint(painter: _PadMorePainter()),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              right: PadHomeTheme.moreRight - more / 2,
              top: cover + PadHomeTheme.moreCentre - more / 2,
              width: more,
              height: more,
              child: Semantics(
                key: const ValueKey('card-more-semantics'),
                container: true,
                button: true,
                label: '更多',
                onTap: () => unawaited(_more()),
              ),
            ),
            // Over the card rather than inside it, so a finger here reaches neither the card's tap nor its press.
            if (openUploader != null) ...[
              Positioned(
                left: 0,
                top: cover + PadHomeTheme.faceTop,
                width: PadHomeTheme.face,
                height: PadHomeTheme.face,
                child: ExcludeSemantics(
                  child: GestureDetector(
                    key: const ValueKey('card-uploader-face'),
                    behavior: HitTestBehavior.opaque,
                    onTap: openUploader,
                  ),
                ),
              ),
              Positioned(
                left: PadHomeTheme.titleLeft,
                top: cover + PadHomeTheme.subTop - _padNameSlop,
                width: _padNameWidth(context, card.ownerName, byline, textWidth),
                height: PadHomeTheme.subText * byline.height! + _padNameSlop * 2,
                child: Semantics(
                  key: const ValueKey('card-uploader-semantics'),
                  container: true,
                  button: true,
                  label: card.ownerName,
                  onTap: openUploader,
                  excludeSemantics: true,
                  child: GestureDetector(
                    key: const ValueKey('card-uploader'),
                    behavior: HitTestBehavior.opaque,
                    onTap: openUploader,
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  /// Above and below the byline's name, short of the title's second line.
  static const _padNameSlop = 4.0;

  /// How wide the byline draws the uploader's name, cut as the line cuts it.
  static double _padNameWidth(BuildContext context, String name, TextStyle style, double maxWidth) {
    final painter = TextPainter(
      text: TextSpan(text: name, style: DefaultTextStyle.of(context).style.merge(style)),
      strutStyle: BiliFonts.strutOf(context, style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: maxWidth);
    final width = painter.width;
    painter.dispose();
    return width;
  }
}

/// ⋮ as the iPad draws it: three dots one above the other.
class _PadMorePainter extends CustomPainter {
  const _PadMorePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = PadHomeTheme.moreInk;
    final centre = size.center(Offset.zero);
    for (final step in const [-1, 0, 1]) {
      canvas.drawCircle(centre + Offset(0, step * PadHomeTheme.morePitch), PadHomeTheme.moreDot / 2, paint);
    }
  }

  @override
  bool shouldRepaint(_PadMorePainter oldDelegate) => false;
}

class _PadTag extends StatelessWidget {
  const _PadTag(this.text);

  final String text;

  static TextStyle get _style => TextStyle(fontSize: PadHomeTheme.tagText, color: BiliColors.reason, height: 1);

  @override
  Widget build(BuildContext context) => Container(
    height: PadHomeTheme.tagHeight,
    padding: const EdgeInsets.symmetric(horizontal: PadHomeTheme.tagPad),
    decoration: BoxDecoration(
      color: BiliColors.reasonTint,
      borderRadius: BorderRadius.circular(PadHomeTheme.tagRadius),
    ),
    child: Center(
      widthFactor: 1,
      child: Text(text, maxLines: 1, style: _style, strutStyle: BiliFonts.strutOf(context, _style)),
    ),
  );
}

/// The iPad's cover: the picture decoded at [size], the shade, and the counts and duration over it.
class _PadCover extends StatelessWidget {
  const _PadCover({required this.card, required this.size});

  final FeedCard card;
  final Size size;

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      Hero(
        tag: VideoRoute.coverTag(card.bvid),
        child: RemoteImage(
          card.cover,
          cover: true,
          size: size,
          placeholder: const CoverPlaceholder(),
          fadeIn: false,
          overlay: const Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              height: PadHomeTheme.shade,
              width: double.infinity,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [BiliColors.chromeShadeClear, BiliColors.coverShade],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      Positioned(
        left: PadHomeTheme.statLead,
        right: PadHomeTheme.statTrail,
        bottom: 0,
        height: PadHomeTheme.statCentre * 2,
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1,
          child: DefaultTextStyle(
            style: TextStyle(
              fontFamily: BiliFonts.family,
              fontFamilyFallback: BiliFonts.fallback,
              fontSize: PadHomeTheme.statText,
              color: BiliColors.onCover,
            ),
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.clip,
            child: Row(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      const _StatIcon(_StatIcon.play, pad: true),
                      const SizedBox(width: PadHomeTheme.statIconGap),
                      Flexible(child: _StatText(card.viewsText ?? CountFormat.short(card.views))),
                      const SizedBox(width: PadHomeTheme.statGap),
                      const _StatIcon(_StatIcon.danmaku, pad: true),
                      const SizedBox(width: PadHomeTheme.statIconGap),
                      Flexible(child: _StatText(card.danmakuText ?? CountFormat.short(card.danmaku))),
                    ],
                  ),
                ),
                const SizedBox(width: PadHomeTheme.durationGap),
                _StatText(FeedCardView.duration(card.duration)),
              ],
            ),
          ),
        ),
      ),
    ],
  );
}

class _Cover extends StatelessWidget {
  const _Cover({required this.card});

  final FeedCard card;

  @override
  Widget build(BuildContext context) => AspectRatio(
    aspectRatio: BiliMetrics.coverAspect,
    child: Stack(
      fit: StackFit.expand,
      children: [
        Hero(
          tag: VideoRoute.coverTag(card.bvid),
          // A cover still loading is the official flat grey with no shade, and a late one pops in (14).
          child: RemoteImage(
            card.cover,
            cover: true,
            preset: CoverPreset.feed,
            placeholder: const CoverPlaceholder(),
            fadeIn: false,
            overlay: const Align(
              alignment: Alignment.bottomCenter,
              child: SizedBox(
                height: BiliMetrics.coverShadeHeight,
                width: double.infinity,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [BiliColors.chromeShadeClear, BiliColors.coverShade],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        Positioned(
          left: BiliMetrics.cardStatLead,
          right: BiliMetrics.cardStatTrail,
          bottom: 0,
          height: BiliMetrics.cardStatCentre * 2,
          child: MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1,
            child: DefaultTextStyle(
              style: TextStyle(
                fontFamily: BiliFonts.family,
                fontFamilyFallback: BiliFonts.fallback,
                fontSize: BiliMetrics.cardStatText,
                color: BiliColors.onCover,
              ),
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.clip,
              // On a card too narrow for them all, the counts give way before the duration does.
              child: Row(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        const _StatIcon(_StatIcon.play),
                        const SizedBox(width: BiliMetrics.cardStatIconGap),
                        Flexible(child: _StatText(card.viewsText ?? CountFormat.short(card.views))),
                        const SizedBox(width: BiliMetrics.cardStatGap),
                        const _StatIcon(_StatIcon.danmaku),
                        const SizedBox(width: BiliMetrics.cardStatIconGap),
                        Flexible(child: _StatText(card.danmakuText ?? CountFormat.short(card.danmaku))),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  _StatText(FeedCardView.duration(card.duration)),
                ],
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

/// The official play or danmaku count icon, drawn white.
class _StatIcon extends StatelessWidget {
  const _StatIcon(this.asset, {this.pad = false});

  static const play = 'assets/images/card/stat_play.png';
  static const danmaku = 'assets/images/card/stat_danmaku.png';

  final String asset;
  final bool pad;

  @override
  Widget build(BuildContext context) => Image.asset(
    asset,
    width: pad ? PadHomeTheme.statIconWidth : BiliMetrics.cardStatIconWidth,
    height: pad ? PadHomeTheme.statIconHeight : BiliMetrics.cardStatIconHeight,
    color: BiliColors.onCover,
    colorBlendMode: BlendMode.srcIn,
    excludeFromSemantics: true,
  );
}

class _StatText extends StatelessWidget {
  const _StatText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) =>
      Transform.translate(offset: const Offset(0, BiliMetrics.cardStatTextDrop), child: Text(text));
}

/// The official UP icon (`ic_info_uploader_name`, cut to its ink), in the name's grey. On 01 its ink starts [lead]
/// past the card's inset and 17 px before the name's first glyph's ink ([gap] to the name's box), and sits [drop]
/// under the footer's middle, where the name's glyphs are centred.
class _UpIcon extends StatelessWidget {
  const _UpIcon();

  static const lead = 4 / 3;
  static const gap = 5.0;
  static const drop = 1 / 3;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: lead),
    child: Transform.translate(
      offset: const Offset(0, drop),
      child: Image.asset(
        'assets/images/card/up_badge.png',
        key: const ValueKey('card-up-icon'),
        width: 40 / 3,
        height: 34 / 3,
        color: BiliColors.secondaryText,
        colorBlendMode: BlendMode.srcIn,
        excludeFromSemantics: true,
      ),
    ),
  );
}

class _Tag extends StatelessWidget {
  const _Tag(this.text, {this.pad = 4});

  /// 01's 竖屏 pill is 28 pt, its ink 11 px in from each side where a reason tag's is 14 px in.
  static const verticalPad = 3.0;

  final String text;
  final double pad;

  static TextStyle get _style => TextStyle(fontSize: BiliMetrics.cardTagText, color: BiliColors.reason, height: 1);

  @override
  Widget build(BuildContext context) => Container(
    height: BiliMetrics.cardTagHeight,
    padding: EdgeInsets.symmetric(horizontal: pad),
    alignment: Alignment.center,
    decoration: BoxDecoration(color: BiliColors.reasonTint, borderRadius: BorderRadius.circular(2)),
    child: Text(text, maxLines: 1, style: _style, strutStyle: BiliFonts.strutOf(context, _style)),
  );
}

/// A card's outline while the first page loads, a light band sweeping across it.
class FeedCardSkeleton extends StatelessWidget {
  const FeedCardSkeleton({super.key, this.inline = false});

  final bool inline;

  @override
  Widget build(BuildContext context) {
    if (FormFactor.of(context).isPad) return _pad();
    if (inline) return _phone(context);
    final scaler = MediaQuery.textScalerOf(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(BiliMetrics.cardRadius),
      child: ColoredBox(
        color: BiliColors.card,
        // Inside the card, so the sweep lights only the grey shapes and not the white around them.
        child: Shimmer(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AspectRatio(
                aspectRatio: BiliMetrics.coverAspect,
                child: ColoredBox(color: BiliColors.shimmerBase),
              ),
              Padding(
                padding: const EdgeInsets.only(
                  left: BiliMetrics.cardInset,
                  right: BiliMetrics.cardInset * 3,
                  top: BiliMetrics.cardTitleTop,
                ),
                child: SizedBox(
                  height: FeedCardSize.titleHeight(scaler),
                  child: const Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _Bar(),
                      FractionallySizedBox(widthFactor: 0.6, child: _Bar()),
                    ],
                  ),
                ),
              ),
              const SizedBox(
                height: FeedCardSize.footerHeight,
                child: Padding(
                  padding: EdgeInsets.only(left: BiliMetrics.cardInset),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(widthFactor: 0.4, child: _Bar()),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _phone(BuildContext context) => Shimmer(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AspectRatio(
          aspectRatio: FeedBigCardTheme.videoAspect,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: BiliColors.shimmerBase,
              borderRadius: BorderRadius.circular(FeedBigCardTheme.radius),
            ),
          ),
        ),
        Expanded(
          child: Row(
            children: [
              Container(
                width: FeedBigCardTheme.avatar,
                height: FeedBigCardTheme.avatar,
                decoration: BoxDecoration(shape: BoxShape.circle, color: BiliColors.shimmerBase),
              ),
              const SizedBox(width: FeedBigCardTheme.avatarGap),
              const Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _Bar(),
                    FractionallySizedBox(widthFactor: 0.6, alignment: Alignment.centerLeft, child: _Bar()),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  /// The iPad's card shapes on the page's white: the cover, the face and two lines.
  Widget _pad() => Shimmer(
    child: LayoutBuilder(
      builder: (context, box) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: PadHomeTheme.coverHeight(box.maxWidth),
            decoration: BoxDecoration(
              color: BiliColors.shimmerBase,
              borderRadius: BorderRadius.circular(PadHomeTheme.coverRadius),
            ),
          ),
          SizedBox(
            height: PadHomeTheme.footer,
            child: Stack(
              children: [
                Positioned(
                  left: 0,
                  top: PadHomeTheme.faceTop,
                  child: SizedBox.square(
                    dimension: PadHomeTheme.face,
                    child: DecoratedBox(
                      decoration: BoxDecoration(color: BiliColors.shimmerBase, shape: BoxShape.circle),
                    ),
                  ),
                ),
                const Positioned(
                  left: PadHomeTheme.titleLeft,
                  right: PadHomeTheme.titleRight,
                  top: PadHomeTheme.faceTop + PadHomeTheme.skeletonTitleDrop,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _Bar(),
                      SizedBox(height: PadHomeTheme.skeletonLineGap),
                      FractionallySizedBox(widthFactor: 0.6, alignment: Alignment.centerLeft, child: _Bar()),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _Bar extends StatelessWidget {
  const _Bar();

  @override
  Widget build(BuildContext context) => Container(
    height: 12,
    decoration: BoxDecoration(color: BiliColors.shimmerBase, borderRadius: BorderRadius.circular(3)),
  );
}

/// Sweeps a light band across [child] every 1.3 s; still when the system asks for less motion.
class Shimmer extends StatefulWidget {
  const Shimmer({super.key, required this.child});

  final Widget child;

  @override
  State<Shimmer> createState() => _ShimmerState();
}

class _ShimmerState extends State<Shimmer> with SingleTickerProviderStateMixin {
  late final AnimationController _sweep = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1300),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _sweep.stop();
    } else if (!_sweep.isAnimating) {
      unawaited(_sweep.repeat());
    }
  }

  @override
  void dispose() {
    _sweep.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_sweep.isAnimating) return widget.child;
    return AnimatedBuilder(
      animation: _sweep,
      child: widget.child,
      builder: (context, child) => ShaderMask(
        blendMode: BlendMode.srcATop,
        shaderCallback: (bounds) {
          final at = -1.0 + _sweep.value * 3;
          return LinearGradient(
            begin: Alignment(at - 1, -0.3),
            end: Alignment(at + 1, 0.3),
            colors: [BiliColors.shimmerBase, BiliColors.shimmerHighlight, BiliColors.shimmerBase],
            stops: const [0.35, 0.5, 0.65],
          ).createShader(bounds);
        },
        child: child,
      ),
    );
  }
}

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../dynamic/follow_tab/follow_parts.dart' show FollowCross;
import '../shared/theme.dart';

/// The slim row 首页's sideload banners draw over 推荐's cards (ours: the official app has none): [title], [action] in
/// pink, and a ✕. A tap anywhere but the ✕ is [onOpen]; the ✕ folds the row and its room away (at once under Reduce
/// Motion), then calls [onClosed] once, even when the row goes mid-fold. With [foldIn] it folds open as it comes.
class SideloadBannerRow extends StatefulWidget {
  const SideloadBannerRow({
    super.key,
    required this.name,
    required this.title,
    this.action,
    this.onOpen,
    this.onClosing,
    required this.onClosed,
    required this.padding,
    required this.radius,
    this.foldIn = false,
  });

  /// Its keys' stem: `<name>` on the row, then `-body`, `-action` and `-close`.
  final String name;
  final String title;
  final String? action;

  /// Null leaves the row words only, read out but not a button.
  final VoidCallback? onOpen;

  /// The ✕'s press, before the fold.
  final VoidCallback? onClosing;
  final VoidCallback onClosed;

  /// The list's own room around it, folded away with it.
  final EdgeInsets padding;
  final double radius;
  final bool foldIn;

  @override
  State<SideloadBannerRow> createState() => _SideloadBannerRowState();
}

class _SideloadBannerRowState extends State<SideloadBannerRow> with SingleTickerProviderStateMixin {
  late final AnimationController _fold = AnimationController(
    vsync: this,
    duration: ExpiryBannerTheme.fold,
    value: widget.foldIn ? 0 : 1,
  );
  late final CurvedAnimation _folding = CurvedAnimation(parent: _fold, curve: ExpiryBannerTheme.foldCurve);
  bool _closing = false;
  bool _closed = false;

  @override
  void initState() {
    super.initState();
    if (widget.foldIn) unawaited(_fold.forward());
  }

  @override
  void dispose() {
    // Gone mid-fold (the list swapped for its loading cards), the ✕ still counts.
    if (_closing && !_closed) scheduleMicrotask(widget.onClosed);
    _folding.dispose();
    _fold.dispose();
    super.dispose();
  }

  void _open() {
    if (_closing) return;
    widget.onOpen?.call();
  }

  void _close() {
    if (_closing) return;
    _closing = true;
    widget.onClosing?.call();
    if (MediaQuery.disableAnimationsOf(context)) {
      _tell();
    } else {
      unawaited(_fold.reverse().whenComplete(_tell));
    }
  }

  void _tell() {
    if (_closed) return;
    _closed = true;
    widget.onClosed();
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.name;
    final title = widget.title;
    final action = widget.action;
    final opens = widget.onOpen != null;
    final style = TextStyle(fontSize: ExpiryBannerTheme.text, color: ExpiryBannerTheme.message);
    final actionStyle = style.copyWith(color: ExpiryBannerTheme.action);
    return SizeTransition(
      sizeFactor: _folding,
      alignment: Alignment.topCenter,
      child: Padding(
        padding: widget.padding,
        child: Container(
          key: ValueKey(name),
          height: ExpiryBannerTheme.height,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(color: ExpiryBannerTheme.fill, borderRadius: BorderRadius.circular(widget.radius)),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Semantics(
                button: opens,
                label: action == null ? title : '$title，$action',
                onTap: opens ? _open : null,
                excludeSemantics: true,
                child: GestureDetector(
                  key: ValueKey('$name-body'),
                  behavior: HitTestBehavior.opaque,
                  onTap: opens ? _open : null,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: ExpiryBannerTheme.inset),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: style,
                            strutStyle: BiliFonts.strutOf(context, style),
                          ),
                        ),
                        if (action != null) ...[
                          Text(
                            action,
                            key: ValueKey('$name-action'),
                            maxLines: 1,
                            style: actionStyle,
                            strutStyle: BiliFonts.strutOf(context, actionStyle),
                          ),
                          const SizedBox(width: ExpiryBannerTheme.actionGap),
                        ],
                        // The ✕'s place: its tap box draws it.
                        const SizedBox(width: ExpiryBannerTheme.cross),
                      ],
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                right: 0,
                bottom: 0,
                width: ExpiryBannerTheme.closeTarget,
                child: Semantics(
                  button: true,
                  label: '关闭',
                  onTap: _close,
                  excludeSemantics: true,
                  child: GestureDetector(
                    key: ValueKey('$name-close'),
                    behavior: HitTestBehavior.opaque,
                    onTap: _close,
                    child: Padding(
                      padding: const EdgeInsets.only(right: ExpiryBannerTheme.inset),
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: FollowCross(
                          size: ExpiryBannerTheme.cross,
                          stroke: ExpiryBannerTheme.crossStroke,
                          color: ExpiryBannerTheme.crossInk,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

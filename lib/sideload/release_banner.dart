import 'package:bili_core/devlog.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import 'sideload_banner.dart';
import 'sideload_model.dart';
import 'sideload_section.dart';

/// Models whose banner has logged its showing: once a launch, however often 首页's list builds it again.
final _logged = Expando<bool>('release banner shown');

/// 首页's row for a newer release while [SideloadModel.showsReleaseBanner] (ours: the official app has none, and KaiC's
/// rule for our own notices is that nothing pops up uninvited): 有新版本 x (y), a pink 更新 and a ✕, in the expiry
/// banner's row. A tap on it asks the shell for the change list ([SideloadModel.requestReleaseNotes]); the ✕ folds it
/// away and closes it for that release. A sliver of 推荐's scroll view, taking no room while it doesn't show.
///
/// The release check is a network call, so the banner can come after 首页 is drawn: with its place on screen it folds
/// open, and scrolled past it takes its place above at once, the scroll offset moved by its extent, so nothing on
/// screen moves.
class ReleaseBanner extends StatefulWidget {
  const ReleaseBanner({super.key, required this.model, required this.padding, required this.radius});

  final SideloadModel model;

  /// The list's own room around it, folded away with it.
  final EdgeInsets padding;
  final double radius;

  @override
  State<ReleaseBanner> createState() => _ReleaseBannerState();
}

class _ReleaseBannerState extends State<ReleaseBanner> {
  /// Whether the last build drew it, and whether there has been one: only a banner that comes after the first build
  /// folds open.
  bool _showing = false;
  bool _built = false;
  bool _foldIn = false;
  final _place = _Place();
  late final AppLifecycleListener _lifecycle;

  SideloadModel get _model => widget.model;

  @override
  void initState() {
    super.initState();
    _model.addListener(_changed);
    // The expiry banner's rule moves with the clock and is read again on a return to the app; it goes first.
    _lifecycle = AppLifecycleListener(onResume: _changed);
  }

  @override
  void didUpdateWidget(ReleaseBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model == widget.model) return;
    oldWidget.model.removeListener(_changed);
    _model.addListener(_changed);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _model.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _open() {
    _log('opened');
    _model.requestReleaseNotes();
  }

  static void _log(String event) => Logger.shared.info(LogCategory.ui, 'sideload release banner', {'event': event});

  @override
  Widget build(BuildContext context) {
    final newer = _model.newer;
    final shows = _model.showsReleaseBanner && newer != null;
    if (shows && !_showing) {
      _foldIn = _built && !_place.scrolledPast && !MediaQuery.disableAnimationsOf(context);
      if (_logged[_model] != true) {
        _logged[_model] = true;
        _log('shown');
      }
    }
    _showing = shows;
    _built = true;
    return _KeepsPlace(
      place: _place,
      child: shows
          ? SideloadBannerRow(
              name: 'release-banner',
              title: '有新版本 ${releaseLabel(newer)}',
              action: '更新',
              onOpen: _open,
              onClosing: () => _log('closed'),
              onClosed: _model.releaseAnnounced,
              padding: widget.padding,
              radius: widget.radius,
              foldIn: _foldIn,
            )
          : const SizedBox.shrink(),
    );
  }
}

/// Where the last layout found the banner's sliver. The list's own offset doesn't say: a sliver above (a refresh's
/// gap) can be part scrolled with the banner's place still on screen, where growing at once would move the cards.
class _Place {
  /// Whether its top is above the viewport's: growing there moves the scroll offset instead of the rows.
  bool scrolledPast = false;
}

/// A box in a scroll view that, growing while scrolled past its top, moves the scroll offset by the growth, so what
/// is on screen stays put. Shrinking it leaves alone: that is the ✕, pressed with the row in sight.
class _KeepsPlace extends SingleChildRenderObjectWidget {
  const _KeepsPlace({required this.place, required Widget super.child});

  final _Place place;

  @override
  RenderSliver createRenderObject(BuildContext context) => _RenderKeepsPlace(place);

  @override
  void updateRenderObject(BuildContext context, _RenderKeepsPlace renderObject) => renderObject.place = place;
}

class _RenderKeepsPlace extends RenderSliverToBoxAdapter {
  _RenderKeepsPlace(this.place);

  _Place place;
  double? _extent;

  @override
  void performLayout() {
    super.performLayout();
    place.scrolledPast = constraints.scrollOffset > 0;
    final box = child;
    if (box == null) return;
    final extent = constraints.axis == Axis.vertical ? box.size.height : box.size.width;
    final before = _extent;
    _extent = extent;
    if (before != null && extent > before && constraints.scrollOffset > 0) {
      geometry = SliverGeometry(scrollOffsetCorrection: extent - before);
    }
  }
}

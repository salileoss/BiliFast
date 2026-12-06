import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart' show canLaunchUrl;

import 'sideload_banner.dart';
import 'sideload_links.dart';
import 'sideload_model.dart';
import 'sideload_section.dart';

/// Models whose banner has logged its showing: once a launch, however often 首页's list builds it again.
final _logged = Expando<bool>('expiry banner shown');

/// 首页's row over 推荐's cards while [SideloadModel.showsExpiryBanner] (ours: the official app has none): 签名今天到期
/// or 签名明天到期, 打开 SideStore when SideStore is on the phone, and a ✕. A tap on it opens SideStore; the ✕ folds it
/// away and closes it for this signature, which lets 首页's release banner take its place. It scrolls with the list
/// and covers nothing. While it doesn't show it takes no room at all.
class ExpiryBanner extends StatefulWidget {
  const ExpiryBanner({
    super.key,
    required this.model,
    required this.padding,
    required this.radius,
    @visibleForTesting this.openLink = launchOutside,
    @visibleForTesting this.canOpenLink = canLaunchUrl,
  });

  final SideloadModel model;

  /// The list's own room around it, folded away with it.
  final EdgeInsets padding;
  final double radius;
  final Future<bool> Function(Uri link) openLink;
  final Future<bool> Function(Uri link) canOpenLink;

  @override
  State<ExpiryBanner> createState() => _ExpiryBannerState();
}

class _ExpiryBannerState extends State<ExpiryBanner> {
  late final AppLifecycleListener _lifecycle;

  /// Whether SideStore answered as there; asked as the banner shows and again on each return to the app.
  bool _sideStore = false;
  bool _asked = false;

  SideloadModel get _model => widget.model;

  @override
  void initState() {
    super.initState();
    _model.addListener(_changed);
    // The rule moves with the clock: a return to the app reads it again, and SideStore may have come or gone.
    _lifecycle = AppLifecycleListener(onResume: _resumed);
  }

  @override
  void didUpdateWidget(ExpiryBanner oldWidget) {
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

  void _resumed() {
    if (!mounted) return;
    setState(() => _asked = false);
  }

  Future<void> _askSideStore() async {
    final there = await tryLink(sideStoreOpen, widget.canOpenLink);
    if (mounted && there != _sideStore) setState(() => _sideStore = there);
  }

  void _open() {
    _log('opened');
    unawaited(openOrToast(context, sideStoreOpen, widget.openLink));
  }

  static void _log(String event) => Logger.shared.info(LogCategory.ui, 'sideload expiry banner', {'event': event});

  @override
  Widget build(BuildContext context) {
    if (!_model.showsExpiryBanner) return const SizedBox.shrink();
    if (!_asked) {
      _asked = true;
      unawaited(_askSideStore());
    }
    if (_logged[_model] != true) {
      _logged[_model] = true;
      _log('shown');
    }
    final model = _model;
    return SideloadBannerRow(
      name: 'expiry-banner',
      title: model.expiryBannerTitle,
      action: _sideStore ? '打开 SideStore' : null,
      onOpen: _sideStore ? _open : null,
      onClosing: () => _log('closed'),
      onClosed: model.expiryBannerClosed,
      padding: widget.padding,
      radius: widget.radius,
    );
  }
}

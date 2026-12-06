import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart' show canLaunchUrl;

import '../app/route_observer.dart';
import '../settings/settings_confirm.dart';
import '../shared/theme.dart';
import 'sideload_model.dart';
import 'sideload_section.dart';

/// Models whose launch has had its reminder question, or found it not due. Kept on the model, one per launch, so a
/// shell built again doesn't ask again.
final _prompted = Expando<bool>('sideload prompted');

enum SideloadPrompt { release, reminder }

/// A sideloaded install's alerts over the shell, 设置's alert (51). Uninvited, only the reminder question: once a
/// launch, once the launch's release check has ended ([SideloadModel.settled]), and only while the shell is the route
/// showing (a page or a popup over it holds the question until it leaves). A newer release and the signature running
/// out are 首页's banners; the release banner's tap asks here for the change list
/// ([SideloadModel.requestReleaseNotes]), whose 更新 or 下载 hands over to the signer, and its 在哪里更新 is drawn
/// here too. Neither alert comes up over the other.
class SideloadPrompts extends StatefulWidget {
  const SideloadPrompts({
    super.key,
    required this.model,
    @visibleForTesting this.openLink = launchOutside,
    @visibleForTesting this.canOpenLink = canLaunchUrl,
  });

  final SideloadModel model;
  final Future<bool> Function(Uri link) openLink;
  final Future<bool> Function(Uri link) canOpenLink;

  @override
  State<SideloadPrompts> createState() => _SideloadPromptsState();
}

class _Alert {
  const _Alert(
    this.prompt, {
    required this.title,
    this.message,
    this.lines = const [],
    required this.action,
    required this.cancel,
    this.release,
    this.apps = const [],
  });

  final SideloadPrompt prompt;
  final String title;
  final String? message;
  final List<String> lines;
  final String action;
  final String cancel;

  /// The release [action] takes the user to, through [sendToUpdate] with the signers found as the alert was built.
  final ReleaseInfo? release;
  final List<SourceApp> apps;
}

class _SideloadPromptsState extends State<SideloadPrompts> with RouteAware, SingleTickerProviderStateMixin {
  late final AnimationController _motion = AnimationController(
    vsync: this,
    duration: SettingsTheme.confirmIn,
    reverseDuration: SettingsTheme.confirmOut,
  );
  late final CurvedAnimation _curve = CurvedAnimation(
    parent: _motion,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  PageRoute<dynamic>? _route;
  bool _covered = false;
  Timer? _decision;
  final _choice = SourceChoiceController();

  /// The alert up and unanswered, or null once answered (it may still be fading out as [_shown]).
  _Alert? _asked;
  _Alert? _shown;

  /// An alert being built: the release's asks which signers are on the phone first.
  bool _opening = false;

  SideloadModel get _model => widget.model;

  bool get _done => _prompted[_model] ?? false;

  @override
  void initState() {
    super.initState();
    _model.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final still = MediaQuery.disableAnimationsOf(context);
    _motion
      ..duration = still ? Duration.zero : SettingsTheme.confirmIn
      ..reverseDuration = still ? Duration.zero : SettingsTheme.confirmOut;
    if (ModalRoute.of(context) case final PageRoute<dynamic> route when route != _route) {
      pageRoutes.unsubscribe(this);
      _route = route;
      pageRoutes.subscribe(this, route);
    }
    // ModalRoute.of runs this again whenever the route's isCurrent flips, so a popup leaving the shell (a sheet, the
    // app-auth prompt), which pageRoutes never reports, decides again too.
    _changed();
  }

  @override
  void didUpdateWidget(SideloadPrompts oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model == widget.model) return;
    oldWidget.model.removeListener(_changed);
    _model.addListener(_changed);
    _changed();
  }

  @override
  void dispose() {
    _decision?.cancel();
    pageRoutes.unsubscribe(this);
    _model.removeListener(_changed);
    _choice.dispose();
    _curve.dispose();
    _motion.dispose();
    super.dispose();
  }

  @override
  void didPushNext() => _covered = true;

  @override
  void didPopNext() {
    _covered = false;
    _changed();
  }

  /// The release banner's request is taken at once, or as the alert in its way finishes fading (an alert up and
  /// unanswered drops it); the launch's changes in a row make one decision, after the frame that brought them.
  /// Nothing is armed for an install that isn't sideloaded.
  void _changed() {
    if (!_model.sideloaded) return;
    final leaving = _opening || (_shown != null && _asked == null);
    if (!leaving && _model.takeReleaseNotesRequest()) unawaited(_openRelease());
    if (_done) return;
    _decision ??= Timer(Duration.zero, () {
      _decision = null;
      unawaited(_decide());
    });
  }

  bool get _shellShowing => !_covered && (ModalRoute.of(context)?.isCurrent ?? true);

  /// Whether an alert is up, fading or being built: the other waits, or for a tap with one up, is dropped.
  bool get _busy => _shown != null || _opening;

  Future<void> _decide() async {
    final model = _model;
    if (!mounted || _done || !model.sideloaded || _busy) return;
    // Covered by a page or a popup: its leaving decides again, through didPopNext or didChangeDependencies.
    if (!_shellShowing) return;
    // The check's end notifies.
    if (!model.settled) return;
    if (!model.shouldAskReminder) {
      _prompted[model] = true;
      return;
    }
    await _show(SideloadPrompt.reminder);
  }

  Future<void> _openRelease() async {
    if (!mounted || _busy || !_shellShowing) return;
    await _show(SideloadPrompt.release);
  }

  Future<void> _show(SideloadPrompt prompt) async {
    _opening = true;
    final alert = await _alert(prompt);
    _opening = false;
    if (!mounted) return;
    // A page pushed meanwhile: the question waits for it to leave, a tap's change list is dropped.
    if (alert == null || !_shellShowing) {
      _changed();
      return;
    }
    if (prompt == SideloadPrompt.reminder) _prompted[_model] = true;
    Logger.shared.info(LogCategory.ui, 'sideload prompt', {'prompt': prompt.name});
    setState(() => _asked = _shown = alert);
    // A second tap while this one was being built: one alert answers both.
    _model.takeReleaseNotesRequest();
    unawaited(_motion.forward());
  }

  Future<_Alert?> _alert(SideloadPrompt prompt) async {
    switch (prompt) {
      case SideloadPrompt.release:
        final newer = _model.newer;
        if (newer == null) return null;
        final apps = await installedSourceApps(widget.canOpenLink);
        return _Alert(
          prompt,
          title: '有新版本 ${releaseLabel(newer)}',
          lines: newer.notes,
          action: apps.isEmpty ? '下载' : '更新',
          cancel: '稍后',
          release: newer,
          apps: apps,
        );
      case SideloadPrompt.reminder:
        return _Alert(
          prompt,
          title: '签名到期前提醒你？',
          message: '免费 Apple ID 签名 7 天后过期，到期前一天发通知提醒你重新签名。',
          action: '好',
          cancel: '不用',
        );
    }
  }

  /// The pink button when [yes], else the other, the dim or back. The change list stores nothing either way: the
  /// banner stays until its ✕ or the update.
  void _answer(_Alert alert, bool yes) {
    if (_asked != alert) return;
    Logger.shared.info(LogCategory.ui, 'sideload prompt answered', {'prompt': alert.prompt.name, 'yes': yes});
    if (alert.prompt == SideloadPrompt.reminder) unawaited(_model.answerReminder(yes));
    setState(() => _asked = null);
    unawaited(
      _motion.reverse().then((_) {
        if (!mounted) return;
        if (_asked == null) setState(() => _shown = null);
        // On the way to the signer, a tap during the fade doesn't bring the list back.
        if (alert.release != null && yes) _model.takeReleaseNotesRequest();
        // The launch's question held behind the change list asks now, and so does a banner tapped during the fade.
        _changed();
        // After the fade, so 在哪里更新 follows the alert rather than rising through it.
        if (alert.release case final release? when yes) {
          sendToUpdate(
            context,
            offer: (release: release, from: UpdateFrom.alert),
            apps: alert.apps,
            choice: _choice,
            openLink: widget.openLink,
          );
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    final up = _asked != null;
    return Stack(
      children: [
        Positioned.fill(
          child: SourceChoiceLayer(controller: _choice, openLink: widget.openLink),
        ),
        if (shown != null)
          Positioned.fill(
            child: PopScope(
              canPop: !up,
              onPopInvokedWithResult: (didPop, _) {
                if (didPop) return;
                if (_asked case final asked?) _answer(asked, false);
              },
              child: IgnorePointer(
                ignoring: !up,
                child: ExcludeSemantics(
                  excluding: !up,
                  // Up, it is modal: VoiceOver reads only it, not the page under it.
                  child: BlockSemantics(
                    blocking: up,
                    child: SettingsConfirm(
                      key: ValueKey('sideload-prompt-${shown.prompt.name}'),
                      title: shown.title,
                      message: shown.message,
                      lines: shown.lines,
                      action: shown.action,
                      onConfirm: () => _answer(shown, true),
                      cancel: shown.cancel,
                      onCancel: () => _answer(shown, false),
                      motion: _curve,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

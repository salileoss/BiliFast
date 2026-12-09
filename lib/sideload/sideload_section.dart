import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart';

import '../settings/settings_page.dart';
import '../shared/theme.dart';
import '../shared/toast.dart';
import 'sideload_links.dart';
import 'sideload_model.dart';

Future<bool> launchOutside(Uri link) => launchUrl(link, mode: LaunchMode.externalApplication);

/// Asks [canOpen] about [link], false when it throws.
Future<bool> tryLink(Uri link, Future<bool> Function(Uri link) canOpen) async {
  try {
    return await canOpen(link);
  } catch (error) {
    Logger.shared.warn(LogCategory.ui, 'link not checked', {'scheme': link.scheme, 'error': '${error.runtimeType}'});
    return false;
  }
}

/// Opens [link] with [open]; false, logged by its scheme, when nothing takes it: launchUrl answers false, or throws
/// where no app has the scheme.
Future<bool> tryOpen(Uri link, Future<bool> Function(Uri link) open) async {
  final fields = <String, Object>{'scheme': link.scheme, 'opened': false};
  try {
    if (await open(link)) return true;
  } catch (error) {
    fields['error'] = '${error.runtimeType}';
  }
  Logger.shared.warn(LogCategory.ui, 'link not opened', fields);
  return false;
}

/// Opens [link] with [open], and says so when nothing takes it.
Future<void> openOrToast(BuildContext context, Uri link, Future<bool> Function(Uri link) open) async {
  if (await tryOpen(link, open)) return;
  if (context.mounted) showToast(context, '打不开链接');
}

/// The signers that read the update source, by their add-source links.
enum SourceApp {
  sideStore('SideStore'),
  altStore('AltStore'),
  feather('Feather');

  const SourceApp(this.label);

  final String label;

  Uri get addSource => switch (this) {
    SourceApp.sideStore => sideStoreAddSource,
    SourceApp.altStore => altStoreAddSource,
    SourceApp.feather => featherAddSource,
  };
}

/// The signers on this device, as [canOpen] answers for their schemes (iOS only for those its Info.plist lists).
Future<List<SourceApp>> installedSourceApps(Future<bool> Function(Uri link) canOpen) async {
  final there = await Future.wait([for (final app in SourceApp.values) tryLink(app.addSource, canOpen)]);
  return [
    for (final (index, app) in SourceApp.values.indexed)
      if (there[index]) app,
  ];
}

/// Where a newer release was offered: the pink button of the change list 首页's release banner opens, or 设置's
/// 检查更新.
enum UpdateFrom { alert, settings }

typedef UpdateOffer = ({ReleaseInfo release, UpdateFrom from});

/// Takes a newer release to where it installs, for the change list and 检查更新 alike: the one signer on the phone through
/// its add-source link for BiliFast's source, where the update is a tap; the release page with none; with two or
/// more, [choice]'s 在哪里更新. iOS can't say which signer installed the app, only which ones are there.
void sendToUpdate(
  BuildContext context, {
  required UpdateOffer offer,
  required List<SourceApp> apps,
  required SourceChoiceController choice,
  required Future<bool> Function(Uri link) openLink,
}) {
  if (apps.length > 1) {
    choice.askWhere(apps, offer);
  } else {
    unawaited(openUpdate(context, apps.firstOrNull, offer: offer, openLink: openLink));
  }
}

/// Opens [app]'s add-source link, else the release page, which a link that doesn't open falls back to as well.
Future<void> openUpdate(
  BuildContext context,
  SourceApp? app, {
  required UpdateOffer offer,
  required Future<bool> Function(Uri link) openLink,
}) async {
  final String to;
  if (app != null && await tryOpen(app.addSource, openLink)) {
    to = app.name.toLowerCase();
  } else if (await tryOpen(offer.release.page, openLink)) {
    to = 'github';
  } else {
    if (context.mounted) showToast(context, '打不开链接');
    return;
  }
  Logger.shared.info(LogCategory.ui, 'sideload update opened', {'to': to, 'from': offer.from.name});
}

/// 签名到期's value: "11月10日 · 还剩 3 天", or "11月10日 · 今天到期".
String expiryLabel(DateTime expires, int daysLeft) {
  final day = expires.toLocal();
  return '${day.month}月${day.day}日 · ${daysLeft == 0 ? '今天到期' : '还剩 $daysLeft 天'}';
}

/// A release as 设置, the banner and the change list name it, by [versionLabel].
String releaseLabel(ReleaseInfo release) => versionLabel(release.version, release.build);

/// 设置's 签名 section for a sideloaded install: when the signature lapses, the reminder the day before, updates,
/// and the signers' update source. Nothing while the install isn't sideloaded.
class SideloadSection extends StatelessWidget {
  const SideloadSection({
    super.key,
    required this.model,
    required this.sources,
    required this.openLink,
    required this.canOpenLink,
  });

  static const refusedToast = '通知已关闭，请在系统设置里允许 BiliFast 发送通知';

  final SideloadModel model;
  final SourceChoiceController sources;
  final Future<bool> Function(Uri link) openLink;
  final Future<bool> Function(Uri link) canOpenLink;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model,
    builder: (context, _) {
      final signature = model.signature;
      if (signature == null) return const SizedBox.shrink();
      final daysLeft = model.daysLeft ?? 0;
      final newer = model.newer;
      return SettingsSection(
        footer: '免费 Apple ID 签名 7 天后过期，到期前在 SideStore 或电脑上重新签名。',
        children: [
          SettingsRow(
            key: const ValueKey('settings-signature'),
            title: '签名到期',
            value: expiryLabel(signature.expires, daysLeft),
            valueColor: daysLeft <= SideloadModel.warnDays ? BiliColors.failure : SettingsTheme.value,
          ),
          SettingsSwitchRow(
            key: const ValueKey('settings-reminder'),
            title: '到期提醒',
            value: model.reminderOn,
            onChanged: (on) => unawaited(_setReminder(context, on)),
          ),
          SettingsRow(
            key: const ValueKey('settings-update'),
            title: '检查更新',
            value: model.checking
                ? '检查中…'
                : newer != null
                ? '有新版本 ${releaseLabel(newer)}'
                : switch (model.lastCheck) {
                    CheckOutcome.answered => '已是最新',
                    CheckOutcome.failed => '检查失败',
                    null => null,
                  },
            onTap: () {
              if (model.newer case final newer?) {
                unawaited(_update(context, newer));
              } else {
                unawaited(model.checkNow());
              }
            },
          ),
          SettingsRow(
            key: const ValueKey('settings-add-source'),
            title: '添加更新源',
            onTap: () => unawaited(sources.ask(canOpenLink)),
          ),
        ],
      );
    },
  );

  Future<void> _setReminder(BuildContext context, bool on) async {
    if (await model.setReminder(on) || !context.mounted) return;
    showToast(context, refusedToast);
  }

  Future<void> _update(BuildContext context, ReleaseInfo release) async {
    final apps = await installedSourceApps(canOpenLink);
    if (!context.mounted) return;
    sendToUpdate(
      context,
      offer: (release: release, from: UpdateFrom.settings),
      apps: apps,
      choice: sources,
      openLink: openLink,
    );
  }
}

/// A choice of installed signers: 添加更新源's, or 在哪里更新's when it carries an [UpdateOffer].
typedef SourceChoice = ({List<SourceApp> apps, UpdateOffer? update});

/// Whether a choice of signers is up, and which: 添加更新源's, or 在哪里更新's for a newer release.
class SourceChoiceController extends ChangeNotifier {
  /// The choice while it is up, else null.
  SourceChoice? get choice => _choice;
  SourceChoice? _choice;

  /// The installed signers while the choice is up, else null.
  List<SourceApp>? get apps => _choice?.apps;

  bool _asking = false;
  bool _disposed = false;

  /// 添加更新源's, listing the signers [canOpen] finds.
  Future<void> ask(Future<bool> Function(Uri link) canOpen) async {
    if (_asking || _choice != null) return;
    _asking = true;
    try {
      final apps = await installedSourceApps(canOpen);
      if (_disposed || _choice != null) return;
      _choice = (apps: apps, update: null);
      notifyListeners();
    } finally {
      _asking = false;
    }
  }

  /// 在哪里更新, listing [apps] and then GitHub.
  void askWhere(List<SourceApp> apps, UpdateOffer offer) {
    if (_disposed || _choice != null) return;
    _choice = (apps: apps, update: offer);
    notifyListeners();
  }

  void close() {
    if (_choice == null) return;
    _choice = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// The choice over the page, in 51's alert, one row under another: 添加更新源's installed signers, 复制源地址 and 取消;
/// 在哪里更新's installed signers, GitHub 下载 and 取消. Back and the dim close it.
class SourceChoiceLayer extends StatefulWidget {
  const SourceChoiceLayer({super.key, required this.controller, required this.openLink});

  final SourceChoiceController controller;
  final Future<bool> Function(Uri link) openLink;

  @override
  State<SourceChoiceLayer> createState() => _SourceChoiceLayerState();
}

class _SourceChoiceLayerState extends State<SourceChoiceLayer> with SingleTickerProviderStateMixin {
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

  /// What is drawn, still while it fades out.
  SourceChoice? _shown;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final still = MediaQuery.disableAnimationsOf(context);
    _motion
      ..duration = still ? Duration.zero : SettingsTheme.confirmIn
      ..reverseDuration = still ? Duration.zero : SettingsTheme.confirmOut;
  }

  @override
  void didUpdateWidget(SourceChoiceLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    oldWidget.controller.removeListener(_changed);
    widget.controller.addListener(_changed);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _curve.dispose();
    _motion.dispose();
    super.dispose();
  }

  void _changed() {
    final choice = widget.controller.choice;
    if (choice != null) {
      setState(() => _shown = choice);
      unawaited(_motion.forward());
      return;
    }
    setState(() {});
    unawaited(
      _motion.reverse().then((_) {
        if (mounted && widget.controller.choice == null) setState(() => _shown = null);
      }),
    );
  }

  /// A signer's row, or GitHub 下载's as a null [app].
  void _pick(SourceApp? app) {
    final choice = widget.controller.choice;
    if (choice == null) return;
    widget.controller.close();
    if (choice.update case final offer?) {
      unawaited(openUpdate(context, app, offer: offer, openLink: widget.openLink));
    } else if (app != null) {
      Logger.shared.info(LogCategory.ui, 'settings add source', {'app': app.name});
      unawaited(openOrToast(context, app.addSource, widget.openLink));
    }
  }

  Future<void> _copy() async {
    if (widget.controller.choice == null) return;
    widget.controller.close();
    try {
      await Clipboard.setData(const ClipboardData(text: sourceUrl));
    } catch (error) {
      Logger.shared.warn(LogCategory.ui, 'source not copied', {'error': '${error.runtimeType}'});
      if (mounted) showToast(context, '复制失败');
      return;
    }
    if (mounted) showToast(context, '已复制');
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    if (shown == null) return const SizedBox.shrink();
    final open = widget.controller.choice != null;
    return PopScope(
      canPop: !open,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) widget.controller.close();
      },
      child: IgnorePointer(
        ignoring: !open,
        child: ExcludeSemantics(
          excluding: !open,
          // Up, it is modal: VoiceOver reads only it, not the rows under it.
          child: BlockSemantics(
            blocking: open,
            child: shown.update == null
                ? _SourceChoice(
                    title: '添加更新源',
                    apps: shown.apps,
                    motion: _curve,
                    onPick: _pick,
                    last: '复制源地址',
                    onLast: () => unawaited(_copy()),
                    onCancel: widget.controller.close,
                  )
                : _SourceChoice(
                    title: '在哪里更新',
                    apps: shown.apps,
                    motion: _curve,
                    onPick: _pick,
                    last: 'GitHub 下载',
                    onLast: () => _pick(null),
                    onCancel: widget.controller.close,
                  ),
          ),
        ),
      ),
    );
  }
}

class _SourceChoice extends StatelessWidget {
  const _SourceChoice({
    required this.title,
    required this.apps,
    required this.motion,
    required this.onPick,
    required this.last,
    required this.onLast,
    required this.onCancel,
  });

  final String title;
  final List<SourceApp> apps;
  final Animation<double> motion;
  final ValueChanged<SourceApp> onPick;

  /// The row after the signers'.
  final String last;
  final VoidCallback onLast;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final rule = SizedBox(
      height: SettingsTheme.confirmRule,
      child: ColoredBox(color: SettingsTheme.confirmRuleColor),
    );
    return DefaultTextStyle(
      style: TextStyle(
        fontFamily: BiliFonts.family,
        fontFamilyFallback: BiliFonts.fallback,
        color: SettingsTheme.confirmTitle,
        decoration: TextDecoration.none,
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: FadeTransition(
              opacity: motion,
              child: Semantics(
                button: true,
                label: '取消',
                onTap: onCancel,
                excludeSemantics: true,
                child: GestureDetector(
                  key: const ValueKey('source-choice-dim'),
                  behavior: HitTestBehavior.opaque,
                  onTap: onCancel,
                  child: const ColoredBox(color: SettingsTheme.confirmDim),
                ),
              ),
            ),
          ),
          Center(
            child: AnimatedBuilder(
              animation: motion,
              builder: (context, child) => Opacity(
                opacity: motion.value.clamp(0.0, 1.0),
                child: Transform.scale(
                  scale: SettingsTheme.confirmStartScale - (SettingsTheme.confirmStartScale - 1) * motion.value,
                  child: child,
                ),
              ),
              child: Container(
                key: const ValueKey('source-choice'),
                width: SettingsTheme.confirmWidth,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: SettingsTheme.confirm,
                  borderRadius: BorderRadius.circular(SettingsTheme.confirmRadius),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        SettingsTheme.confirmSide,
                        SettingsTheme.confirmTitleTop,
                        SettingsTheme.confirmSide,
                        SettingsTheme.confirmTitleTop,
                      ),
                      child: Text(
                        title,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontFamily: BiliFonts.family,
                          fontSize: SettingsTheme.confirmTitleText,
                          height: SettingsTheme.confirmTitleLine / SettingsTheme.confirmTitleText,
                          fontWeight: SettingsTheme.confirmTitleWeight,
                          color: SettingsTheme.confirmTitle,
                        ),
                      ),
                    ),
                    for (final app in apps) ...[
                      rule,
                      _ChoiceButton(label: app.label, color: SettingsTheme.confirmAction, onTap: () => onPick(app)),
                    ],
                    rule,
                    _ChoiceButton(label: last, color: SettingsTheme.confirmAction, onTap: onLast),
                    rule,
                    _ChoiceButton(label: '取消', color: SettingsTheme.confirmCancel, onTap: onCancel),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ChoiceButton extends StatefulWidget {
  const _ChoiceButton({required this.label, required this.color, required this.onTap});

  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  State<_ChoiceButton> createState() => _ChoiceButtonState();
}

class _ChoiceButtonState extends State<_ChoiceButton> {
  var _down = false;

  void _press(bool down) {
    if (_down != down) setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: widget.label,
    onTap: widget.onTap,
    excludeSemantics: true,
    child: GestureDetector(
      key: ValueKey('source-choice-${widget.label}'),
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onTapDown: (_) => _press(true),
      onTapUp: (_) => _press(false),
      onTapCancel: () => _press(false),
      child: AnimatedContainer(
        duration: SettingsTheme.confirmPressMotion,
        height: SettingsTheme.confirmButtonHeight,
        color: _down ? SettingsTheme.confirmPressed : SettingsTheme.confirm,
        alignment: Alignment.center,
        child: Text(
          widget.label,
          style: TextStyle(
            fontFamily: BiliFonts.family,
            fontSize: SettingsTheme.confirmButtonText,
            color: widget.color,
          ),
        ),
      ),
    ),
  );
}

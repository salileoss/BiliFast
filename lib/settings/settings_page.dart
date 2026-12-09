import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemUiOverlayStyle, appBuildName, appBuildNumber;
import 'package:url_launcher/url_launcher.dart' show canLaunchUrl;

import '../account/account_switch_page.dart';
import '../app/app_environment.dart';
import '../app/app_scope.dart';
import '../app/form_factor.dart';
import '../app/swipe_back_route.dart';
import '../shared/image_disk_cache.dart';
import '../shared/menu.dart';
import '../shared/theme.dart';
import '../shared/toast.dart';
import '../sideload/sideload_section.dart';
import '../video/intro/collection_row.dart' show Chevron;
import '../video/player_prefs.dart';
import 'app_icon.dart';
import 'app_icon_page.dart';
import 'btr_page.dart';
import 'dark_mode_page.dart';
import 'interface_settings_page.dart';
import 'offline_settings_page.dart';
import 'playback/autoplay_settings_page.dart' show AutoplayLabels;
import 'playback/home_feed_settings_page.dart';
import 'playback/playback_settings_page.dart';
import 'push_settings_page.dart';
import 'settings_confirm.dart';

/// What 设置 asks before doing (退出登录 as in 51).
enum SettingsConfirmKind {
  recents('清除最近观看？', '「最近在看的视频」列表会被清空。', '清除'),
  images('清除图片缓存？', '保存在手机上的图片会被删除，再看到时会重新下载。', '清除'),
  logout('退出登录', null, '确定');

  const SettingsConfirmKind(this.title, this.message, this.action);

  final String title;
  final String? message;
  final String action;
}

/// A size as 设置 shows it, "12.3 MB".
String megabytesLabel(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

/// A version as the app shows it: "1.6.1", with its build only when that isn't a release's 1, as a dev install's
/// clock number "1.6.1 (2612071640)" or a rebuilt release's "1.6.1 (2)".
String versionLabel(String name, Object? build) => build == null || '$build' == '1' ? name : '$name ($build)';

/// This build's version, as [versionLabel] shows it.
String buildVersionLabel() => switch (appBuildName) {
  final String name => versionLabel(name, appBuildNumber),
  null => '未知',
};

/// 设置 (50): 登录 while logged out, the playback pages, 离线缓存设置, 推送设置, 深色设置, 界面设置 on the iPhone, BTR,
/// 应用图标, clearing what the app keeps, 开发者 in dev builds, a sideloaded install's 签名, 退出登录 (51), and the version
/// under it all.
class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    this.developerPage,
    this.prefs,
    this.version,
    @visibleForTesting this.openLink = launchOutside,
    @visibleForTesting this.canOpenLink = canLaunchUrl,
  });

  /// Dev builds' 开发者 page; null hides its row.
  final WidgetBuilder? developerPage;

  /// [PlayerPrefs.shared] unless a test passes its own.
  final PlayerPrefs? prefs;

  /// The build's own unless a test passes one.
  final String? version;

  /// Opens a link outside the app: the release page, a signer's add-source link.
  final Future<bool> Function(Uri link) openLink;

  /// Whether a signer is there to take its add-source link.
  final Future<bool> Function(Uri link) canOpenLink;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> with SingleTickerProviderStateMixin {
  late final AnimationController _confirmMotion = AnimationController(
    vsync: this,
    duration: SettingsTheme.confirmIn,
    reverseDuration: SettingsTheme.confirmOut,
  );
  late final CurvedAnimation _confirmCurve = CurvedAnimation(
    parent: _confirmMotion,
    curve: Curves.easeOutCubic,
    reverseCurve: Curves.easeInCubic,
  );

  /// The confirm asked for, or null once it is answered (it may still be fading out as [_shown]).
  SettingsConfirmKind? _confirm;
  SettingsConfirmKind? _shown;
  bool _loggingOut = false;
  final _sources = SourceChoiceController();

  /// What the stored pictures take, once read.
  int? _imageBytes;
  bool _imageBytesAsked = false;

  AppIconChoice? _appIcon;

  PlayerPrefs get _prefs => widget.prefs ?? PlayerPrefs.shared;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final still = MediaQuery.disableAnimationsOf(context);
    _confirmMotion
      ..duration = still ? Duration.zero : SettingsTheme.confirmIn
      ..reverseDuration = still ? Duration.zero : SettingsTheme.confirmOut;
    if (!_imageBytesAsked) {
      _imageBytesAsked = true;
      final images = AppScope.of(context).imageCache;
      if (images != null) unawaited(_readImageBytes(images));
      unawaited(_readAppIcon(AppScope.of(context).appIcons));
    }
  }

  Future<void> _readAppIcon(AppIconHost host) async {
    try {
      final choice = await host.current();
      if (mounted) setState(() => _appIcon = choice);
    } catch (error) {
      Logger.shared.warn(LogCategory.app, 'app icon not read', {'error': '${error.runtimeType}'});
    }
  }

  void _openAppIcons(AppIconHost host) => unawaited(
    Navigator.of(context).push(
      SwipeBackPageRoute<void>(
        builder: (_) => AppIconPage(
          host: host,
          onChanged: (choice) {
            if (mounted) setState(() => _appIcon = choice);
          },
        ),
      ),
    ),
  );

  Future<void> _readImageBytes(ImageDiskCache images) async {
    final bytes = await images.sizeBytes();
    if (mounted) setState(() => _imageBytes = bytes);
  }

  Future<void> _clearImages(ImageDiskCache images) async {
    await images.clear();
    await _readImageBytes(images);
  }

  @override
  void dispose() {
    _sources.dispose();
    _confirmCurve.dispose();
    _confirmMotion.dispose();
    super.dispose();
  }

  void _ask(SettingsConfirmKind kind) {
    setState(() => _confirm = _shown = kind);
    unawaited(_confirmMotion.forward());
  }

  void _dismiss() {
    if (_confirm == null) return;
    setState(() => _confirm = null);
    unawaited(
      _confirmMotion.reverse().then((_) {
        if (mounted && _confirm == null) setState(() => _shown = null);
      }),
    );
  }

  Future<void> _perform(SettingsConfirmKind kind) async {
    if (_confirm != kind) return;
    final services = AppScope.of(context);
    Logger.shared.info(LogCategory.ui, 'settings clear', {'what': kind.name});
    switch (kind) {
      case SettingsConfirmKind.recents:
        services.recents.clear();
      case SettingsConfirmKind.images:
        if (services.imageCache case final images?) {
          unawaited(
            _clearImages(images).catchError((Object error) {
              Logger.shared.warn(LogCategory.ui, 'image cache not cleared', {'error': '${error.runtimeType}'});
            }),
          );
        }
      case SettingsConfirmKind.logout:
        await _logout(services.environment);
        return;
    }
    _dismiss();
  }

  Future<void> _logout(AppEnvironment environment) async {
    if (_loggingOut) return;
    _loggingOut = true;
    try {
      await environment.logout();
    } catch (error) {
      Logger.shared.warn(LogCategory.app, 'logout failed', {'error': '${error.runtimeType}'});
      if (!mounted) return;
      _dismiss();
      showToast(context, error is ServerLogoutFailed ? 'B 站未确认退出，登录已保留，请稍后重试' : '退出登录失败，请重试');
      return;
    } finally {
      _loggingOut = false;
    }
    if (!mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  /// The pages under 设置 change [PlayerPrefs], which tells no one, so the values shown are read again on return.
  void _push(WidgetBuilder builder) => unawaited(
    Navigator.of(context).push(SwipeBackPageRoute<void>(builder: builder)).then((_) {
      if (mounted) setState(() {});
    }),
  );

  @override
  Widget build(BuildContext context) {
    final services = AppScope.of(context);
    final environment = services.environment;
    final recents = services.recents;
    final developerPage = widget.developerPage;
    final imageBytes = _imageBytes;
    return PopScope(
      canPop: _confirm == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _dismiss();
      },
      child: Stack(
        children: [
          ListenableBuilder(
            listenable: Listenable.merge([environment, recents]),
            builder: (context, _) {
              final account = environment.account;
              return SettingsScaffold(
                title: '设置',
                children: [
                  if (account is LoggedOut ||
                      account is LoginExpired ||
                      environment.hasAccountVault ||
                      environment.savedAccounts.isNotEmpty)
                    SettingsSection(
                      children: [
                        if (account is LoggedOut || account is LoginExpired)
                          SettingsRow(
                            key: ValueKey(account is LoginExpired ? 'settings-relogin' : 'settings-login'),
                            title: account is LoginExpired ? '重新登录' : '登录',
                            onTap: () => unawaited(services.loginGate.request(context)),
                          ),
                        if (environment.hasAccountVault || environment.savedAccounts.isNotEmpty)
                          SettingsRow(
                            key: const ValueKey('settings-switch-account'),
                            title: '切换账号',
                            onTap: () => _push((_) => const AccountSwitchPage()),
                          ),
                      ],
                    ),
                  SettingsSection(
                    children: [
                      SettingsRow(
                        key: const ValueKey('settings-home-feed'),
                        title: '首页推荐设置',
                        value: '双列/${_prefs.homeAutoplay.homeLabel}',
                        onTap: () => _push((_) => HomeFeedSettingsPage(prefs: _prefs)),
                      ),
                      SettingsRow(
                        key: const ValueKey('settings-playback'),
                        title: '播放设置',
                        onTap: () => _push((_) => PlaybackSettingsPage(prefs: _prefs)),
                      ),
                      SettingsRow(
                        key: const ValueKey('settings-offline'),
                        title: '离线缓存设置',
                        onTap: () => _push((_) => OfflineSettingsPage(prefs: services.offlinePrefs)),
                      ),
                    ],
                  ),
                  SettingsSection(
                    children: [
                      SettingsRow(
                        key: const ValueKey('settings-push'),
                        title: '推送设置',
                        onTap: () => _push((_) => PushSettingsPage(host: services.notify)),
                      ),
                    ],
                  ),
                  SettingsSection(
                    children: [
                      SettingsRow(
                        key: const ValueKey('settings-dark-mode'),
                        title: '深色设置',
                        onTap: () => _push((_) => DarkModePage(model: services.appearance)),
                      ),
                    ],
                  ),
                  // The glass bar is the iPhone's alone, so on the iPad the page would hold nothing that works.
                  if (!FormFactor.of(context).isPad)
                    SettingsSection(
                      children: [
                        SettingsRow(
                          key: const ValueKey('settings-interface'),
                          title: '界面设置',
                          onTap: () => _push((_) => InterfaceSettingsPage(prefs: services.interfacePrefs)),
                        ),
                      ],
                    ),
                  SettingsSection(
                    children: [
                      SettingsRow(
                        key: const ValueKey('settings-btr'),
                        title: 'BTR',
                        value: _prefs.btr ? '开启' : '关闭',
                        onTap: () => _push((_) => BtrPage(prefs: _prefs)),
                      ),
                    ],
                  ),
                  SettingsSection(
                    children: [
                      SettingsRow(
                        key: const ValueKey('settings-app-icon'),
                        title: '应用图标',
                        value: _appIcon?.label,
                        onTap: () => _openAppIcons(services.appIcons),
                      ),
                    ],
                  ),
                  SettingsSection(
                    children: [
                      SettingsRow(
                        key: const ValueKey('settings-recents'),
                        title: '清除最近观看',
                        enabled: recents.items.isNotEmpty,
                        onTap: () => _ask(SettingsConfirmKind.recents),
                      ),
                      if (services.imageCache != null)
                        SettingsRow(
                          key: const ValueKey('settings-images'),
                          title: '清除图片缓存',
                          value: imageBytes == null ? null : megabytesLabel(imageBytes),
                          onTap: () => _ask(SettingsConfirmKind.images),
                        ),
                    ],
                  ),
                  if (developerPage != null)
                    SettingsSection(
                      children: [
                        SettingsRow(
                          key: const ValueKey('settings-developer'),
                          title: '开发者',
                          onTap: () => _push(developerPage),
                        ),
                      ],
                    ),
                  SideloadSection(
                    model: services.sideload,
                    sources: _sources,
                    openLink: widget.openLink,
                    canOpenLink: widget.canOpenLink,
                  ),
                  if (account is LoggedIn || environment.logoutIncomplete || environment.loginUnreadable)
                    SettingsSection(
                      children: [
                        SettingsRow(
                          key: const ValueKey('settings-logout'),
                          title: '退出登录',
                          onTap: () => _ask(SettingsConfirmKind.logout),
                        ),
                      ],
                    ),
                  _VersionLine(widget.version ?? buildVersionLabel()),
                ],
              );
            },
          ),
          Positioned.fill(
            child: SourceChoiceLayer(controller: _sources, openLink: widget.openLink),
          ),
          if (_shown case final shown?)
            Positioned.fill(
              child: IgnorePointer(
                ignoring: _confirm == null,
                child: ExcludeSemantics(
                  excluding: _confirm == null,
                  // Up, it is modal: VoiceOver reads only it, not the rows under it.
                  child: BlockSemantics(
                    blocking: _confirm != null,
                    child: SettingsConfirm(
                      title: shown.title,
                      message: shown.message,
                      action: shown.action,
                      motion: _confirmCurve,
                      onConfirm: () => unawaited(_perform(shown)),
                      onCancel: _dismiss,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _VersionLine extends StatelessWidget {
  const _VersionLine(this.version);

  final String version;

  @override
  Widget build(BuildContext context) {
    final style = SettingsSection.footerStyle;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: BiliMetrics.settingsSectionGap),
      child: Text(
        '版本 $version',
        key: const ValueKey('settings-version'),
        textAlign: TextAlign.center,
        style: style,
        strutStyle: BiliFonts.strutOf(context, style),
      ),
    );
  }
}

/// A settings page (50): the white bar with its bold title and ‹ under the status bar, over the grey page with
/// its sections stacked below.
class SettingsScaffold extends StatelessWidget {
  const SettingsScaffold({super.key, required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final padding = MediaQuery.paddingOf(context);
    final titleStyle = TextStyle(
      fontFamily: BiliFonts.family,
      fontSize: SettingsTheme.barTitleText,
      fontWeight: SettingsTheme.barTitleWeight,
      color: SettingsTheme.barTitle,
    );
    // Its own, not the app's default: pushed or swiped back over a dressed 我的, the page under it is still drawn and
    // its light style would be found through this one.
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: BiliTheme.dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: Scaffold(
        backgroundColor: SettingsTheme.page,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ColoredBox(
              color: SettingsTheme.bar,
              child: Padding(
                padding: EdgeInsets.only(top: padding.top),
                child: SizedBox(
                  height: SettingsTheme.barHeight,
                  child: Stack(
                    children: [
                      Center(
                        // Under the Scaffold's Material, whose style the title takes.
                        child: Builder(
                          builder: (context) => Text(
                            title,
                            maxLines: 1,
                            style: titleStyle,
                            strutStyle: BiliFonts.strutOf(context, titleStyle),
                          ),
                        ),
                      ),
                      const Positioned(
                        left: SettingsTheme.backLeft - (SettingsTheme.backTarget - SettingsTheme.backGlyphWidth) / 2,
                        top: 0,
                        bottom: 0,
                        width: SettingsTheme.backTarget,
                        child: _BackButton(),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Expanded(
              child: MediaQuery.removePadding(
                context: context,
                removeTop: true,
                child: ListView(
                  padding: EdgeInsets.only(bottom: padding.bottom),
                  children: children,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BackButton extends StatelessWidget {
  const _BackButton();

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: '返回',
    onTap: () => unawaited(Navigator.of(context).maybePop()),
    excludeSemantics: true,
    child: GestureDetector(
      key: const ValueKey('settings-back'),
      behavior: HitTestBehavior.opaque,
      onTap: () => unawaited(Navigator.of(context).maybePop()),
      child: Center(
        child: Transform.flip(
          flipX: true,
          child: Chevron(
            size: const Size(SettingsTheme.backGlyphWidth, SettingsTheme.backGlyphHeight),
            stroke: SettingsTheme.backStroke,
            color: SettingsTheme.backGlyph,
          ),
        ),
      ),
    ),
  );
}

/// How a section starts and how its rows are ruled: 设置's grey gap and full-width hairline (50), or one of the
/// playback pages' own (170, 174, 178, 179).
class SettingsSectionLook {
  const SettingsSectionLook({
    this.top = BiliMetrics.settingsSectionGap,
    this.topRule = true,
    this.labelCentre = 0,
    this.labelInset = SettingsTheme.rowInset,
    this.inset = SettingsTheme.rowInset,
    this.ruleEnd = 0,
    this.rule = SettingsTheme.hairline,
  });

  static const standard = SettingsSectionLook();

  /// 174's: a grey label over the full-width hairline.
  static const labelled = SettingsSectionLook(
    top: SettingsListTheme.labelHeight,
    labelCentre: SettingsListTheme.labelCentre,
    labelInset: SettingsListTheme.labelInset,
  );

  /// 首页推荐设置's (170): the label straight over the rows, and thicker hairlines.
  static const feed = SettingsSectionLook(
    top: SettingsListTheme.feedLabelHeight,
    topRule: false,
    labelCentre: SettingsListTheme.feedLabelCentre,
    labelInset: SettingsListTheme.feedLabelInset,
    rule: SettingsListTheme.feedRule,
  );

  /// 首页推荐设置's last section, 首页单双列切换.
  static const feedLink = SettingsSectionLook(top: SettingsListTheme.plainGap, topRule: false);

  /// 178's: the note over the picks, the rows and hairlines further out, the hairlines short of the right edge.
  static const note = SettingsSectionLook(
    top: SettingsListTheme.noteHeight,
    topRule: false,
    labelCentre: SettingsListTheme.noteCentre,
    labelInset: SettingsListTheme.pickerInset,
    inset: SettingsListTheme.pickerInset,
    ruleEnd: SettingsListTheme.pickerRuleEnd,
  );

  /// 179's: the picks 20 pt under the bar.
  static const picker = SettingsSectionLook(
    top: SettingsListTheme.plainGap,
    topRule: false,
    inset: SettingsListTheme.pickerInset,
    rule: SettingsListTheme.homePickerRule,
  );

  /// The grey above the rows, the label in it when there is one, its middle [labelCentre] down.
  final double top;
  final bool topRule;
  final double labelCentre;
  final double labelInset;

  /// Where the hairline under each row starts and how far short of the right edge it stops.
  final double inset;
  final double ruleEnd;
  final double rule;
}

/// [child], one line, placed in a Stack so its Chinese glyphs' middle is [centre] below the Stack's top.
Widget settingsLineAt({required double centre, required Widget child, double left = 0, double right = 0}) {
  return Positioned(
    left: left,
    right: right,
    top: centre - SettingsListTheme.lineBand / 2,
    height: SettingsListTheme.lineBand,
    child: Align(alignment: Alignment.centerLeft, child: child),
  );
}

/// One line of grey text, cut short when it doesn't fit.
Widget _greyLine(String text, double size, Color color) {
  final style = TextStyle(fontFamily: BiliFonts.family, fontSize: size, color: color);
  return Builder(
    builder: (context) => Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
      strutStyle: BiliFonts.strutOf(context, style),
    ),
  );
}

/// The grey gap, a full-width hairline (dropped by looks that set `topRule: false`), then white rows each with an
/// inset hairline under it, a switch row with a second line over a thicker one; grey text below when there is a
/// [footer]. A [label] sits in the gap; the [look] sets the gap, the hairlines and the label's place.
class SettingsSection extends StatelessWidget {
  const SettingsSection({
    super.key,
    required this.children,
    this.footer,
    this.label,
    this.look = SettingsSectionLook.standard,
  });

  /// A one-line row's height above its hairline.
  static const rowHeight = BiliMetrics.settingsRowHeight - SettingsTheme.hairline;

  final List<Widget> children;
  final String? footer;
  final String? label;
  final SettingsSectionLook look;

  static TextStyle get footerStyle =>
      TextStyle(fontFamily: BiliFonts.family, fontSize: SettingsTheme.footerText, color: SettingsTheme.footer);

  @override
  Widget build(BuildContext context) {
    final label = this.label;
    Widget ruleUnder(Widget row) => ColoredBox(
      color: SettingsTheme.hairlineColor,
      child: SizedBox(
        height: switch (row) {
          SettingsSwitchRow(subtitle: _?) => SettingsListTheme.switchTallRule,
          _ => look.rule,
        },
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: look.top,
          child: label == null
              ? null
              : Stack(
                  children: [
                    settingsLineAt(
                      centre: look.labelCentre,
                      left: look.labelInset,
                      right: look.labelInset,
                      child: _greyLine(label, SettingsListTheme.labelText, SettingsListTheme.label),
                    ),
                  ],
                ),
        ),
        if (look.topRule)
          ColoredBox(
            color: SettingsTheme.hairlineColor,
            child: const SizedBox(height: SettingsTheme.hairline),
          ),
        ColoredBox(
          color: SettingsTheme.row,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final child in children) ...[
                child,
                Padding(
                  padding: EdgeInsets.only(left: look.inset, right: look.ruleEnd),
                  child: ruleUnder(child),
                ),
              ],
            ],
          ),
        ),
        if (footer case final footer?)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              SettingsTheme.rowInset,
              SettingsTheme.footerTop,
              SettingsTheme.rowInset,
              SettingsTheme.footerBottom,
            ),
            child: Text(footer, style: footerStyle, strutStyle: BiliFonts.strutOf(context, footerStyle)),
          ),
      ],
    );
  }
}

/// A row: its title, the value in grey when there is one, and a › when it does something.
/// A row that is not [enabled] greys its title and ignores taps.
class SettingsRow extends StatelessWidget {
  SettingsRow({
    super.key,
    required this.title,
    this.value,
    Color? valueColor,
    this.onTap,
    this.enabled = true,
    this.height = SettingsSection.rowHeight,
  }) : valueColor = valueColor ?? SettingsTheme.value;

  final String title;
  final String? value;
  final Color valueColor;
  final VoidCallback? onTap;
  final bool enabled;
  final double height;

  /// A row's title, set where 50's are.
  static Widget titleText(String title, {Color? color, double size = SettingsTheme.rowTitleText}) {
    final style = TextStyle(fontFamily: BiliFonts.family, fontSize: size, color: color ?? SettingsTheme.rowTitle);
    return Builder(
      builder: (context) => Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
        strutStyle: BiliFonts.strutOf(context, style),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final value = this.value;
    final active = enabled ? onTap : null;
    final valueStyle = TextStyle(
      fontFamily: BiliFonts.family,
      fontSize: BiliMetrics.settingsValueText,
      color: valueColor,
    );
    return MergeSemantics(
      child: Semantics(
        button: onTap != null,
        enabled: onTap == null || enabled,
        child: PressHighlight(
          onTap: active,
          child: SizedBox(
            height: height,
            child: Padding(
              padding: const EdgeInsets.only(left: SettingsTheme.rowInset, right: SettingsTheme.chevronRight),
              child: Row(
                children: [
                  Expanded(
                    child: titleText(title, color: enabled ? SettingsTheme.rowTitle : SettingsTheme.rowDisabled),
                  ),
                  if (value != null)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: BiliMetrics.settingsValueWidth),
                      child: Text(
                        value,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: valueStyle,
                        strutStyle: BiliFonts.strutOf(context, valueStyle),
                      ),
                    ),
                  if (onTap != null) ...[
                    if (value != null) const SizedBox(width: SettingsTheme.valueGap),
                    Chevron(
                      size: const Size(SettingsTheme.chevronWidth, SettingsTheme.chevronHeight),
                      stroke: SettingsTheme.chevronStroke,
                      color: SettingsTheme.chevron,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A row with a switch at its end; the whole row flips it. A [subtitle] puts a grey second line under the title, in a
/// taller row (172-174).
class SettingsSwitchRow extends StatelessWidget {
  const SettingsSwitchRow({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.height = SettingsSection.rowHeight,
    this.tallHeight = SettingsListTheme.switchTallHeight,
  });

  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  /// The row's height without a [subtitle], and with one.
  final double height;
  final double tallHeight;

  static const _textRight = SettingsListTheme.switchRight + SettingsListTheme.switchWidth + SettingsTheme.valueGap;

  @override
  Widget build(BuildContext context) {
    final subtitle = this.subtitle;
    void flip() => onChanged(!value);
    return MergeSemantics(
      child: Semantics(
        toggled: value,
        onTap: flip,
        child: PressHighlight(
          onTap: flip,
          child: SizedBox(
            height: subtitle == null ? height : tallHeight,
            child: Stack(
              children: [
                if (subtitle == null)
                  Positioned.fill(
                    left: SettingsTheme.rowInset,
                    right: _textRight,
                    child: Align(alignment: Alignment.centerLeft, child: SettingsRow.titleText(title)),
                  )
                else ...[
                  settingsLineAt(
                    centre: SettingsListTheme.switchTitleCentre,
                    left: SettingsTheme.rowInset,
                    right: _textRight,
                    child: SettingsRow.titleText(title),
                  ),
                  settingsLineAt(
                    centre: SettingsListTheme.switchSubtitleCentre,
                    left: SettingsTheme.rowInset,
                    right: _textRight,
                    child: _greyLine(subtitle, SettingsListTheme.subtitleText, SettingsListTheme.subtitle),
                  ),
                ],
                Positioned(
                  right: SettingsListTheme.switchRight,
                  top:
                      (subtitle == null ? SettingsListTheme.switchCentre : SettingsListTheme.switchTallCentre) -
                      SettingsListTheme.switchHeight / 2,
                  child: _Switch(on: value),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The settings pages' switch (172): a pill, pink on and grey off, its knob a white pill inside the border.
class _Switch extends StatelessWidget {
  const _Switch({required this.on});

  final bool on;

  @override
  Widget build(BuildContext context) {
    const knobHeight = SettingsListTheme.switchHeight - 2 * SettingsListTheme.switchBorder;
    final motion = MediaQuery.disableAnimationsOf(context) ? Duration.zero : SettingsTheme.switchMotion;
    return AnimatedContainer(
      key: const ValueKey('settings-switch'),
      duration: motion,
      curve: Curves.easeOutCubic,
      width: SettingsListTheme.switchWidth,
      height: SettingsListTheme.switchHeight,
      padding: const EdgeInsets.all(SettingsListTheme.switchBorder),
      decoration: BoxDecoration(
        color: on ? SettingsListTheme.switchOn : SettingsListTheme.switchOff,
        borderRadius: BorderRadius.circular(SettingsListTheme.switchHeight / 2),
      ),
      child: AnimatedAlign(
        duration: motion,
        curve: Curves.easeOutCubic,
        alignment: on ? Alignment.centerRight : Alignment.centerLeft,
        child: Container(
          width: SettingsListTheme.switchKnobWidth,
          height: knobHeight,
          decoration: BoxDecoration(
            color: SettingsListTheme.switchKnob,
            borderRadius: BorderRadius.circular(knobHeight / 2),
          ),
        ),
      ),
    );
  }
}

/// Where a ✓ row puts its parts: 首页推荐设置's (170) or a picker's (178, 179). Middles are the Chinese glyphs' and
/// the ✓'s ink, from the row's top; [checkEnd] is how far short of the right edge the ✓'s ink stops.
class SettingsPickLook {
  const SettingsPickLook({
    required this.inset,
    required this.height,
    required this.titleCentre,
    required this.checkCentre,
    required this.checkEnd,
    required this.checkShort,
    required this.checkLong,
    required this.checkStroke,
    this.titleText = SettingsTheme.rowTitleText,
    this.tallHeight = SettingsListTheme.feedTallHeight,
    this.tallTitleCentre = SettingsListTheme.feedTallTitleCentre,
    this.tallSubtitleCentre = SettingsListTheme.feedTallSubtitleCentre,
    this.tallCheckCentre = SettingsListTheme.feedTallCheckCentre,
  });

  static const feed = SettingsPickLook(
    inset: SettingsTheme.rowInset,
    height: SettingsListTheme.feedHeight,
    titleCentre: SettingsListTheme.feedTitleCentre,
    checkCentre: SettingsListTheme.feedCheckCentre,
    checkEnd: SettingsListTheme.feedCheckEnd,
    checkShort: SettingsListTheme.feedCheckShort,
    checkLong: SettingsListTheme.feedCheckLong,
    checkStroke: SettingsListTheme.feedCheckStroke,
  );

  static const picker = SettingsPickLook(
    inset: SettingsListTheme.pickerInset,
    height: SettingsListTheme.pickerHeight,
    titleCentre: SettingsListTheme.pickerTitleCentre,
    checkCentre: SettingsListTheme.pickerCheckCentre,
    checkEnd: SettingsListTheme.pickerCheckEnd,
    checkShort: SettingsListTheme.pickerCheckShort,
    checkLong: SettingsListTheme.pickerCheckLong,
    checkStroke: SettingsListTheme.pickerCheckStroke,
    titleText: SettingsListTheme.pickerTitleText,
  );

  /// 179's: [picker]'s rows a pixel shorter.
  static const homePicker = SettingsPickLook(
    inset: SettingsListTheme.pickerInset,
    height: SettingsListTheme.homePickerHeight,
    titleCentre: SettingsListTheme.pickerTitleCentre,
    checkCentre: SettingsListTheme.pickerCheckCentre,
    checkEnd: SettingsListTheme.pickerCheckEnd,
    checkShort: SettingsListTheme.pickerCheckShort,
    checkLong: SettingsListTheme.pickerCheckLong,
    checkStroke: SettingsListTheme.pickerCheckStroke,
    titleText: SettingsListTheme.pickerTitleText,
  );

  final double inset;
  final double height;
  final double titleCentre;
  final double checkCentre;
  final double checkEnd;
  final double checkShort;
  final double checkLong;
  final double checkStroke;
  final double titleText;

  /// With a second line.
  final double tallHeight;
  final double tallTitleCentre;
  final double tallSubtitleCentre;
  final double tallCheckCentre;

  Size get checkSize => Size(checkShort + checkLong + checkStroke, checkLong + checkStroke);
}

/// A row picked with a tap, a pink ✓ at the end of the [chosen] one; a [subtitle] puts a grey second line under the
/// title, in a taller row.
class SettingsPickRow extends StatelessWidget {
  const SettingsPickRow({
    super.key,
    required this.title,
    required this.chosen,
    required this.onTap,
    this.subtitle,
    this.look = SettingsPickLook.feed,
  });

  final String title;
  final String? subtitle;
  final bool chosen;
  final VoidCallback onTap;
  final SettingsPickLook look;

  @override
  Widget build(BuildContext context) {
    final subtitle = this.subtitle;
    final check = look.checkSize;
    final textRight = look.checkEnd + check.width + SettingsTheme.valueGap;
    final checkCentre = subtitle == null ? look.checkCentre : look.tallCheckCentre;
    return MergeSemantics(
      child: Semantics(
        button: true,
        selected: chosen,
        onTap: onTap,
        child: PressHighlight(
          onTap: onTap,
          child: SizedBox(
            height: subtitle == null ? look.height : look.tallHeight,
            child: Stack(
              children: [
                settingsLineAt(
                  centre: subtitle == null ? look.titleCentre : look.tallTitleCentre,
                  left: look.inset,
                  right: textRight,
                  child: SettingsRow.titleText(title, size: look.titleText),
                ),
                if (subtitle != null)
                  settingsLineAt(
                    centre: look.tallSubtitleCentre,
                    left: look.inset,
                    right: textRight,
                    child: _greyLine(subtitle, SettingsListTheme.subtitleText, SettingsListTheme.subtitle),
                  ),
                if (chosen)
                  Positioned(
                    right: look.checkEnd,
                    top: checkCentre - check.height / 2,
                    child: CustomPaint(
                      key: const ValueKey('settings-check'),
                      size: check,
                      painter: SettingsCheckPainter(look.checkShort, look.checkLong, look.checkStroke),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The ✓: a short arm down to the corner and a long one up, both at 45°, with round ends.
class SettingsCheckPainter extends CustomPainter {
  const SettingsCheckPainter(this.short, this.long, this.stroke);

  final double short;
  final double long;
  final double stroke;

  @override
  void paint(Canvas canvas, Size size) {
    final half = stroke / 2;
    canvas.drawPath(
      Path()
        ..moveTo(half, half + long - short)
        ..lineTo(half + short, half + long)
        ..lineTo(half + short + long, half),
      Paint()
        ..color = BiliColors.pink
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(SettingsCheckPainter old) => old.short != short || old.long != long || old.stroke != stroke;
}

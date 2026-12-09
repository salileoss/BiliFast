import 'package:bili_core/api.dart' show SponsorCategory;
import 'package:flutter/material.dart';

import '../../shared/theme.dart';
import '../../sponsor/sponsor_look.dart';
import '../../video/player_prefs.dart';
import '../settings_page.dart';
import 'playback_settings_page.dart';

/// 播放设置 → 空降助手: the switch for the community's segments, their marks on the bar and the skip reports, then
/// what each category does, each on its own choice page.
class SponsorSettingsPage extends StatefulWidget {
  const SponsorSettingsPage({super.key, this.prefs});

  /// [PlayerPrefs.shared] unless a test passes its own.
  final PlayerPrefs? prefs;

  @override
  State<SponsorSettingsPage> createState() => _SponsorSettingsPageState();
}

class _SponsorSettingsPageState extends State<SponsorSettingsPage> {
  PlayerPrefs get _prefs => widget.prefs ?? PlayerPrefs.shared;

  void _flip(String key, bool on, void Function(PlayerPrefs prefs) change) {
    setState(() => change(_prefs));
    logPlaybackSetting(key, on);
  }

  void _openCategory(SponsorCategory category) => openSettingsPage(
    context,
    (_) => SponsorModePage(
      category: category,
      mode: _prefs.sponsorMode(category),
      onChanged: (mode) {
        _prefs.setSponsorMode(category, mode);
        logPlaybackSetting('sponsorMode.${category.key}', mode.name);
      },
    ),
    then: () {
      if (mounted) setState(() {});
    },
  );

  @override
  Widget build(BuildContext context) => SettingsScaffold(
    title: '空降助手',
    children: [
      SettingsSection(
        children: [
          SettingsSwitchRow(
            key: const ValueKey('sponsor-on'),
            title: '空降助手',
            subtitle: '自动跳过恰饭等片段',
            value: _prefs.sponsorOn,
            onChanged: (on) => _flip('sponsorOn', on, (prefs) => prefs.sponsorOn = on),
          ),
          SettingsSwitchRow(
            key: const ValueKey('sponsor-bar'),
            title: '进度条标记片段',
            value: _prefs.sponsorBar,
            onChanged: (on) => _flip('sponsorBar', on, (prefs) => prefs.sponsorBar = on),
          ),
          SettingsSwitchRow(
            key: const ValueKey('sponsor-report'),
            title: '上报跳过次数',
            subtitle: '匿名，帮社区统计',
            value: _prefs.sponsorReport,
            onChanged: (on) => _flip('sponsorReport', on, (prefs) => prefs.sponsorReport = on),
          ),
        ],
      ),
      SettingsSection(
        footer: '片段由空降助手社区标记',
        children: [
          for (final category in SponsorCategory.values)
            SettingsRow(
              key: ValueKey('sponsor-category-${category.key}'),
              title: category.label,
              value: category.modeWords(_prefs.sponsorMode(category)).label,
              onTap: () => _openCategory(category),
            ),
        ],
      ),
    ],
  );
}

/// One category's modes, picked with a tap; the page stays open with the ✓ on the new one.
class SponsorModePage extends StatefulWidget {
  const SponsorModePage({super.key, required this.category, required this.mode, required this.onChanged});

  final SponsorCategory category;
  final SkipMode mode;
  final ValueChanged<SkipMode> onChanged;

  @override
  State<SponsorModePage> createState() => _SponsorModePageState();
}

class _SponsorModePageState extends State<SponsorModePage> {
  late SkipMode _mode = widget.mode;

  void _pick(SkipMode mode) {
    if (mode == _mode) return;
    setState(() => _mode = mode);
    widget.onChanged(mode);
  }

  Widget _row(SkipMode mode) {
    final (:label, :note) = widget.category.modeWords(mode);
    return SettingsPickRow(
      key: ValueKey('sponsor-mode-${mode.name}'),
      title: label,
      subtitle: note,
      chosen: mode == _mode,
      onTap: () => _pick(mode),
    );
  }

  @override
  Widget build(BuildContext context) {
    final category = widget.category;
    return SettingsScaffold(
      title: category.label,
      children: [
        SettingsSection(
          // 170's ✓ rows sit on its thicker hairlines.
          look: const SettingsSectionLook(rule: SettingsListTheme.feedRule),
          children: [for (final mode in category.modes) _row(mode)],
        ),
      ],
    );
  }
}

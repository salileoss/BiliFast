import 'package:flutter/material.dart';

import '../../shared/theme.dart';
import '../../video/player_prefs.dart';
import '../settings_page.dart';
import 'playback_settings_page.dart';

/// 播放设置 → 其它设置 (279). Only 全屏播放面板展示同时在看人数 is ours; 音量均衡 and its two modes, 护眼模式, 色觉辅助
/// and 启用https播放 are drawn as 279 shows them and toast.
class OtherSettingsPage extends StatefulWidget {
  const OtherSettingsPage({super.key, this.prefs});

  /// [PlayerPrefs.shared] unless a test passes its own.
  final PlayerPrefs? prefs;

  @override
  State<OtherSettingsPage> createState() => _OtherSettingsPageState();
}

class _OtherSettingsPageState extends State<OtherSettingsPage> {
  PlayerPrefs get _prefs => widget.prefs ?? PlayerPrefs.shared;

  // 音量均衡's modes sit between its row and 护眼模式, ruled further in, so the page is one section in three parts.
  static const _volume = SettingsSectionLook(
    top: 0,
    topRule: false,
    inset: SettingsListTheme.volumeInset,
    rule: SettingsListTheme.volumeRule,
  );
  static const _rest = SettingsSectionLook(top: 0, topRule: false);

  static const _choice = SettingsPickLook(
    inset: SettingsListTheme.volumeInset,
    height: SettingsListTheme.volumeHeight,
    titleCentre: SettingsListTheme.switchTitleCentre,
    checkCentre: SettingsListTheme.switchTallCentre,
    checkEnd: SettingsListTheme.volumeCheckEnd,
    checkShort: SettingsListTheme.feedCheckShort,
    checkLong: SettingsListTheme.feedCheckLong,
    checkStroke: SettingsListTheme.feedCheckStroke,
    tallHeight: SettingsListTheme.volumeHeight,
    tallTitleCentre: SettingsListTheme.switchTitleCentre,
    tallSubtitleCentre: SettingsListTheme.switchSubtitleCentre,
    tallCheckCentre: SettingsListTheme.switchTallCentre,
  );

  @override
  Widget build(BuildContext context) {
    void soon() => showNotBuilt(context);
    return SettingsScaffold(
      title: '其它设置',
      children: [
        SettingsSection(
          children: [
            SettingsSwitchRow(
              key: const ValueKey('other-viewers'),
              title: '全屏播放面板展示同时在看人数',
              value: _prefs.showViewers,
              onChanged: (on) {
                setState(() => _prefs.showViewers = on);
                logPlaybackSetting('showViewers', on);
              },
            ),
            SettingsSwitchRow(
              key: const ValueKey('other-volume'),
              title: '音量均衡',
              value: true,
              onChanged: (_) => soon(),
            ),
          ],
        ),
        ColoredBox(
          color: SettingsTheme.row,
          child: const SizedBox(height: SettingsListTheme.volumeTop),
        ),
        SettingsSection(
          look: _volume,
          children: [
            SettingsPickRow(
              key: const ValueKey('other-volume-standard'),
              title: '标准模式',
              subtitle: '自动平衡不同视频间的音量大小',
              chosen: true,
              onTap: soon,
              look: _choice,
            ),
            SettingsPickRow(
              key: const ValueKey('other-volume-dynamic'),
              title: '高动态模式',
              subtitle: '保留更多声音细节，但音量更小',
              chosen: false,
              onTap: soon,
              look: _choice,
            ),
          ],
        ),
        SettingsSection(
          look: _rest,
          children: [
            SettingsSwitchRow(
              key: const ValueKey('other-eye-care'),
              title: '护眼模式',
              value: false,
              onChanged: (_) => soon(),
            ),
            SettingsSwitchRow(
              key: const ValueKey('other-colour-assist'),
              title: '色觉辅助',
              value: false,
              onChanged: (_) => soon(),
            ),
            SettingsSwitchRow(
              key: const ValueKey('other-https'),
              title: '启用https播放',
              subtitle: '启用更安全',
              tallHeight: SettingsListTheme.httpsHeight,
              value: false,
              onChanged: (_) => soon(),
            ),
          ],
        ),
      ],
    );
  }
}

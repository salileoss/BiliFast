import 'package:flutter/material.dart';

import '../../shared/theme.dart';
import '../../video/player_prefs.dart';
import '../settings_page.dart';
import 'playback_settings_page.dart';

/// 播放设置 → 清晰度设置 (283): 优先播放HDR清晰度, its row closer under the bar than the other pages' first rows.
class QualitySettingsPage extends StatefulWidget {
  const QualitySettingsPage({super.key, this.prefs});

  /// [PlayerPrefs.shared] unless a test passes its own.
  final PlayerPrefs? prefs;

  @override
  State<QualitySettingsPage> createState() => _QualitySettingsPageState();
}

class _QualitySettingsPageState extends State<QualitySettingsPage> {
  PlayerPrefs get _prefs => widget.prefs ?? PlayerPrefs.shared;

  @override
  Widget build(BuildContext context) => SettingsScaffold(
    title: '清晰度设置',
    children: [
      SettingsSection(
        look: const SettingsSectionLook(top: SettingsListTheme.qualityTop, topRule: false),
        children: [
          SettingsSwitchRow(
            key: const ValueKey('quality-prefer-hdr'),
            title: '优先播放HDR清晰度',
            subtitle: '大会员且设备支持时优先选中',
            value: _prefs.preferHdr,
            onChanged: (on) {
              setState(() => _prefs.preferHdr = on);
              logPlaybackSetting('preferHdr', on);
            },
          ),
        ],
      ),
    ],
  );
}

import 'package:flutter/material.dart';

import '../../video/player_prefs.dart';
import '../settings_page.dart';
import 'playback_settings_page.dart';

/// 播放设置 → 弹幕/字幕设置 (282). 记忆弹幕开关状态 is ours; 弹幕快捷选择功能 and both 字幕 rows are drawn as 282 shows
/// them and toast.
class DanmakuSubtitleSettingsPage extends StatefulWidget {
  const DanmakuSubtitleSettingsPage({super.key, this.prefs});

  /// [PlayerPrefs.shared] unless a test passes its own.
  final PlayerPrefs? prefs;

  @override
  State<DanmakuSubtitleSettingsPage> createState() => _DanmakuSubtitleSettingsPageState();
}

class _DanmakuSubtitleSettingsPageState extends State<DanmakuSubtitleSettingsPage> {
  PlayerPrefs get _prefs => widget.prefs ?? PlayerPrefs.shared;

  @override
  Widget build(BuildContext context) {
    void soon(bool _) => showNotBuilt(context);
    return SettingsScaffold(
      title: '弹幕/字幕设置',
      children: [
        SettingsSection(
          look: SettingsSectionLook.labelled,
          label: '弹幕设置',
          children: [
            SettingsSwitchRow(
              key: const ValueKey('danmaku-remember'),
              title: '记忆弹幕开关状态',
              subtitle: '弹幕开关状态将同步至此设备所有视频',
              value: _prefs.rememberDanmaku,
              onChanged: (on) {
                setState(() => _prefs.rememberDanmaku = on);
                logPlaybackSetting('rememberDanmaku', on);
              },
            ),
            SettingsSwitchRow(
              key: const ValueKey('danmaku-quick-select'),
              title: '弹幕快捷选择功能',
              subtitle: '点击弹幕可进行点赞、复制等操作',
              value: true,
              onChanged: soon,
            ),
          ],
        ),
        SettingsSection(
          look: SettingsSectionLook.labelled,
          label: '字幕设置',
          children: [
            SettingsSwitchRow(
              key: const ValueKey('subtitle-feedback'),
              title: '字幕反馈模式',
              subtitle: '开启可点击字幕进行反馈',
              value: false,
              onChanged: soon,
            ),
            SettingsSwitchRow(
              key: const ValueKey('subtitle-drag'),
              title: '字幕拖拽',
              subtitle: '开启可进行字幕拖拽',
              value: false,
              onChanged: soon,
            ),
          ],
        ),
      ],
    );
  }
}

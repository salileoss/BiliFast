import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:flutter/widgets.dart';

import '../app/interface_prefs.dart';
import '../shared/toast.dart';
import 'settings_page.dart';

/// 设置 → 界面设置: BiliFast's own looks, the ones the official app doesn't have. With no official screen to follow,
/// it is drawn as 深色设置 (249).
class InterfaceSettingsPage extends StatelessWidget {
  const InterfaceSettingsPage({super.key, required this.prefs});

  final InterfacePrefs prefs;

  /// A failed save puts the old value back (the prefs log it), and the user is told.
  Future<void> _setGlassBar(BuildContext context, bool on) async {
    Logger.shared.info(LogCategory.ui, 'settings interface', {'key': 'glassBar', 'value': '$on'});
    try {
      await prefs.setGlassBar(on);
    } catch (_) {
      if (context.mounted) showToast(context, '设置失败，请稍后重试');
    }
  }

  @override
  Widget build(BuildContext context) => SettingsScaffold(
    title: '界面设置',
    children: [
      ListenableBuilder(
        listenable: prefs,
        builder: (context, _) => SettingsSection(
          footer: 'BiliFast 独有',
          children: [
            SettingsSwitchRow(
              key: const ValueKey('interface-glass-bar'),
              title: '液态玻璃底栏',
              subtitle: '开启后替换装扮底栏',
              value: prefs.glassBar,
              onChanged: (on) => unawaited(_setGlassBar(context, on)),
            ),
          ],
        ),
      ),
    ],
  );
}

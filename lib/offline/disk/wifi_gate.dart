import 'package:flutter/foundation.dart';

import '../../settings/autoplay_policy.dart';
import '../offline_prefs.dart';

/// 仅Wi-Fi下自动缓存 as [DiskOfflineLibrary] reads it for the parts 收藏后自动缓存 queued: the setting and the phone's
/// network, listeners hearing either change.
abstract interface class OfflineWifiGate implements Listenable {
  /// The app's: [OfflinePrefs.autoCacheWifiOnly] against [AutoplayPolicy]'s reading.
  factory OfflineWifiGate.settings({required OfflinePrefs prefs, required AutoplayPolicy network}) = _SettingsGate;

  /// Never holds anything: tests, and libraries made without the app's settings.
  static const OfflineWifiGate open = _OpenGate();

  /// 仅Wi-Fi下自动缓存 is on.
  bool get wifiOnly;

  /// The phone's last reading was Wi-Fi. None yet, no network or a failed read may be mobile data next.
  bool get onWifi;
}

final class _SettingsGate implements OfflineWifiGate {
  _SettingsGate({required this.prefs, required this.network}) : _changes = Listenable.merge([prefs, network]);

  final OfflinePrefs prefs;
  final AutoplayPolicy network;
  final Listenable _changes;

  @override
  bool get wifiOnly => prefs.autoCacheWifiOnly;

  @override
  bool get onWifi => network.onWifi;

  @override
  void addListener(VoidCallback listener) => _changes.addListener(listener);

  @override
  void removeListener(VoidCallback listener) => _changes.removeListener(listener);
}

final class _OpenGate implements OfflineWifiGate {
  const _OpenGate();

  @override
  bool get wifiOnly => false;

  @override
  bool get onWifi => true;

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}

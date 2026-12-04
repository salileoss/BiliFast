import 'dart:async';
import 'dart:io' show Platform;

import 'package:bili_core/devlog.dart';
import 'package:flutter/widgets.dart';

import '../device/ios/device_api.g.dart';
import '../device/network_monitor.dart';
import '../video/player_prefs.dart';

/// Whether a video may start by itself (自动播放设置, 172): the user's choices in [PlayerPrefs] against the network
/// the phone is on. The network is asked at launch, on every path change and as the app comes back, and kept, so a
/// list settling a scroll asks synchronously; listeners hear each new reading.
class AutoplayPolicy extends ChangeNotifier with WidgetsBindingObserver {
  AutoplayPolicy({required this._prefs, required Future<bool?> Function() onCellular, Logger? logger})
    : _ask = onCellular,
      _logger = logger ?? Logger.shared;

  /// The phone's network, from NetworkMonitor.swift; the PC is always on Wi-Fi.
  factory AutoplayPolicy.platform({NetworkMonitor? monitor}) {
    if (!Platform.isIOS) return AutoplayPolicy.fixed();
    final host = DeviceHostApi();
    final policy = AutoplayPolicy(
      prefs: () => PlayerPrefs.shared,
      // No network says nothing about the next one, which may be mobile data.
      onCellular: () async => switch (await host.network()) {
        NativeNetwork.cellular => true,
        NativeNetwork.wifi => false,
        NativeNetwork.none => null,
      },
    );
    policy._watch((monitor ?? NetworkMonitor.platform()).changes);
    return policy;
  }

  /// A network that never changes: Wi-Fi unless [onCellular]. Tests and the PC; reads [PlayerPrefs.shared].
  factory AutoplayPolicy.fixed({bool onCellular = false}) =>
      AutoplayPolicy(prefs: () => PlayerPrefs.shared, onCellular: () async => onCellular).._onCellular = onCellular;

  /// What the app reads; main puts the platform's here at launch.
  static AutoplayPolicy shared = AutoplayPolicy.fixed();

  final PlayerPrefs Function() _prefs;
  final Future<bool?> Function() _ask;
  final Logger _logger;
  StreamSubscription<bool>? _changes;
  bool? _onCellular;

  /// On mobile data as last asked; null until the first answer, with no network, and after a failed ask.
  bool? get onCellular => _onCellular;

  /// On Wi-Fi as last asked: anything else may be mobile data. 收藏后自动缓存 and its downloads read this too.
  bool get onWifi => _onCellular == false;

  /// 详情页直接播放 and 流量网络下自动播放: a video page opened plays at once.
  bool get detail {
    final prefs = _prefs();
    return prefs.detailAutoplay && _networkAllows(prefs);
  }

  /// 首页自动播放: 推荐's big card plays when it settles on screen.
  bool get home => _allows(_prefs().homeAutoplay);

  /// 动态视频是否自动播放: 动态's video cards, and every other list's, play when they settle on screen.
  bool get list => _allows(_prefs().listAutoplay);

  bool _allows(AutoplayChoice choice) {
    final prefs = _prefs();
    return switch (choice) {
      AutoplayChoice.off => false,
      AutoplayChoice.wifiOnly => onWifi,
      AutoplayChoice.always => _networkAllows(prefs),
    };
  }

  /// An unknown network may be mobile data.
  bool _networkAllows(PlayerPrefs prefs) => prefs.cellularAutoplay || onWifi;

  /// Asks the network again. A failed ask is unknown: the last answer may no longer hold.
  Future<void> refresh() async {
    final bool? cellular;
    try {
      cellular = await _ask();
    } catch (error) {
      _logger.warn(LogCategory.app, 'autoplay network unknown', {'error': '${error.runtimeType}'});
      _take(null);
      return;
    }
    if (cellular == _onCellular) return;
    _logger.info(LogCategory.app, 'autoplay network', {'cellular': cellular ?? 'unknown'});
    _take(cellular);
  }

  void _take(bool? cellular) {
    if (cellular == _onCellular) return;
    _onCellular = cellular;
    notifyListeners();
  }

  void _watch(Stream<bool> changes) {
    WidgetsBinding.instance.addObserver(this);
    _changes = changes.listen((_) => unawaited(refresh()));
    unawaited(refresh());
  }

  /// From inactive, the first state on the way back, so the answer is in before most lists settle.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.resumed) unawaited(refresh());
  }

  @visibleForTesting
  set onCellularForTest(bool? value) => _take(value);

  @override
  void dispose() {
    if (_changes case final changes?) {
      unawaited(changes.cancel());
      WidgetsBinding.instance.removeObserver(this);
    }
    super.dispose();
  }
}

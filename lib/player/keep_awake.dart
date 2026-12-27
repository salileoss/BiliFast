import 'dart:async';
import 'dart:io';

import 'package:bili_core/devlog.dart';

import 'ios/player_api.g.dart';

/// Keeps the screen on while anything holds it: a page's or a room's player that means to play, the speed test.
/// iOS has one flag for the whole app (`isIdleTimerDisabled`), so the holds are counted here: one holder letting go
/// never turns the screen's sleep back on under another.
final class KeepAwake {
  KeepAwake(this._send, {Logger? logger}) : _logger = logger ?? Logger.shared;

  factory KeepAwake.platform() => KeepAwake(Platform.isIOS ? PlayerHostApi().setKeepAwake : (_) async {});

  static KeepAwake shared = KeepAwake.platform();

  final Future<void> Function(bool on) _send;
  final Logger _logger;
  final Set<Object> _holders = {};

  /// What iOS was last told; null after a send failed, so the next hold sends again. iOS starts with sleep on.
  bool? _sent = false;

  bool get on => _holders.isNotEmpty;

  /// Adds or drops [holder]'s hold; the flag is sent only when [on] differs from what iOS was last told.
  void hold(Object holder, bool wanted) {
    wanted ? _holders.add(holder) : _holders.remove(holder);
    final now = on;
    if (now == _sent) return;
    _sent = now;
    unawaited(
      Future.sync(() => _send(now)).catchError((Object error) {
        _sent = null;
        _logger.warn(LogCategory.player, 'keep awake failed', {'on': now, 'error': '$error'});
      }),
    );
  }
}

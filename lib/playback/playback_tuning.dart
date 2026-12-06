import 'dart:io' show Platform;

import 'package:bili_core/devlog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'playback_controller.dart';

/// What the phone's measuring runs vary in a switch across the cap, and whether the controller traces its decisions.
/// The UI test launches the app with these in its environment; without them, the defaults are the app's own. On iOS
/// Dart's `Platform.environment` is empty, so [load] asks Swift for them.
@immutable
final class PlaybackTuning {
  const PlaybackTuning({
    this.trace = false,
    this.hold = true,
    this.fileStepLeadSeconds = PlaybackController.fileStepLeadSeconds,
    this.playlistsStepLeadSeconds = PlaybackController.playlistsStepLeadSeconds,
    this.stepReadySeconds = PlaybackController.stepReadySeconds,
  });

  /// `BILIFAST_TRACE=1`: one `trace decision` line per decision around rates and steps.
  final bool trace;

  /// `BILIFAST_HOLD`, `1` or `0`: a pick up across the cap with its step ready keeps the rate playing until the
  /// hand-over; without it, 2.0 goes in place at once.
  final bool hold;

  /// `BILIFAST_STEP_LEAD_FILE`, wall seconds.
  final double fileStepLeadSeconds;

  /// `BILIFAST_STEP_LEAD_PLAYLIST`, wall seconds.
  final double playlistsStepLeadSeconds;

  /// `BILIFAST_STEP_READY`, wall seconds.
  final double stepReadySeconds;

  /// Names this reads; a value it can't take keeps the default.
  static const traceName = 'BILIFAST_TRACE';
  static const holdName = 'BILIFAST_HOLD';
  static const fileLeadName = 'BILIFAST_STEP_LEAD_FILE';
  static const playlistLeadName = 'BILIFAST_STEP_LEAD_PLAYLIST';
  static const readyName = 'BILIFAST_STEP_READY';

  /// AppDelegate's channel: `env` answers the launch's `BILIFAST_*` variables.
  static const launchChannel = MethodChannel('bilifast/launch');

  factory PlaybackTuning.fromEnvironment([Map<String, String>? environment]) {
    final values = environment ?? Platform.environment;
    const defaults = PlaybackTuning();
    double seconds(String name, double fallback) {
      final value = double.tryParse(values[name]?.trim() ?? '');
      return value != null && value.isFinite && value >= 0 ? value : fallback;
    }

    return PlaybackTuning(
      trace: values[traceName]?.trim() == '1',
      hold: switch (values[holdName]?.trim()) {
        '0' => false,
        _ => true,
      },
      fileStepLeadSeconds: seconds(fileLeadName, defaults.fileStepLeadSeconds),
      playlistsStepLeadSeconds: seconds(playlistLeadName, defaults.playlistsStepLeadSeconds),
      stepReadySeconds: seconds(readyName, defaults.stepReadySeconds),
    );
  }

  static PlaybackTuning? _launch;

  /// The launch's own, as [load] read it; before that (tests, a player made before [load]) the process environment's.
  static PlaybackTuning get launch => _launch ??= PlaybackTuning.fromEnvironment()..logVariants(Logger.shared);

  /// Reads the launch's variables once, before the first controller, and logs them: on iOS from [channel], elsewhere
  /// from the process environment. A channel that fails leaves the defaults. [isIOS] is for tests.
  static Future<PlaybackTuning> load({bool? isIOS, MethodChannel channel = launchChannel, Logger? logger}) async {
    final log = logger ?? Logger.shared;
    var values = const <String, String>{};
    if (isIOS ?? Platform.isIOS) {
      try {
        values = await channel.invokeMapMethod<String, String>('env') ?? const {};
      } catch (error) {
        log.warn(LogCategory.player, 'launch variables unread', {
          'error': error is PlatformException ? error.code : '${error.runtimeType}',
        });
      }
    } else {
      values = Platform.environment;
    }
    return _launch = PlaybackTuning.fromEnvironment(values)..logVariants(log);
  }

  bool get _isDefault => this == const PlaybackTuning();

  /// One `trace variants` line, only when the trace is on or a variant differs from the app's own: a normal launch
  /// logs nothing.
  void logVariants(Logger logger) {
    if (_isDefault) return;
    logger.info(LogCategory.player, 'trace variants', {
      'trace': trace,
      'hold': hold ? 1 : 0,
      'leadFile': fileStepLeadSeconds,
      'leadPlaylist': playlistsStepLeadSeconds,
      'ready': stepReadySeconds,
    });
  }

  @override
  bool operator ==(Object other) =>
      other is PlaybackTuning &&
      other.trace == trace &&
      other.hold == hold &&
      other.fileStepLeadSeconds == fileStepLeadSeconds &&
      other.playlistsStepLeadSeconds == playlistsStepLeadSeconds &&
      other.stepReadySeconds == stepReadySeconds;

  @override
  int get hashCode => Object.hash(trace, hold, fileStepLeadSeconds, playlistsStepLeadSeconds, stepReadySeconds);
}

// Regenerate after any change, from the repo root:
//   fvm dart run pigeon --input pigeons/device_api.dart
// and commit both outputs (lib/device/ios/device_api.g.dart, ios/Runner/DeviceApi.g.swift).
import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/device/ios/device_api.g.dart',
    swiftOut: 'ios/Runner/DeviceApi.g.swift',
    swiftOptions: SwiftOptions(errorClassName: 'DeviceApiError'),
  ),
)
enum NativeOrientationMask { portrait, landscape, landscapeLeft, landscapeRight }

enum NativeDeviceOrientation { portrait, portraitUpsideDown, landscapeLeft, landscapeRight, faceUp, faceDown, unknown }

enum NativeInterfaceOrientation { portrait, landscapeLeft, landscapeRight, unknown }

enum NativeNetwork { wifi, cellular, none }

enum NativeInterfaceStyle { system, light, dark }

/// What Dart asks of the device (DeviceChannel.swift, DeviceControls.swift): rotation, brightness and volume for full
/// screen, the status bar's feed, the network, reminders, the app icon, photo access and the interface style. The
/// rules about when to rotate live in Dart (lib/device/orientation.dart); the host only applies masks and reports.
@HostApi()
abstract class DeviceHostApi {
  /// UIKit's idiom, the app's one answer to iPhone or iPad; asked once at launch.
  bool isPad();

  /// Starts or stops device orientation events (UIDevice notifications) to [DeviceEventApi.onDeviceOrientation].
  void setOrientationEvents(bool enabled);

  NativeDeviceOrientation deviceOrientation();

  NativeInterfaceOrientation interfaceOrientation();

  /// Makes [mask] the app delegate's supported orientations and asks the scene to rotate to it. iOS answers only
  /// when it refuses, through [DeviceEventApi.onOrientationRefused] with this [request].
  void requestOrientations(int request, NativeOrientationMask mask);

  double brightness();

  void setBrightness(double value);

  double volume();

  /// Through the hidden MPVolumeView's slider; does nothing while that view is detached, and throws
  /// `no-volume-slider` when it is attached but has no slider.
  void setVolume(double value);

  /// The hidden MPVolumeView, there only in full screen, which also keeps the system volume HUD away.
  void attachVolumeView();

  void detachVolumeView();

  /// While on, the video page's turns are drawn by Flutter (TurnTakeover.swift): rotations are requested with UIView
  /// animations off, so the scene turns the window at once, Flutter gets the turned size at once under a still
  /// picture until [turnDrawn], and each turn is reported through [DeviceEventApi.onTurn].
  void setTurnTakeover(bool enabled);

  /// Flutter has drawn the first frame of taken-over [turn]; the still picture covering the screen can go.
  void turnDrawn(int turn);

  /// Starts or stops battery and network reports to [DeviceEventApi.onStatus] for the status bar landscape full screen
  /// draws (04); one report comes at once on start. iOS's battery monitoring is on only while they are.
  void setStatusEvents(bool enabled);

  /// The network the phone is on now (NetworkMonitor.swift's path), for 自动播放设置's Wi-Fi rules.
  NativeNetwork network();

  /// UIDevice's identifierForVendor, which the official app's watch reports carry; null while iOS has none yet
  /// (before the first unlock after a restart).
  String? idfv();

  /// A sideloaded install's 到期提醒: asks iOS for alert and sound permission (UNUserNotificationCenter); true when
  /// granted. Asked only after the user said 好 in the app's own alert.
  @async
  bool requestReminderPermission();

  /// Replaces the one pending signature reminder with one delivered at [epochMs] (milliseconds since the epoch).
  @async
  void scheduleReminder(int epochMs, String title, String body);

  void cancelReminder();

  /// The alternate icon the home screen shows (an icon set named in ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES),
  /// or null for the primary one.
  String? alternateIconName();

  /// Sets the home screen's icon; null goes back to the primary one. iOS shows its own alert after a change. Throws
  /// when iOS refuses (no alternate icons on this device, or an unknown name).
  @async
  void setAlternateIconName(String? name);

  /// Asks iOS for the whole photo library (PHPhotoLibrary's read-write), as the official app holds for its own
  /// picture grid (220). iOS's picker needs no access, so the answer changes nothing; iOS asks only once.
  @async
  void requestPhotoAccess();

  /// The app's windows drawn light or dark (深色模式), or as iOS is set: iOS's own sheets, alerts, pickers and the
  /// keyboard follow it.
  void setInterfaceStyle(NativeInterfaceStyle style);
}

@FlutterApi()
abstract class DeviceEventApi {
  void onDeviceOrientation(NativeDeviceOrientation orientation);

  void onOrientationRefused(int request, String error);

  /// A hardware button changed the volume while the volume view hides the system HUD.
  void onHardwareVolume(double volume);

  /// Taken-over [turn] (counted from 1 per launch) began: [angle] is the rotation in radians the scene would have
  /// animated (its coordinator's target transform), [seconds] how long it would have taken.
  void onTurn(int turn, double angle, double seconds);

  /// A line for the phone's log from the native side of a turn (docs/reference/turn-log.md); [fields] hold strings,
  /// ints, doubles and bools only.
  void onTurnLog(String kind, Map<String, Object?> fields);

  /// The phone's network path changed and is up (NWPathMonitor), or its kind alone changed (the first path among
  /// them). [interfaceChanged] when its interfaces or gateways differ from the last path that was up, so the engine's
  /// speed measurements no longer hold.
  void onNetworkChanged(bool interfaceChanged);

  /// The battery's level (0 to 1, or -1 when iOS can't tell), whether it is charging or full on power, and the network
  /// the phone is on, after [DeviceHostApi.setStatusEvents] and whenever one of them changes.
  void onStatus(double battery, bool charging, NativeNetwork network);

  /// iOS's own memory warning (UIApplication.didReceiveMemoryWarningNotification), unlike Flutter's low-memory notice,
  /// which also comes on every trip to the background. [footprintMB] is the process's phys_footprint, or -1.
  void onMemoryWarning(int footprintMB);
}

import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/account/login_gate.dart';
import 'package:bilifast/account/account_vault.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/app/appearance.dart';
import 'package:bilifast/devtools/log_files.dart';
import 'package:bilifast/home/recent_store.dart';
import 'package:bilifast/notify/notify_host.dart';
import 'package:bilifast/playback/codec_memory.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/playback/shared_engine.dart';
import 'package:bilifast/settings/app_icon.dart';
import 'package:bilifast/shared/image_disk_cache.dart';
import 'package:bilifast/video/fake_page_api.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../playback/fakes.dart';

/// The account half 设置 reads, without a keychain or a network: the state is set by the test, and [logout] records
/// the call and ends logged out, as the real one does.
class FakeEnvironment extends ChangeNotifier implements AppEnvironment {
  FakeEnvironment(this._account);

  Account _account;
  int logouts = 0;
  int refreshes = 0;

  @override
  bool accountCheckFailed = false;

  /// Thrown by the next [logout].
  Object? logoutError;

  @override
  Account get account => _account;

  @override
  ValueListenable<int> get logins => _logins;
  final _logins = ValueNotifier<int>(0);

  @override
  ValueListenable<int> get sessions => _sessions;
  final _sessions = ValueNotifier<int>(0);
  @override
  int get sessionGeneration => _sessions.value;
  @override
  bool get hasAccountVault => false;
  @override
  bool get accountTransitioning => false;
  @override
  bool get accountCommitting => false;
  @override
  int? get activeAccountMid => null;
  @override
  Future<void> Function()? beforeAccountChange;
  @override
  VoidCallback? accountChangeAborted;

  set account(Account value) {
    _account = value;
    notifyListeners();
  }

  @override
  String get accountLabel => switch (_account) {
    LoggedIn(:final name) => name,
    LoggedOut() => '未登录',
    LoginExpired() => '登录已失效',
    AccountUnknown() => accountCheckFailed ? '账号确认失败' : '正在确认账号…',
  };

  @override
  Future<bool> refreshAccount() async {
    refreshes += 1;
    return false;
  }

  @override
  bool logoutIncomplete = false;

  @override
  bool loginUnreadable = false;

  @override
  bool loginSaved = true;

  @override
  List<SavedAccount> get savedAccounts => const [];

  /// As the real one: every step runs and the account ends logged out, then a keychain that kept the login throws.
  @override
  Future<void> logout() async {
    logouts += 1;
    logoutIncomplete = false;
    final error = logoutError;
    account = const LoggedOut();
    if (error != null) {
      logoutError = null;
      logoutIncomplete = true;
      notifyListeners();
      throw error;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeLoginGate implements LoginGate {
  int requests = 0;

  @override
  Future<bool> request(BuildContext context) async {
    requests += 1;
    return false;
  }
}

class FakeLogFiles implements LogFiles {
  int clears = 0;

  @override
  Future<void> clear() async => clears += 1;

  @override
  Future<String?> export() async => null;
}

/// Pictures kept on the phone, without a folder: [size] bytes until [clear] empties them, or throws [clearError].
class FakeImageDiskCache extends ImageDiskCache {
  FakeImageDiskCache(this.size) : super(folder: 'unused');

  int size;
  int clears = 0;
  Object? clearError;

  @override
  Future<int> sizeBytes() async => size;

  @override
  Future<void> clear() async {
    clears += 1;
    if (clearError case final error?) throw error;
    size = 0;
  }
}

/// The home screen icon, without a home screen: [chosen] records every [choose]; a [currentGate] holds [current]'s
/// answer and a [chooseGate] its change until the test completes them, and a [refusal] is thrown instead of changing.
class FakeAppIconHost implements AppIconHost {
  FakeAppIconHost([this.choice = AppIconChoice.standard]);

  AppIconChoice choice;
  final chosen = <AppIconChoice>[];
  Completer<void>? currentGate;
  Completer<void>? chooseGate;
  Object? refusal;

  /// What [iconSet] answers when set, as iOS would name a set no choice offers.
  String? rawIconSet;

  @override
  Future<AppIconChoice> current() async {
    await currentGate?.future;
    return choice;
  }

  @override
  Future<String?> iconSet() async {
    await currentGate?.future;
    return rawIconSet ?? choice.iconSet;
  }

  @override
  Future<void> choose(AppIconChoice choice) async {
    chosen.add(choice);
    await chooseGate?.future;
    if (refusal case final refusal?) throw refusal;
    this.choice = choice;
  }
}

/// 设置's world: the app's players, with no page open, on the [shared] engine (the fake [engine], running unless a
/// [startGate] holds its start until the test completes it) and the codec [memory]; an empty 最近打开 and the fakes
/// above.
class SettingsWorld {
  SettingsWorld._(this.services, this.environment, this.gate, this.logFiles, this.engine, this.shared, this.memory);

  static Future<SettingsWorld> create({
    Account account = const LoggedOut(),
    Completer<void>? startGate,
    ImageDiskCache? imageCache,
    AppIconHost? appIcons,
    NotifyHost? notify,
    AppearanceModel? appearance,
  }) async {
    final environment = FakeEnvironment(account);
    final gate = FakeLoginGate();
    final logFiles = FakeLogFiles();
    final engine = FakeEngine();
    final memory = CodecMemory();
    final logger = Logger(session: 'test');
    final shared = SharedEngine(() async {
      await startGate?.future;
      return engine;
    }, logger: logger);
    final playback = AppPlayback(
      () => Completer<PlaybackController>().future,
      engine: shared,
      codecMemory: memory,
      logger: logger,
    );
    if (startGate == null) await shared.current();
    final services = AppServices(
      environment: environment,
      playback: playback,
      recents: await RecentStore.load(null),
      pageApi: FakePageApi(),
      loginGate: gate,
      imageCache: imageCache,
      logFiles: logFiles,
      appIcons: appIcons,
      notify: notify,
      appearance: appearance,
    );
    return SettingsWorld._(services, environment, gate, logFiles, engine, shared, memory);
  }

  final AppServices services;
  final FakeEnvironment environment;
  final FakeLoginGate gate;
  final FakeLogFiles logFiles;
  final FakeEngine engine;
  final SharedEngine shared;
  final CodecMemory memory;

  void dispose() => services.playback.dispose();
}

const sampleRecent = RecentVideo(bvid: 'BV1GJ411x7h7', cid: 1, title: '一个视频', part: '', page: 1, pageCount: 1);

/// The phone's notifications without a phone: [kinds] answers [stored] (the first [kindsFailures] reads throw),
/// [setKinds] records each save in [saved] (or throws [saveError], keeping [stored]), and [requestPermission] counts in
/// [requests] and moves [allowed] to [answer]'s outcome. [available] as on the phone.
class FakeNotifyHost implements NotifyHost {
  FakeNotifyHost({this.stored = NotifyKinds.none, this.allowed = NotifyPermission.notDetermined, this.answer = true});

  NotifyKinds stored;
  NotifyPermission allowed;

  /// What the user picks in iOS's prompt.
  bool answer;
  final saved = <NotifyKinds>[];
  int requests = 0;
  int permissionReads = 0;
  int kindsReads = 0;
  int kindsFailures = 0;
  Object? saveError;

  @override
  bool available = true;

  @override
  Future<NotifyKinds> kinds() async {
    kindsReads += 1;
    if (kindsFailures > 0) {
      kindsFailures -= 1;
      throw StateError('kinds unreadable');
    }
    return stored;
  }

  @override
  Future<void> setKinds(NotifyKinds kinds) async {
    if (saveError case final error?) throw error;
    saved.add(kinds);
    stored = kinds;
  }

  @override
  Future<NotifyPermission> permission() async {
    permissionReads += 1;
    return allowed;
  }

  @override
  Future<bool> requestPermission() async {
    requests += 1;
    if (allowed == NotifyPermission.notDetermined) {
      allowed = answer ? NotifyPermission.allowed : NotifyPermission.denied;
    }
    return allowed == NotifyPermission.allowed;
  }

  /// iOS's Background App Refresh for the app.
  bool backgroundRefresh = true;

  @override
  Future<bool> backgroundRefreshAllowed() async => backgroundRefresh;

  @override
  Future<NotifyRoute?> takeLaunchRoute() async => null;

  @override
  Future<List<NotifyTrip>> takeTrips() async => const [];

  @override
  set onTap(void Function(NotifyRoute route)? callback) {}
}

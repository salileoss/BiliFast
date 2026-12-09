import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, FileSystemEntity, Platform;

import 'package:bili_core/api.dart' show ClientSponsorApi;
import 'package:bili_core/devlog.dart';
import 'package:flutter/cupertino.dart' show CupertinoThemeData;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException, SystemUiOverlayStyle;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path_provider/path_provider.dart';

import 'account/app_auth.dart';
import 'account/dpapi_keychain_store.dart';
import 'account/keychain_store.dart';
import 'app/app_environment.dart';
import 'app/form_factor.dart';
import 'app/app_scope.dart';
import 'app/appearance.dart';
import 'app/interface_prefs.dart';
import 'app/phone_frame.dart';
import 'app/reduce_motion.dart';
import 'app/route_observer.dart';
import 'comments/emote_store.dart';
import 'danmaku/danmaku_settings_store.dart';
import 'device/ios/device_api.g.dart' show DeviceHostApi;
import 'device/launch_form_factor.dart';
import 'device/orientation.dart';
import 'device/player_device.dart';
import 'devtools/crash_log.dart';
import 'devtools/developer_page.dart';
import 'devtools/log_files.dart';
import 'devtools/log_forwarder.dart';
import 'dynamic/fake_dynamic_api.dart';
import 'dynamic/follow_tab/follow_badge.dart';
import 'favourites/fake_favourites_api.dart';
import 'home/feed_preferences.dart';
import 'home/main_shell.dart';
import 'home/recent_store.dart';
import 'me/fake_me_api.dart';
import 'me/me_profile_store.dart';
import 'message/message_prefs.dart';
import 'notify/ios/ios_notify_host.dart';
import 'notify/notify_host.dart';
import 'notify/notify_taps.dart';
import 'offline/auto/fav_auto_cache.dart';
import 'offline/auto/fav_auto_cache_store.dart';
import 'offline/disk/wifi_gate.dart';
import 'offline/fake_offline_library.dart';
import 'offline/ios/ios_offline_host.dart';
import 'offline/offline_host.dart';
import 'offline/offline_library.dart';
import 'offline/offline_prefs.dart';
import 'playback/codec_memory.dart';
import 'playback/playback_setup.dart';
import 'playback/playback_tuning.dart';
import 'playback/shared_engine.dart';
import 'search/fake_search_api.dart';
import 'skin/fake_skin_api.dart';
import 'search/search_history_store.dart';
import 'settings/autoplay_policy.dart';
import 'space/fake_space_api.dart';
import 'shared/image_disk_cache.dart';
import 'shared/theme.dart';
import 'sideload/fake_sideload.dart';
import 'settings/icon_notice.dart';
import 'settings/ios_app_icon_host.dart';
import 'sideload/ios_sideload.dart';
import 'sideload/sideload_model.dart';
import 'video/fake_page_api.dart';
import 'video/history_outbox.dart';
import 'video/player_prefs.dart';
import 'watch_later/fake_watch_later_api.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  CrashLog.install();
  final formFactor = await launchFormFactor(args);
  FormFactor.device = formFactor.kind;
  if (formFactor.kind.isPad) PhoneFrame.usePad();
  await resolveSupportFolder();
  // Read before this launch writes anything: an update finds the files earlier launches left.
  final iconNotice = Platform.isIOS
      ? await IconNotice.load(
          supportFilePath('icon_notice.json'),
          earlierInstall: await supportFolderUsed(supportFilePath('icon_notice.json')),
        )
      : IconNotice.memory(due: args.contains('--fake-icon-notice'));
  unawaited(removeOldFontFiles(supportFilePath));
  final logs = devToolsEnabled ? await LogForwarder.load(supportFilePath('log_server.json')) : null;
  final logFiles = LogFiles.platform();
  Logger.shared.info(LogCategory.app, 'launch', {
    'platform': Platform.operatingSystem,
    'os': Platform.operatingSystemVersion,
    'devTools': devToolsEnabled,
  });
  Logger.shared.info(LogCategory.app, 'form factor', formFactor.logFields);
  await PlaybackTuning.load();
  if (Platform.isIOS) {
    Logger.shared.info(LogCategory.ui, 'system font fallback', {'pingFang': BiliFonts.settleSystemFallback()});
  }
  final AppEnvironment environment;
  final RecentStore recents;
  final FeedPreferences feedPreferences;
  final SearchHistoryStore searchHistory;
  final DanmakuSettingsStore danmakuSettings;
  final CodecMemory codecMemory;
  final MeProfileStore meProfile;
  final MessagePrefs messagePrefs;
  final OfflinePrefs offlinePrefs;
  final FavAutoCacheStore favAutoCacheStore;
  final AppearanceModel appearance;
  final InterfacePrefs interfacePrefs;
  final FollowBaselines followBaselines;
  final HistoryOutbox historyOutbox;
  try {
    environment = await (Platform.isWindows
        ? loadWindowsEnvironment(realAccount: args.contains('--real-account') && !args.contains('--fake-account'))
        : AppEnvironment.load(legacyAuthDeclined: await readLegacyAuthDeclined(appDevicePath())));
    recents = await RecentStore.load(supportFilePath('recents.json'));
    feedPreferences = await FeedPreferences.load(
      args.contains('--fake-account') ? null : supportFilePath('feed_preferences.json'),
    );
    PlayerPrefs.shared = await PlayerPrefs.load(supportFilePath('player_prefs.json'));
    searchHistory = await SearchHistoryStore.load(supportFilePath('search_history.json'));
    danmakuSettings = await DanmakuSettingsStore.load(supportFilePath('danmaku_settings.json'));
    RecentEmotes.shared = await RecentEmotes.load(supportFilePath('emotes_recent.json'));
    codecMemory = await CodecMemory.load(codecMemoryPath());
    meProfile = await MeProfileStore.load(supportFilePath('me.json'));
    messagePrefs = await MessagePrefs.load(supportFilePath('message_prefs.json'));
    offlinePrefs = await OfflinePrefs.load(supportFilePath('offline_prefs.json'));
    interfacePrefs = await InterfacePrefs.load(supportFilePath('interface_prefs.json'));
    favAutoCacheStore = await FavAutoCacheStore.load(supportFilePath('fav_auto_cache.json'));
    appearance = await AppearanceModel.load(
      supportFilePath('appearance.json'),
      native: Platform.isIOS
          ? (style) => unawaited(
              DeviceHostApi().setInterfaceStyle(style).catchError((Object error) {
                Logger.shared.warn(LogCategory.app, 'interface style not set', {
                  'error': error is PlatformException ? error.code : '${error.runtimeType}',
                });
              }),
            )
          : null,
    );
    followBaselines = await FollowBaselines.load(supportFilePath('follow_badge.json'));
    historyOutbox = await HistoryOutbox.load(supportFilePath('history_outbox.json'));
  } catch (error, stack) {
    // Without this the launch screen would stay up with nothing to say why.
    CrashLog.report(error, stack, source: 'launch');
    runApp(LaunchFailedApp(error: '$error'));
    return;
  }
  AutoplayPolicy.shared = AutoplayPolicy.platform();
  // PC checks and the Mac's simulator (`--dart-define=FAKE_ACCOUNT=true`) only: the page's actions, 搜索, UP主空间,
  // 我的收藏, 稍后再看, 我的, 动态, 消息, 直播, 装扮 and 离线缓存 answer from memory, and the app token reads authorized,
  // so every button can be pressed with no account traffic.
  final fakeAccount =
      (!Platform.isIOS && args.contains('--fake-account')) || const bool.fromEnvironment('FAKE_ACCOUNT');
  if (fakeAccount) environment.useFakeAccount();
  unawaited(environment.refreshAccount());
  final engine = SharedEngine(startPlatformEngine);
  final playback = AppPlayback(
    () => startPlaybackController(environment.client, engine: engine, codecMemory: codecMemory),
    engine: engine,
    codecMemory: codecMemory,
    muted: args.contains('--mute') || const bool.fromEnvironment('MUTE'),
    onResumed: () => recheckUnknownAccount(environment),
  );
  final navigator = GlobalKey<NavigatorState>();
  // The official app token stays on the phone: the PC holds only the web login.
  final AppAuth appAuth = fakeAccount
      ? FakeAppAuth()
      : Platform.isWindows
      ? NoAppAuth()
      : TokenAppAuth(environment: environment, navigator: navigator);
  final device = PlayerDevice.platform();
  applyTurnTakeover(device.orientation, PlayerPrefs.shared);
  PhoneFrame.follow(device.orientation);
  await appAuth.start();
  ImageDiskCache? imageCache;
  try {
    final caches = await getApplicationCacheDirectory();
    imageCache = ImageDiskCache(folder: '${caches.path}${Platform.pathSeparator}images');
    ImageDiskCache.shared = imageCache;
    unawaited(imageCache.start());
  } catch (error, stack) {
    // Without the cache, pictures come from the network every time.
    CrashLog.report(error, stack, source: 'image cache');
  }
  final offlineFolder = supportFilePath('offline');
  final OfflineLibrary offline = fakeAccount
      ? FakeOfflineLibrary.demo()
      : offlineFolder == null
      ? FakeOfflineLibrary()
      : DiskOfflineLibrary(
          folder: offlineFolder,
          client: () => environment.client,
          accountMid: () => environment.activeAccountMid,
          accountGeneration: () => environment.sessionGeneration,
          engine: engine.lease,
          host: Platform.isIOS ? IosOfflineHost() : const NoOfflineHost(),
          codecMemory: codecMemory,
          wifiGate: OfflineWifiGate.settings(prefs: offlinePrefs, network: AutoplayPolicy.shared),
        );
  // The Mac's development installs carry a profile too, so they pass `--dart-define=DEV_INSTALL=true` to skip it.
  final SideloadModel sideload = Platform.isIOS && !const bool.fromEnvironment('DEV_INSTALL')
      ? iosSideloadModel(storePath: supportFilePath('sideload.json'))
      : args.contains('--fake-sideload')
      ? fakeSideloadModel()
      : SideloadModel.none();
  final services = AppServices(
    environment: environment,
    playback: playback,
    recents: recents,
    feedPreferences: feedPreferences,
    device: device,
    pageApi: fakeAccount ? FakePageApi.demo() : null,
    sponsorApi: ClientSponsorApi(httpTransportOrFallback(platformHttpTransport, Logger.shared)),
    searchApi: fakeAccount ? FakeSearchApi.demo() : null,
    spaceApi: fakeAccount ? FakeSpaceApi.demo() : null,
    favouritesApi: fakeAccount ? FakeFavouritesApi.demo() : null,
    watchLaterApi: fakeAccount ? FakeWatchLaterApi.demo() : null,
    meApi: fakeAccount ? FakeMeApi.demo() : null,
    dynamicApi: fakeAccount ? FakeDynamicApi.demo() : null,
    meProfile: meProfile,
    messagePrefs: messagePrefs,
    appearance: appearance,
    interfacePrefs: interfacePrefs,
    followBaselines: followBaselines,
    skinApi: fakeAccount ? FakeSkinApi.demo() : null,
    // The demo skin keeps a folder of its own, so a later run never starts from it.
    skinFolder: supportFilePath(fakeAccount ? 'skins_fake' : 'skins'),
    appAuth: appAuth,
    navigator: navigator,
    searchHistory: searchHistory,
    danmakuSettings: danmakuSettings,
    imageCache: imageCache,
    offline: offline,
    offlinePrefs: offlinePrefs,
    favAutoCacheStore: favAutoCacheStore,
    sideload: sideload,
    appIcons: Platform.isIOS ? IosAppIconHost() : null,
    iconNotice: iconNotice,
    notify: Platform.isIOS
        ? IosNotifyHost()
        : fakeAccount && args.contains('--fake-notify-tap')
        // A reply notification's tap, on a real video (one live open) with the demo thread.
        ? NoNotifyHost(
            launchRoute: const NotifyVideo(
              bvid: 'BV13as367Ebh',
              commentRoot: FakePageApi.demoFocusRoot,
              comment: FakePageApi.demoFocusReply,
            ),
          )
        : null,
    historyOutbox: historyOutbox,
    logFiles: logFiles,
    logs: logs,
  );
  // Only the cache read is awaited, so the first frame has the theme; the check runs on.
  await services.skin.start();
  final offlineStarted = offline.start();
  unawaited(offlineStarted);
  // The PC's real login is only for checking APIs, so there it reads no favourites; `--fake-account` reads the fake
  // account's favourites and folders, and only the view goes out, logged out as the page's own does.
  if (Platform.isIOS || fakeAccount) {
    FavAutoCache.shared = services.favAutoCache;
    services.favAutoCache.start(ready: offlineStarted);
  }
  unawaited(sideload.start());
  NotifyTaps(host: services.notify, navigator: services.navigator).start();
  if (args.contains('--glass') || const bool.fromEnvironment('GLASS_BAR')) interfacePrefs.forceGlassBar();
  appearance
    ..forced = args.contains('--dark') || const bool.fromEnvironment('DARK')
    ..attach();
  runApp(BiliFastApp(services: services, initialLink: _argument(args, '--play=')));
}

/// Every PC run goes through the guard (reads only, paced and capped per run). The real login is loaded and offered
/// only with [realAccount] (`--real-account`): the last fallback for checking APIs, never for everyday development
/// or tests. It is kept DPAPI-encrypted in the support folder, and 退出登录 ends the session on Bilibili's side too.
Future<AppEnvironment> loadWindowsEnvironment({bool realAccount = false}) {
  final loginFile = realAccount ? supportFilePath('login.bin') : null;
  return AppEnvironment.load(
    keychain: loginFile == null ? const NoKeychainStore() : DpapiKeychainStore(loginFile),
    guarded: true,
    serverLogout: true,
    pcLogin: loginFile != null,
  );
}

/// Read before the first account check so migration cannot outrun the existing authorization preference.
Future<bool> readLegacyAuthDeclined(String? path) async {
  if (path == null) return false;
  try {
    final json = jsonDecode(await File(path).readAsString());
    return json is Map<String, Object?> && json['authDeclined'] == true;
  } catch (_) {
    return false;
  }
}

/// The launch's account check fails without a network; coming back to the foreground asks again while the account
/// is still unknown.
void recheckUnknownAccount(AppEnvironment environment) {
  if (environment.account is AccountUnknown) unawaited(environment.refreshAccount());
}

/// 开发者's 旋转动画 as last chosen, from the first turn. Not awaited, so the first frame doesn't wait on the host;
/// the controller logs a host that fails.
void applyTurnTakeover(OrientationController orientation, PlayerPrefs prefs) =>
    unawaited(orientation.setTurnTakeover(prefs.turnTakeover));

/// 设置 → 字体 is gone, but earlier builds left its choice and an imported font's copy in the support folder. Best
/// effort, and the launch doesn't wait for it.
Future<void> removeOldFontFiles(String? Function(String name) path, {Logger? logger}) async {
  final log = logger ?? Logger.shared;
  Future<void> remove(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) await entity.delete(recursive: true);
    } catch (error) {
      log.warn(LogCategory.app, 'old font files not removed', {'error': '${error.runtimeType}'});
    }
  }

  for (final name in const ['font.json', 'font.json.tmp']) {
    if (path(name) case final file?) await remove(File(file));
  }
  if (path('fonts') case final folder?) await remove(Directory(folder));
}

/// Whether the folder holding [file] already has files in it.
Future<bool> supportFolderUsed(String? file) async {
  if (file == null) return false;
  try {
    final folder = File(file).parent;
    return await folder.exists() && await folder.list().any((entity) => entity is File);
  } catch (error) {
    Logger.shared.warn(LogCategory.app, 'support folder not listed', {'error': '${error.runtimeType}'});
    return false;
  }
}

/// What the app shows when it could not start.
class LaunchFailedApp extends StatelessWidget {
  const LaunchFailedApp({super.key, required this.error});

  final String error;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'BiliFast',
    debugShowCheckedModeBanner: false,
    locale: BiliFonts.locale,
    supportedLocales: const [BiliFonts.locale],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    theme: ThemeData(
      fontFamily: BiliFonts.family,
      fontFamilyFallback: BiliFonts.fallback,
      textTheme: BiliFonts.untracked,
    ),
    home: Scaffold(
      backgroundColor: BiliColors.pageGrey,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(BiliMetrics.gutter),
            child: Builder(
              builder: (context) {
                final title = TextStyle(
                  fontSize: BiliMetrics.titleText,
                  color: BiliColors.text,
                  fontWeight: FontWeight.w600,
                );
                const detail = TextStyle(fontSize: BiliMetrics.smallText, color: BiliColors.failure);
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'BiliFast 启动失败，请重启应用',
                      textAlign: TextAlign.center,
                      style: title,
                      strutStyle: BiliFonts.strutOf(context, title),
                    ),
                    const SizedBox(height: BiliMetrics.rowGap),
                    Text(
                      error,
                      key: const ValueKey('launch-error'),
                      textAlign: TextAlign.center,
                      style: detail,
                      strutStyle: BiliFonts.strutOf(context, detail),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    ),
  );
}

String? _argument(List<String> args, String prefix) =>
    args.where((arg) => arg.startsWith(prefix)).map((arg) => arg.substring(prefix.length)).firstOrNull;

/// Dark status bar icons under any page that asks for none: the engine keeps the last style it found, so a light
/// page's stayed on over the next (设置 over a dressed 我的 drew white on white). A page's own region still wins.
class DefaultStatusBar extends StatelessWidget {
  const DefaultStatusBar({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
    value: BiliTheme.dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
    child: child,
  );
}

class BiliFastApp extends StatelessWidget {
  const BiliFastApp({super.key, required this.services, this.initialLink});

  final AppServices services;
  final String? initialLink;

  @override
  Widget build(BuildContext context) => AppearanceRedraw(model: services.appearance, builder: _app);

  Widget _app(BuildContext context) {
    final dark = BiliTheme.dark;
    return MaterialApp(
      title: 'BiliFast',
      debugShowCheckedModeBanner: false,
      locale: BiliFonts.locale,
      supportedLocales: const [BiliFonts.locale],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: ThemeData(
        fontFamily: BiliFonts.family,
        fontFamilyFallback: BiliFonts.fallback,
        textTheme: BiliFonts.untracked,
        brightness: dark ? Brightness.dark : Brightness.light,
        colorScheme: ColorScheme.fromSeed(
          seedColor: BiliColors.pink,
          primary: BiliColors.pink,
          brightness: dark ? Brightness.dark : Brightness.light,
        ),
        cupertinoOverrideTheme: CupertinoThemeData(brightness: dark ? Brightness.dark : Brightness.light),
        scaffoldBackgroundColor: BiliColors.pageGrey,
        // iOS has no ripples; rows show their own press highlight.
        splashFactory: NoSplash.splashFactory,
      ),
      navigatorKey: services.navigator,
      navigatorObservers: [pageRoutes],
      // The official app keeps its sizes whatever iOS Text Size says, and every size here is measured off it.
      builder: (context, child) => AppScope(
        services: services,
        child: PhoneFrame.wrap(
          context,
          ReduceMotion(
            child: MediaQuery.withNoTextScaling(child: DefaultStatusBar(child: child!)),
          ),
        ),
      ),
      home: MainShell(
        initialLink: initialLink,
        developerPage: services.logs == null
            ? null
            : (context) => DeveloperPage(
                startPlayback: services.playback.create,
                releasePlayback: services.playback.release,
                logs: services.logs,
                speedTestHooks: appSpeedTestHooksOn(services.playback.engine),
                appAuth: services.appAuth,
              ),
      ),
    );
  }
}

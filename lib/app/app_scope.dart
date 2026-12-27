import 'appearance.dart';
import 'interface_prefs.dart';

import 'dart:async';

import 'package:bili_core/api.dart' show BiliClientVideo, NoSponsorApi, SponsorApi;
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart' show NodeMode;
import 'package:flutter/widgets.dart';

import '../account/app_auth.dart';
import '../account/login_gate.dart';
import '../danmaku/block_rule_store.dart';
import '../danmaku/danmaku_settings_store.dart';
import '../device/memory_warnings.dart';
import '../device/network_monitor.dart';
import '../device/player_device.dart';
import '../devtools/crash_log.dart';
import '../devtools/log_files.dart';
import '../devtools/log_forwarder.dart';
import '../dynamic/dynamic_api.dart';
import '../dynamic/dynamic_like_book.dart';
import '../dynamic/follow_tab/follow_badge.dart';
import '../favourites/favourites_api.dart';
import '../home/feed_preferences.dart';
import '../home/recent_store.dart';
import '../live/fake_live_api.dart';
import '../live/live_api.dart';
import '../me/me_api.dart';
import '../me/me_profile_store.dart';
import '../message/fake_message_api.dart';
import '../message/message_api.dart';
import '../message/message_model.dart';
import '../message/message_prefs.dart';
import '../notify/notify_host.dart';
import '../offline/auto/fav_auto_cache.dart';
import '../offline/auto/fav_auto_cache_api.dart';
import '../offline/auto/fav_auto_cache_store.dart';
import '../offline/auto/folder_cache.dart';
import '../offline/fake_offline_library.dart';
import '../offline/offline_library.dart';
import '../offline/offline_prefs.dart';
import '../playback/codec_memory.dart';
import '../playback/playback_controller.dart';
import '../playback/shared_engine.dart';
import '../search/search_api.dart';
import '../search/search_history_store.dart';
import '../settings/app_icon.dart';
import '../settings/icon_notice.dart';
import '../sideload/sideload_model.dart';
import '../shared/image_disk_cache.dart';
import '../skin/skin_api.dart';
import '../skin/skin_model.dart';
import '../space/follow_book.dart';
import '../space/space_api.dart';
import '../video/history_outbox.dart';
import '../video/page_api.dart';
import '../video/pip_keeper.dart';
import '../watch_later/watch_later_api.dart';
import 'app_environment.dart';

/// Hands each page a controller and player of its own, all on one [SharedEngine] and [CodecMemory], and passes on
/// the app's foreground, memory and network events.
class AppPlayback with WidgetsBindingObserver {
  AppPlayback(
    this._start, {
    this.onResumed,
    this.engine,
    this.codecMemory,
    NetworkMonitor? network,
    MemoryWarnings? memoryWarnings,
    this.muted = false,
    Logger? logger,
  }) : _logger = logger ?? Logger.shared {
    WidgetsBinding.instance.addObserver(this);
    // At launch, so the first page doesn't wait for the isolate and its server; a failed start is tried again by the
    // first page.
    unawaited(
      engine?.current().then(
        (_) {},
        onError: (Object error, StackTrace stack) {
          CrashLog.report(error, stack, source: 'engine start', logger: _logger);
        },
      ),
    );
    _network = (network ?? NetworkMonitor.platform()).changes.listen(_networkChanged);
    _memoryWarnings = (memoryWarnings ?? MemoryWarnings.platform()).warnings.listen(_memoryWarning);
  }

  final Future<PlaybackController> Function() _start;
  final VoidCallback? onResumed;

  /// What the controllers [_start] makes play through; null in tests whose controllers bring their own engines.
  final SharedEngine? engine;

  /// The codecs this phone's player refused, one memory for every page.
  final CodecMemory? codecMemory;

  /// `--mute`: every player made here starts muted, so checks on the PC play silently.
  final bool muted;
  final Logger _logger;
  late final StreamSubscription<bool> _network;
  late final StreamSubscription<int> _memoryWarnings;

  final Set<PlaybackController> _pages = {};
  final Set<PlaybackController> _accountPaused = {};

  Future<void> pauseForAccountChange() async {
    _accountPaused.clear();
    for (final controller in List.of(_pages)) {
      if (controller.clock.running || controller.loadWillPlay) _accountPaused.add(controller);
      controller.holdAutoplay(true);
      await controller.player.pause();
      await controller.stopPictureInPicture();
    }
  }

  void resumeAfterAccountChangeFailed() {
    for (final controller in List.of(_pages)) {
      final resume = _accountPaused.contains(controller);
      controller.holdAutoplay(false, play: resume);
      if (resume) unawaited(controller.player.play());
    }
    _accountPaused.clear();
  }

  void closeAccountSession() {
    _accountPaused.clear();
    for (final controller in List.of(_pages)) {
      controller.close();
    }
  }

  /// A controller of its own for one video page, on the shared engine.
  Future<PlaybackController> create() async {
    final PlaybackController controller;
    try {
      controller = await _start();
    } catch (error, stack) {
      CrashLog.report(error, stack, source: 'player start', logger: _logger);
      rethrow;
    }
    _pages.add(controller);
    await _muteIfAsked(controller);
    _logger.info(LogCategory.player, 'player created', {'live': live});
    return controller;
  }

  /// The page is done with [controller]: it stops and everything it holds is freed.
  void release(PlaybackController controller) {
    if (!_pages.remove(controller)) return;
    controller.dispose();
    _logger.info(LogCategory.player, 'player released', {'live': live});
  }

  /// Page controllers made and not yet released, for the leak checks.
  int get live => _pages.length;

  /// A player that can't be muted isn't handed out: under `--mute` it would play out loud.
  Future<void> _muteIfAsked(PlaybackController controller) async {
    if (!muted) return;
    try {
      await controller.player.setMuted(true);
    } catch (error) {
      _logger.error(LogCategory.player, 'mute failed', {'error': '$error'});
      release(controller);
      rethrow;
    }
  }

  /// 设置 → BTR's CDN 节点: the engine running now and any that replaces it. Playbacks already prepared keep their nodes.
  void setNodeMode(NodeMode mode) => engine?.setNodeMode(mode);

  /// 开发者's 重置编码记忆: codecs the player refused are tried again, whether a page is open or not.
  void resetCodecMemory() => codecMemory?.reset();

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_network.cancel());
    unawaited(_memoryWarnings.cancel());
  }

  /// The controllers' probes of the server go to the shared engine as one ([SharedEngine]): when it had to restart,
  /// each controller with a prepared source prepares it again.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    onResumed?.call();
    for (final controller in List.of(_pages)) {
      unawaited(controller.appResumed());
    }
  }

  /// Flutter's notice comes on every trip to the background (FlutterEngine.mm's flutterDidEnterBackground) as well as
  /// on iOS's real warnings, which [MemoryWarnings] brings on its own. Away, the video the app comes back to (or plays
  /// on: 后台听视频, the small window) keeps its prefetch and the rest drop theirs; in the foreground it is ignored,
  /// since a real warning also comes through [MemoryWarnings].
  @override
  void didHaveMemoryPressure() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == AppLifecycleState.resumed) return;
    var kept = 0;
    for (final controller in List.of(_pages)) {
      if (_inPlay(controller)) {
        kept++;
      } else {
        controller.dropPrefetch();
      }
    }
    _logger.info(LogCategory.player, 'low-memory notice while away', {
      'state': state?.name ?? 'unknown',
      'kept': kept,
      'live': live,
    });
  }

  /// Loaded or loading on the page shown, playing or paused there. A covered page and a card its rule paused are
  /// held, so they count as stopped whatever they had loaded; going by the player's status instead would drop a
  /// video caught buffering, or one AVPlayer pauses as the app leaves.
  static bool _inPlay(PlaybackController controller) =>
      !controller.autoplayHeld &&
      (controller.phase == PlaybackPhase.playing || controller.phase == PlaybackPhase.loading);

  /// iOS's own warning: the shared engine trims its prefetch once; each controller logs and marks the warning.
  void _memoryWarning(int footprintMB) {
    _logger.warn(LogCategory.player, 'memory warning', {'footprintMB': footprintMB, 'live': live});
    engine?.dropCache();
    for (final controller in List.of(_pages)) {
      controller.memoryPressure();
    }
  }

  void _networkChanged(bool interfaceChanged) {
    _logger.info(LogCategory.player, 'network changed', {'interfaceChanged': interfaceChanged, 'live': live});
    unawaited(engine?.networkChanged(interfaceChanged: interfaceChanged));
  }
}

/// What every page reaches: the account and API client, the official API's token, the players, the phone's rotation
/// and levels, each feature's calls and stores, the login page, the log kept on the phone, and the log forwarder in
/// dev builds (null otherwise).
class AppServices with WidgetsBindingObserver {
  AppServices({
    required this.environment,
    required this.playback,
    required this.recents,
    FeedPreferences? feedPreferences,
    PlayerDevice? device,
    PageApi? pageApi,
    this._searchApi,
    this._spaceApi,
    this._favouritesApi,
    this._watchLaterApi,
    this._meApi,
    this._dynamicApi,
    this._messageApi,
    this._messages,
    this._liveApi,
    MessagePrefs? messagePrefs,
    AppearanceModel? appearance,
    InterfacePrefs? interfacePrefs,
    FollowBaselines? followBaselines,
    MeProfileStore? meProfile,
    this._skinApi,
    this.skinFolder,
    this._skin,
    this.imageCache,
    AppAuth? appAuth,
    GlobalKey<NavigatorState>? navigator,
    SearchHistoryStore? searchHistory,
    DanmakuSettingsStore? danmakuSettings,
    BlockRuleStore? blockRules,
    LoginGate? loginGate,
    PipKeeper? pipKeeper,
    OfflineLibrary? offline,
    OfflinePrefs? offlinePrefs,
    FavAutoCacheStore? favAutoCacheStore,
    this._favAutoCache,
    this._folderCache,
    SideloadModel? sideload,
    AppIconHost? appIcons,
    IconNotice? iconNotice,
    NotifyHost? notify,
    HistoryOutbox? historyOutbox,
    NetworkMonitor? network,
    this.sponsorApi = const NoSponsorApi(),
    this.logFiles = const NoLogFiles(),
    this.logs,
  }) : feedPreferences = feedPreferences ?? FeedPreferences.memory(),
       appAuth = appAuth ?? NoAppAuth(),
       historyOutbox = historyOutbox ?? HistoryOutbox.memory(),
       navigator = navigator ?? GlobalKey<NavigatorState>(),
       device = device ?? PlayerDevice.inWindow(),
       pipKeeper = pipKeeper ?? PipKeeper(),
       offline = offline ?? FakeOfflineLibrary(),
       offlinePrefs = offlinePrefs ?? OfflinePrefs.memory(),
       favAutoCacheStore = favAutoCacheStore ?? FavAutoCacheStore.memory(),
       sideload = sideload ?? SideloadModel.none(),
       appIcons = appIcons ?? MemoryAppIconHost(),
       iconNotice = iconNotice ?? IconNotice.memory(),
       notify = notify ?? NoNotifyHost(),
       loginGate = loginGate ?? LoginPageGate(environment),
       pageApi = pageApi ?? ClientPageApi(environment.client),
       searchHistory = searchHistory ?? SearchHistoryStore.memory(),
       meProfile = meProfile ?? MeProfileStore.memory(),
       messagePrefs = messagePrefs ?? MessagePrefs.memory(),
       appearance = appearance ?? AppearanceModel.memory(),
       interfacePrefs = interfacePrefs ?? InterfacePrefs.memory(),
       followBaselines = followBaselines ?? FollowBaselines.memory(),
       danmakuSettings = danmakuSettings ?? DanmakuSettingsStore.memory() {
    this.blockRules =
        blockRules ?? BlockRuleStore(api: this.pageApi, isLoggedIn: () => environment.account is LoggedIn);
    _account = environment.account;
    environment.addListener(_accountChanged);
    environment.logins.addListener(_loggedIn);
    environment.sessions.addListener(_sessionChanged);
    environment.beforeAccountChange = _prepareAccountChange;
    environment.accountChangeAborted = _accountChangeAborted;
    _authorized = this.appAuth.authorized;
    this.appAuth.addListener(_authChanged);
    _historyFlusher = HistoryOutboxFlusher(outbox: this.historyOutbox, environment: environment, network: network);
    WidgetsBinding.instance.addObserver(this);
  }

  late final HistoryOutboxFlusher _historyFlusher;

  late bool _authorized;

  /// The skin's call needs the app token, so a token confirmed mid-session (授权) asks for the skin then.
  void _authChanged() {
    final now = appAuth.authorized;
    if (now && !_authorized) unawaited(skin.refresh());
    _authorized = now;
  }

  late Account _account;

  Future<void> _prepareAccountChange() async {
    await playback.pauseForAccountChange();
    await offline.accountWillChange();
  }

  void _accountChangeAborted() {
    offline.accountChangeAborted();
    playback.resumeAfterAccountChangeFailed();
  }

  void _sessionChanged() {
    playback.closeAccountSession();
    offline.accountChangeFinished();
    pipKeeper.release();
    follows.clear();
    _dynamicLikes?.clear();
    blockRules.resetAccount();
    if (meProfile.kept?.mid != environment.activeAccountMid) meProfile.delete();
    unawaited(feedPreferences.flush());
  }

  /// Every login fetches the account's 屏蔽词 at once; the launch's check is left to the first
  /// page, which refreshes them itself. A login can replace an account without a logout between (the gate after a
  /// -101), so the old one's 👍 and 关注 go here too.
  void _loggedIn() {
    unawaited(blockRules.refresh(force: true));
    _dynamicLikes?.clear();
    follows.clear();
  }

  /// A logout, or a login Bilibili no longer accepts, drops the old account's 屏蔽词.
  void _accountChanged() {
    final now = environment.account;
    // didLogin passes through unknown on its way to logged in.
    if (now is AccountUnknown) return;
    final was = _account;
    _account = now;
    if (was is LoggedIn && (now is LoggedOut || now is LoginExpired)) {
      unawaited(blockRules.refresh());
      _dynamicLikes?.clear();
      follows.clear();
    }
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    appAuth.removeListener(_authChanged);
    appAuth.dispose();
    environment.removeListener(_accountChanged);
    environment.logins.removeListener(_loggedIn);
    environment.sessions.removeListener(_sessionChanged);
    environment.beforeAccountChange = null;
    environment.accountChangeAborted = null;
    _historyFlusher.dispose();
    _madeMessages?.dispose();
    _madeFollowBadge?.dispose();
    _madeFavAutoCache?.dispose();
    feedPreferences.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(feedPreferences.flush());
  }

  final AppEnvironment environment;
  final AppPlayback playback;
  final RecentStore recents;
  final FeedPreferences feedPreferences;

  /// The saved identity is available before the launch's nav response. Legacy
  /// logins can provide it through the app token or the web login's uid cookie.
  int? get feedAccountMid {
    final active = environment.activeAccountMid;
    if (active != null && active > 0) return active;
    if (environment.account is LoggedOut || environment.account is LoginExpired) return null;
    final tokenMid = environment.client.appToken?.mid;
    if (tokenMid != null && tokenMid > 0) return tokenMid;
    final cookieMid = int.tryParse(environment.cookies.all['DedeUserID'] ?? '');
    return cookieMid != null && cookieMid > 0 ? cookieMid : null;
  }

  final PlayerDevice device;
  final PageApi pageApi;

  /// 空降助手's nodes; [NoSponsorApi] unless the app passes the real one, so tests never reach them.
  final SponsorApi sponsorApi;
  final SearchApi? _searchApi;

  /// Made on first use, so tests whose environment has no client never ask for one.
  late final SearchApi searchApi = _searchApi ?? ClientSearchApi(environment.client);

  final SpaceApi? _spaceApi;

  /// UP主空间's calls, made on first use like [searchApi].
  late final SpaceApi spaceApi = _spaceApi ?? ClientSpaceApi(environment.client);

  final FavouritesApi? _favouritesApi;

  /// 我的收藏's calls, made on first use like [searchApi].
  late final FavouritesApi favouritesApi = _favouritesApi ?? ClientFavouritesApi(environment.client);

  final WatchLaterApi? _watchLaterApi;

  /// 稍后再看's calls, made on first use like [searchApi].
  late final WatchLaterApi watchLaterApi = _watchLaterApi ?? ClientWatchLaterApi(environment.client);

  final MeApi? _meApi;

  final DynamicApi? _dynamicApi;

  /// 动态's calls, made on first use like [searchApi].
  late final DynamicApi dynamicApi = _dynamicApi ?? ClientDynamicApi(environment.client);

  DynamicLikeBook? _dynamicLikes;

  /// 👍 on posts, in step everywhere a post shows; made on first use like [dynamicApi].
  DynamicLikeBook get dynamicLikes => _dynamicLikes ??= DynamicLikeBook(api: dynamicApi);

  /// 我的's calls, made on first use like [searchApi].
  late final MeApi meApi = _meApi ?? ClientMeApi(environment.client);

  final MessageApi? _messageApi;

  /// 消息's calls, made on first use like [searchApi]; the demo's under `--fake-account`.
  late final MessageApi messageApi =
      _messageApi ??
      (environment.fake
          ? FakeMessageApi.demo()
          : ClientMessageApi(environment.client, mid: () => environment.mid ?? 0));

  final LiveApi? _liveApi;

  /// 直播's calls, made on first use like [searchApi]; the demo's under `--fake-account`.
  late final LiveApi liveApi =
      _liveApi ??
      (environment.fake ? FakeLiveApi.demo() : ClientLiveApi(environment.client, mid: () => environment.mid ?? 0));

  final MessageModel? _messages;
  MessageModel? _madeMessages;

  /// 消息's counts, badge and sessions, made on first use.
  late final MessageModel messages =
      _messages ?? (_madeMessages = MessageModel(api: messageApi, environment: environment, prefs: messagePrefs));

  /// 消息设置's 消息提醒, kept on the phone (`message_prefs.json`).
  final MessagePrefs messagePrefs;

  /// 深色模式: light or dark, and whether it follows iOS.
  final AppearanceModel appearance;

  /// 界面设置 (`interface_prefs.json`).
  final InterfacePrefs interfacePrefs;

  FollowBadge? _madeFollowBadge;

  /// 关注's count on the bottom bar, made on first use.
  late final FollowBadge followBadge = _madeFollowBadge = FollowBadge(
    api: dynamicApi,
    environment: environment,
    baselines: followBaselines,
  );

  /// What [followBadge] counts from, kept on the phone (`follow_badge.json`).
  final FollowBaselines followBaselines;

  /// The account 我的 last showed, kept on the phone (`me.json`) so a launch draws it at once.
  final MeProfileStore meProfile;

  final SkinApi? _skinApi;

  /// The equipped 装扮's calls, made on first use like [searchApi].
  late final SkinApi skinApi = _skinApi ?? ClientSkinApi(environment.client);

  /// Where skin packages are unpacked (the support folder's `skins`); null keeps nothing across launches.
  final String? skinFolder;

  final SkinModel? _skin;

  /// The equipped 装扮 (its value null for the stock look): the one given, else made on first use. `main` starts it.
  late final SkinModel skin = _skin ?? SkinModel(api: skinApi, environment: environment, folder: skinFolder);

  /// The pictures kept on the phone (`ImageDiskCache.shared` in the app); null when launch couldn't get the caches
  /// folder, and in tests that don't give one.
  final ImageDiskCache? imageCache;

  /// The official API's login token.
  final AppAuth appAuth;

  /// 关注 changes, so every page showing an uploader agrees.
  final follows = FollowBook();

  /// 搜索历史, kept on the device, not on the account.
  final SearchHistoryStore searchHistory;
  final DanmakuSettingsStore danmakuSettings;

  /// The account's 弹幕屏蔽词, shared by every page.
  late final BlockRuleStore blockRules;

  /// Where every logged-out action goes.
  final LoginGate loginGate;

  /// The app's navigator, for pages pushed from outside a page's context (the small window's restore, the launch's
  /// confirm of the app token).
  final GlobalKey<NavigatorState> navigator;

  /// The closed page the small window is playing, if any.
  final PipKeeper pipKeeper;

  /// 离线缓存: the parts cached on the phone and their downloads.
  final OfflineLibrary offline;

  /// 离线缓存设置 (`offline_prefs.json`).
  final OfflinePrefs offlinePrefs;

  /// What [favAutoCache] has seen and what waits to be queued (`fav_auto_cache.json`).
  final FavAutoCacheStore favAutoCacheStore;

  final FavAutoCache? _favAutoCache;
  FavAutoCache? _madeFavAutoCache;

  /// 收藏后自动缓存, made on first use over the page's and 我的收藏's calls; `main` starts it.
  late final FavAutoCache favAutoCache =
      _favAutoCache ??
      (_madeFavAutoCache = FavAutoCache(
        api: AppFavAutoCacheApi(
          favourites: favouritesApi,
          page: pageApi,
          detail: (aid) => environment.client.videoDetail(aid: aid),
        ),
        library: offline,
        prefs: offlinePrefs,
        environment: environment,
        store: favAutoCacheStore,
      ));

  final FolderCache? _folderCache;

  /// 缓存全部 on a 收藏夹's ⋮, made on first use.
  late final FolderCache folderCache =
      _folderCache ??
      FolderCache(
        api: AppFolderCacheApi(
          favourites: favouritesApi,
          detail: (aid) => environment.client.videoDetail(aid: aid),
        ),
        library: offline,
        environment: environment,
        holds: favAutoCacheStore,
      );

  /// A sideloaded install's signature, updates and reminder; empty otherwise.
  final SideloadModel sideload;

  /// 设置 → 应用图标: the home screen icon (iOS's alternate icons; held in memory elsewhere).
  final AppIconHost appIcons;

  /// Whether this launch tells an update that the default icon became the cat.
  final IconNotice iconNotice;

  /// 推送设置's notifications (NotifyHost.swift on the phone).
  final NotifyHost notify;

  /// Watch reports that got no answer, sent again when the network may be back (`history_outbox.json`).
  final HistoryOutbox historyOutbox;

  final LogFiles logFiles;
  final LogForwarder? logs;
}

class AppScope extends InheritedWidget {
  const AppScope({super.key, required this.services, required super.child});

  final AppServices services;

  static AppServices of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()!.services;

  @override
  bool updateShouldNotify(AppScope oldWidget) => !identical(services, oldWidget.services);
}

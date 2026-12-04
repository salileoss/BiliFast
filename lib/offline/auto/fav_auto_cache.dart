import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:flutter/widgets.dart';

import '../../app/app_environment.dart';
import '../../settings/autoplay_policy.dart';
import '../offline_library.dart';
import '../offline_models.dart';
import '../offline_prefs.dart';
import 'fav_auto_cache_api.dart';
import 'fav_auto_cache_store.dart';
import 'favourite_parts.dart';

/// 收藏后自动缓存 (离线缓存设置): a video favourited while the switch is on goes into 离线缓存, every part at the 缓存
/// sheet's default quality. One favourited on the video page is queued at once, under the folder it was added to; one
/// favourited elsewhere (the official app, the website) is found by a sync of 视频's first page at launch, on a return
/// to the app at most once per [returnGap], when the switch goes on, and on a login, and goes under the first folder
/// holding it. The first sync after the switch goes on only notes what 视频 lists, so favourites from before it are
/// never queued. With 仅Wi-Fi下自动缓存 nothing is queued off Wi-Fi (an unknown network may be mobile data): what is
/// found waits in the store, and Wi-Fi coming back queues it. A video with a part in 离线缓存 already gets its other
/// parts on that part's line, not the folder's.
///
/// One run at a time and nothing asked again in a loop: -101 stops the account's runs until a login, risk control holds
/// every run for [riskHold] (across launches), and so does the library's own hold for it until the library lifts it;
/// any other failure leaves the rest for the next sync. What it queues never lifts the library's hold. Logged out it
/// asks nothing.
class FavAutoCache {
  FavAutoCache({
    required this.api,
    required this.library,
    required this.prefs,
    required this.environment,
    FavAutoCacheStore? store,
    AutoplayPolicy? network,
    DateTime Function()? now,
    this.returnGap = const Duration(minutes: 10),
    Logger? logger,
  }) : store = store ?? FavAutoCacheStore.memory(),
       _network = network ?? AutoplayPolicy.shared,
       _now = now ?? DateTime.now,
       _logger = logger ?? Logger.shared;

  /// What the favourites sheet tells when it isn't handed one; main puts the app's here.
  static FavAutoCache? shared;

  final FavAutoCacheApi api;
  final OfflineLibrary library;
  final OfflinePrefs prefs;
  final AppEnvironment environment;
  final FavAutoCacheStore store;
  final Duration returnGap;

  /// The reading the library's Wi-Fi gate takes too, so the two never disagree; heard for Wi-Fi coming back.
  final AutoplayPolicy _network;
  final DateTime Function() _now;
  final Logger _logger;

  /// Favourites queued per sync, oldest first; the rest wait for the next.
  static const maxPerSync = 10;
  static const riskHold = Duration(hours: 6);

  /// Refusals of one favourite (an answer, not a lost connection) before it is given up.
  static const maxTries = 3;

  /// The view's answers for a video that is gone or hidden.
  static const _goneCodes = {-404, 62002, 62004, 62012};

  bool _started = false;
  bool _disposed = false;
  late final _foreground = _Foreground(() => unawaited(sync()));

  /// Every run waits for the one before; the first waits for the library to start.
  Future<void> _tail = Future.value();

  /// Bumped when the switch turns, so a run under way stops before it queues more.
  int _generation = 0;
  ({int generation, int mid, Future<void> done})? _syncing;
  Future<void>? _wifiDrain;
  DateTime? _lastSync;

  /// The account whose -101 stopped every run, until the next login.
  int? _stoppedFor;
  int? _tabId;
  bool _on = false;
  bool _wifiOnly = true;
  Account _account = const AccountUnknown();

  /// Follows the switch, the account, the network and the app's returns, and syncs once [ready] (the library's start)
  /// is done. Called once at launch; again does nothing. Before it nothing is asked or queued.
  void start({Future<void>? ready}) {
    if (_started || _disposed) return;
    _started = true;
    _on = prefs.autoCacheFavourites;
    _wifiOnly = prefs.autoCacheWifiOnly;
    _account = environment.account;
    prefs.addListener(_prefsChanged);
    environment.addListener(_accountChanged);
    environment.logins.addListener(_loginMade);
    _network.addListener(_networkChanged);
    WidgetsBinding.instance.addObserver(_foreground);
    _tail = (ready ?? Future<void>.value()).then(
      (_) {},
      onError: (Object error, StackTrace stack) {
        _logger.warn(LogCategory.app, 'fav auto cache library not started', {'error': '${error.runtimeType}'});
        // Listening marks it handled; passed on, it still reaches the crash log as main's unawaited start did.
        Zone.current.handleUncaughtError(error, stack);
      },
    );
    unawaited(sync(force: true));
  }

  /// Reads 视频's first page and queues what is new; [force] skips the [returnGap] limit. A sync already waiting or
  /// running for the same account answers for this one.
  Future<void> sync({bool force = false}) {
    if (!_started || _disposed) return Future.value();
    final mid = environment.mid;
    if (mid == null) return Future.value();
    if (_syncing case (:final generation, mid: final asked, :final done)
        when generation == _generation && asked == mid) {
      return done;
    }
    final last = _lastSync;
    if (!force && last != null && _now().difference(last) < returnGap) return Future.value();
    final generation = _generation;
    late final Future<void> done;
    done = _serial(() => _sync(mid, generation)).whenComplete(() {
      if (identical(_syncing?.done, done)) _syncing = null;
    });
    _syncing = (generation: generation, mid: mid, done: done);
    return done;
  }

  /// The favourites sheet's 完成 added the video [aid] to [folder], the first folder that didn't hold it before.
  /// [confirmed] when the sheet could tell the add went through; otherwise the folders are asked first.
  void favourited({required int mid, required int aid, required OfflineFavFolder folder, required bool confirmed}) {
    if (!_started || _disposed || !prefs.autoCacheFavourites || !_loggedInAs(mid)) return;
    store.wait(mid, FavWaiting(aid: aid, folder: folder), seen: false);
    _logger.info(LogCategory.app, 'fav auto cache favourited', {'aid': aid, 'confirmed': confirmed});
    final generation = _generation;
    unawaited(_serial(() => _drain(mid, generation, only: aid, confirmed: confirmed ? folder : null)));
  }

  Future<void> _sync(int mid, int generation) async {
    if (!_runnable(mid, generation) || _libraryHeld()) return;
    _lastSync = _now();
    final tab = await _tab(mid);
    if (tab == null || !_current(mid, generation)) return;
    final FavTabPage page;
    try {
      page = await api.latest(tabId: tab);
    } catch (error) {
      _listFailed('list', mid, error);
      return;
    }
    if (!_current(mid, generation)) return;
    if (page.items.isEmpty && (page.listed > 0 || page.total > 0)) {
      // Not 视频's list (收藏's, when the tabs named no 视频): taken as a baseline, every favourite 视频 lists later
      // would look new. The tab is asked again next time.
      _tabId = null;
      _logger.warn(LogCategory.app, 'fav auto cache not read', {
        'reason': 'no videos',
        'listed': page.listed,
        'total': page.total,
      });
      await _drain(mid, generation);
      return;
    }
    final aids = [for (final item in page.items) item.aid];
    if (!store.baselined(mid)) {
      store.baseline(mid, aids, more: page.hasMore);
      _logger.info(LogCategory.app, 'fav auto cache baseline', {'seen': aids.length, 'more': page.hasMore});
      return;
    }
    // 视频 runs latest favourite first, so a new one sits above what was seen before. When the baseline didn't see
    // all of 视频, those below the last seen one are older favourites that moved up into the first page as others
    // were taken out: they were never this switch's. With none seen on the page there is no telling, so none count.
    final anchor = store.hasOlder(mid)
        ? page.items.lastIndexWhere((item) => store.known(mid, item.aid))
        : page.items.length - 1;
    var fresh = 0, older = 0, invalid = 0;
    for (final (index, item) in page.items.indexed.toList().reversed) {
      if (store.known(mid, item.aid)) continue;
      if (index > anchor) {
        older++;
        store.see(mid, [item.aid]);
      } else if (item.invalid) {
        invalid++;
        store.see(mid, [item.aid]);
      } else {
        fresh++;
        store.wait(mid, FavWaiting(aid: item.aid), seen: true);
      }
    }
    _logger.info(LogCategory.app, 'fav auto cache sync', {
      'listed': aids.length,
      'new': fresh,
      'older': older,
      'invalid': invalid,
      'waiting': store.waiting(mid).length,
    });
    await _drain(mid, generation);
  }

  Future<int?> _tab(int mid) async {
    if (_tabId case final id?) return id;
    try {
      final id = await api.videosTab();
      if (id == null) _logger.warn(LogCategory.app, 'fav auto cache no tab');
      return _tabId = id;
    } catch (error) {
      _listFailed('tab', mid, error);
      return null;
    }
  }

  /// Queues the oldest [maxPerSync] waiting favourites, or only [only]; [confirmed] is [only]'s folder when the sheet
  /// knows the add went through.
  Future<void> _drain(int mid, int generation, {int? only, OfflineFavFolder? confirmed}) async {
    if (!_runnable(mid, generation)) return;
    final waiting = store.waiting(mid);
    final batch = only == null
        ? waiting.take(maxPerSync).toList()
        : [
            for (final entry in waiting)
              if (entry.aid == only) entry,
          ];
    if (batch.isEmpty || _libraryHeld()) return;
    if (prefs.autoCacheWifiOnly && !_network.onWifi) {
      _logger.info(LogCategory.app, 'fav auto cache waits for wifi', {
        'waiting': waiting.length,
        // No network, none read yet and a failed read are all unknown.
        'network': _network.onCellular == true ? 'cellular' : 'unknown',
      });
      return;
    }
    for (final entry in batch) {
      if (!_current(mid, generation)) return;
      if (!await _queue(mid, generation, entry, confirmed)) return;
    }
  }

  bool _libraryHeld() {
    if (!library.heldForRiskControl) return false;
    _logger.info(LogCategory.app, 'fav auto cache waits for library', {'reason': 'risk'});
    return true;
  }

  /// Answers whether the run goes on to the next favourite.
  Future<bool> _queue(int mid, int generation, FavWaiting entry, OfflineFavFolder? confirmed) async {
    var folder = confirmed;
    if (folder == null) {
      final List<FavFolder> folders;
      try {
        folders = await api.folders(mid: mid, aid: entry.aid);
      } catch (error) {
        return _failed('folders', mid, entry, error);
      }
      if (!_current(mid, generation)) return false;
      final holding = folders.where((folder) => folder.contains);
      // One the sheet added counts only while that folder holds it: another folder may hold it from before.
      final hint = entry.folder;
      final pick = hint == null ? holding.firstOrNull : holding.where((folder) => folder.id == hint.id).firstOrNull;
      if (pick == null) {
        // Taken out again, or a 完成 that didn't go through.
        store.done(mid, entry.aid);
        _dropped(entry.aid, 'not held');
        return true;
      }
      folder = OfflineFavFolder(id: pick.id, title: pick.title);
    }
    final VideoDetail detail;
    try {
      detail = await api.video(aid: entry.aid);
    } catch (error) {
      return _failed('view', mid, entry, error);
    }
    if (!_current(mid, generation)) return false;
    // A part already cached (from the 缓存 sheet, say) keeps the video on its line: the rest go there too.
    final cached = library.items.where((item) => item.request.bvid == detail.bvid).firstOrNull;
    final every = favouriteParts(detail, cached == null ? folder : cached.request.favFolder);
    if (every.isEmpty) {
      _finish(mid, entry.aid);
      _dropped(entry.aid, 'no parts');
      return true;
    }
    final parts = [
      for (final part in every)
        if (library.item(part.cid) == null) part,
    ];
    if (parts.isEmpty) {
      _finish(mid, entry.aid);
      _dropped(entry.aid, 'cached');
      return true;
    }
    try {
      await library.enqueue(parts, resume: false);
    } catch (error) {
      _logger.warn(LogCategory.app, 'fav auto cache not queued', {'aid': entry.aid, 'error': '${error.runtimeType}'});
      return false;
    }
    _finish(mid, entry.aid);
    _logger.info(LogCategory.app, 'fav auto cache queued', {
      'aid': entry.aid,
      'bvid': detail.bvid,
      'parts': parts.length,
      if (cached != null) 'cached': every.length - parts.length,
      'collection': parts.first.collection != null,
    });
    return true;
  }

  void _finish(int mid, int aid) {
    store
      ..done(mid, aid)
      ..see(mid, [aid]);
  }

  void _dropped(int aid, String reason) =>
      _logger.info(LogCategory.app, 'fav auto cache dropped', {'aid': aid, 'reason': reason});

  bool _failed(String call, int mid, FavWaiting entry, Object error) {
    _logger.warn(LogCategory.app, 'fav auto cache failed', {'call': call, 'aid': entry.aid, 'error': _reason(error)});
    if (call == 'view' && error is BiliAPIError && _goneCodes.contains(error.code)) {
      _finish(mid, entry.aid);
      _dropped(entry.aid, 'gone');
      return true;
    }
    if (_refused(mid, error)) return false;
    // A lost connection says nothing about this favourite; anything else may fail it every time.
    if (error is! BiliNetworkError && store.refused(mid, entry.aid) >= maxTries) {
      // Seen too, or a sync would find it again with no tries counted.
      _finish(mid, entry.aid);
      _dropped(entry.aid, 'refused');
    }
    return false;
  }

  void _listFailed(String call, int mid, Object error) {
    _logger.warn(LogCategory.app, 'fav auto cache failed', {'call': call, 'error': _reason(error)});
    _refused(mid, error);
  }

  /// -101 stops the account's runs until a login; risk control holds every run for [riskHold].
  bool _refused(int mid, Object error) {
    if (error is BiliError && error.needsLogin) {
      _stoppedFor = mid;
      _logger.warn(LogCategory.app, 'fav auto cache stopped', {'reason': 'login'});
      return true;
    }
    if (error case BiliAPIError(code: -352 || -412) || BiliHTTPError(status: 412)) {
      store.hold(_now().add(riskHold));
      _logger.warn(LogCategory.app, 'fav auto cache held', {'hours': riskHold.inHours});
      return true;
    }
    return false;
  }

  /// The error without its text: a transport error's names the URL.
  static String _reason(Object error) => switch (error) {
    BiliHTTPError(:final status) => 'http $status',
    BiliAPIError(:final code) => 'api $code',
    BiliNetworkError(:final type) => 'network $type',
    _ => '${error.runtimeType}',
  };

  bool _loggedInAs(int mid) => environment.account is LoggedIn && environment.mid == mid;

  /// The library's hold for risk control holds the account's calls here too.
  bool _current(int mid, int generation) => _runnable(mid, generation) && !library.heldForRiskControl;

  /// The run's switch, account and generation still stand, and no stop or hold of its own is on.
  bool _runnable(int mid, int generation) {
    if (_disposed || generation != _generation || !prefs.autoCacheFavourites || !_loggedInAs(mid)) return false;
    if (_stoppedFor == mid) return false;
    final until = store.heldUntil;
    if (until == null) return true;
    final left = until.difference(_now());
    if (left <= Duration.zero) return true;
    // Longer than a hold lasts only when the clock went back since: held a hold's length from now, not for good.
    if (left > riskHold) store.hold(_now().add(riskHold));
    return false;
  }

  Future<void> _serial(Future<void> Function() run) {
    final next = _tail
        .then((_) => run())
        .then(
          (_) {},
          onError: (Object error, StackTrace stack) {
            _logger.error(LogCategory.app, 'fav auto cache run failed', {
              'error': '${error.runtimeType}',
              'stack': '$stack',
            });
          },
        );
    _tail = next;
    return next;
  }

  void _prefsChanged() {
    final on = prefs.autoCacheFavourites;
    final wifiOnly = prefs.autoCacheWifiOnly;
    final wasOn = _on;
    final wasWifiOnly = _wifiOnly;
    _on = on;
    _wifiOnly = wifiOnly;
    if (on != wasOn) {
      _generation++;
      if (on) {
        unawaited(sync(force: true));
      } else {
        // Downloads already queued go on; turned on again, the switch starts from then.
        store.clear();
        _logger.info(LogCategory.app, 'fav auto cache off');
      }
      return;
    }
    final mid = environment.mid;
    if (on && wasWifiOnly && !wifiOnly && mid != null) {
      final generation = _generation;
      unawaited(_serial(() => _drain(mid, generation)));
    }
  }

  void _networkChanged() {
    if (!_network.onWifi || !prefs.autoCacheWifiOnly || _wifiDrain != null) return;
    final mid = environment.mid;
    if (mid == null || store.waiting(mid).isEmpty || !_current(mid, _generation)) return;
    // A sync on its way drains them anyway.
    if (_syncing case (:final generation, mid: final asked, done: _) when generation == _generation && asked == mid) {
      return;
    }
    _logger.info(LogCategory.app, 'fav auto cache on wifi', {'waiting': store.waiting(mid).length});
    final generation = _generation;
    late final Future<void> done;
    done = _serial(() => _drain(mid, generation)).whenComplete(() {
      if (identical(_wifiDrain, done)) _wifiDrain = null;
    });
    _wifiDrain = done;
  }

  void _accountChanged() {
    final now = environment.account;
    final was = _account;
    _account = now;
    if (now is LoggedIn && was is! LoggedIn) {
      _stoppedFor = null;
      unawaited(sync(force: true));
    }
  }

  /// A login over an account that already read logged in may be another account.
  void _loginMade() {
    _stoppedFor = null;
    unawaited(sync(force: true));
  }

  /// Waits for the runs asked for so far; for tests.
  @visibleForTesting
  Future<void> settle() async {
    Future<void> tail;
    do {
      tail = _tail;
      await tail;
    } while (!identical(tail, _tail));
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (!_started) return;
    prefs.removeListener(_prefsChanged);
    environment.removeListener(_accountChanged);
    environment.logins.removeListener(_loginMade);
    _network.removeListener(_networkChanged);
    WidgetsBinding.instance.removeObserver(_foreground);
  }
}

class _Foreground with WidgetsBindingObserver {
  _Foreground(this._resumed);

  final VoidCallback _resumed;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _resumed();
  }
}

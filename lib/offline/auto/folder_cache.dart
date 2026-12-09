import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';

import '../../app/app_environment.dart';
import '../../favourites/favourites_api.dart';
import '../offline_library.dart';
import '../offline_models.dart';
import 'fav_auto_cache.dart';
import 'fav_auto_cache_store.dart';
import 'favourite_parts.dart';

/// The calls 缓存全部 makes, all with the web login: a folder's videos 20 at a time and a video's parts.
abstract interface class FolderCacheApi {
  Future<FavFolderPage> folderVideos({required int folderId, required int page});

  Future<VideoDetail> video({required int aid});
}

class AppFolderCacheApi implements FolderCacheApi {
  AppFolderCacheApi({required this.favourites, required this.detail});

  final FavouritesApi favourites;
  final Future<VideoDetail> Function(int aid) detail;

  @override
  Future<FavFolderPage> folderVideos({required int folderId, required int page}) =>
      favourites.folderVideos(folderId: folderId, page: page);

  @override
  Future<VideoDetail> video({required int aid}) => detail(aid);
}

/// How a 缓存全部 run ended.
enum FolderCacheStop {
  /// Every video of the folder was looked at.
  finished,

  /// [FolderCache.maxVideos] were looked at; the rest wait for another tap.
  limit,

  /// -101: the account is logged out.
  loggedOut,

  /// -352/-412, or the library held for risk control.
  riskControl,

  /// Any other failure: a lost connection, an answer in an unknown shape.
  failed,
}

/// What a run did, for its toast.
final class FolderCacheOutcome {
  const FolderCacheOutcome({
    required this.queued,
    required this.alreadyCached,
    required this.invalid,
    required this.stop,
  });

  /// Videos with at least one part newly queued.
  final int queued;

  /// Videos whose every part was already in 离线缓存.
  final int alreadyCached;

  /// 已失效 or gone videos, and those that redirect (a 番剧), skipped.
  final int invalid;
  final FolderCacheStop stop;
}

/// 缓存全部 on a 收藏夹's ⋮ (275): every video of the folder into 离线缓存, every part at the 缓存 sheet's default
/// quality, on the folder's line (`OfflineRequest.favFolder`) and marked auto-cached, so 仅Wi-Fi下自动缓存 holds them
/// off Wi-Fi. A video with a part cached already gets its other parts on that part's line. Paced: one call per [gap],
/// at most [maxVideos] videos a run, one run per folder at a time; risk control stops the run and nothing is retried.
/// The run outlives the page that started it.
class FolderCache {
  FolderCache({
    required this.api,
    required this.library,
    required this.environment,
    FavAutoCacheStore? holds,
    this.gap = const Duration(seconds: 1),
    DateTime Function()? now,
    Logger? logger,
  }) : holds = holds ?? FavAutoCacheStore.memory(),
       _now = now ?? DateTime.now,
       _logger = logger ?? Logger.shared;

  static const maxVideos = 200;

  /// The view's answers for a video that is gone or hidden, as 收藏后自动缓存 reads them.
  static const _goneCodes = {-404, 62002, 62004, 62012};

  final FolderCacheApi api;
  final OfflineLibrary library;
  final AppEnvironment environment;

  /// 收藏后自动缓存's store, for its risk-control hold: either one's -352 holds both for [FavAutoCache.riskHold].
  final FavAutoCacheStore holds;

  /// Between two calls of a run.
  final Duration gap;

  final DateTime Function() _now;
  final Logger _logger;

  final _runs = <int, Future<FolderCacheOutcome>>{};

  /// Runs go one after another, so several folders never call at once.
  Future<void> _tail = Future.value();

  /// Whether a run for [folderId] is under way.
  bool isRunning(int folderId) => _runs.containsKey(folderId);

  /// Queues every video of [folder]; completes when the run ends. A second call for a folder already running returns
  /// that run's future.
  Future<FolderCacheOutcome> cacheAll(OfflineFavFolder folder) {
    if (_runs[folder.id] case final run?) return run;
    // A block body: the removed future, returned, would be awaited by its own run.
    final run = _tail.then((_) => _run(folder)).whenComplete(() {
      _runs.remove(folder.id);
    });
    _runs[folder.id] = run;
    _tail = run.then<void>((_) {}, onError: (_) {});
    return run;
  }

  Future<FolderCacheOutcome> _run(OfflineFavFolder folder) async {
    final run = _Run(folder, environment.mid);
    _logger.info(LogCategory.app, 'folder cache start', {'folder': folder.id});
    FolderCacheStop stop;
    try {
      stop = await _walk(run);
    } catch (error) {
      _logger.warn(LogCategory.app, 'folder cache failed', {'folder': folder.id, 'error': '${error.runtimeType}'});
      stop = FolderCacheStop.failed;
    }
    _logger.info(LogCategory.app, 'folder cache end', {
      'folder': folder.id,
      'queued': run.queued,
      'cached': run.alreadyCached,
      'invalid': run.invalid,
      'views': run.views,
      'stop': stop.name,
    });
    return FolderCacheOutcome(queued: run.queued, alreadyCached: run.alreadyCached, invalid: run.invalid, stop: stop);
  }

  Future<FolderCacheStop> _walk(_Run run) async {
    for (var page = 1; ; page++) {
      if (_blocked(run) case final stop?) return stop;
      await _pace(run);
      final FavFolderPage list;
      try {
        list = await api.folderVideos(folderId: run.folder.id, page: page);
      } catch (error) {
        return _stopFor('list', run, error);
      }
      for (final video in list.videos) {
        if (video.invalid) {
          run.invalid++;
          continue;
        }
        if (_cachedWhole(video)) {
          run.alreadyCached++;
          continue;
        }
        if (run.views >= maxVideos) return FolderCacheStop.limit;
        if (_blocked(run) case final stop?) return stop;
        run.views++;
        await _pace(run);
        final VideoDetail detail;
        try {
          detail = await api.video(aid: video.aid);
        } catch (error) {
          if (error is BiliAPIError && _goneCodes.contains(error.code)) {
            run.invalid++;
            continue;
          }
          return _stopFor('view', run, error);
        }
        // A part already cached keeps the video on its line: the rest go there too.
        final cached = library.items.where((item) => item.request.bvid == detail.bvid).firstOrNull;
        final every = favouriteParts(detail, cached == null ? run.folder : cached.request.favFolder);
        if (every.isEmpty) {
          run.invalid++;
          continue;
        }
        final parts = [
          for (final part in every)
            if (library.item(part.cid) == null) part,
        ];
        if (parts.isEmpty) {
          run.alreadyCached++;
          continue;
        }
        if (_blocked(run) case final stop?) return stop;
        // Never lifts the library's hold for risk control.
        await library.enqueue(parts, resume: false);
        run.queued++;
      }
      if (!list.hasMore) return FolderCacheStop.finished;
    }
  }

  /// Every part the list says the video has is in the library; a list without the count can't tell.
  bool _cachedWhole(FavVideo video) {
    if (video.parts <= 0) return false;
    final cids = {
      for (final item in library.items)
        if (item.request.aid == video.aid) item.request.cid,
    };
    return cids.length >= video.parts;
  }

  /// Why the run can't make its next call or queue: the library's hold, or the account that started it gone.
  FolderCacheStop? _blocked(_Run run) {
    if (library.heldForRiskControl) return FolderCacheStop.riskControl;
    if (holds.heldUntil case final until? when _now().isBefore(until)) return FolderCacheStop.riskControl;
    if (environment.account is! LoggedIn || run.mid == null) return FolderCacheStop.loggedOut;
    // Another account logged in meanwhile: its own tap would start its own run.
    if (environment.mid != run.mid) return FolderCacheStop.failed;
    return null;
  }

  Future<void> _pace(_Run run) async {
    if (run.calls++ > 0) await Future<void>.delayed(gap);
  }

  FolderCacheStop _stopFor(String call, _Run run, Object error) {
    _logger.warn(LogCategory.app, 'folder cache failed', {
      'folder': run.folder.id,
      'call': call,
      'error': _reason(error),
    });
    final stop = switch (error) {
      BiliError(needsLogin: true) => FolderCacheStop.loggedOut,
      BiliAPIError(code: -352 || -412) || BiliHTTPError(status: 412) => FolderCacheStop.riskControl,
      _ => FolderCacheStop.failed,
    };
    if (stop == FolderCacheStop.riskControl) holds.hold(_now().add(FavAutoCache.riskHold));
    return stop;
  }

  /// The error without its text: a transport error's names the URL.
  static String _reason(Object error) => switch (error) {
    BiliHTTPError(:final status) => 'http $status',
    BiliAPIError(:final code) => 'api $code',
    BiliNetworkError(:final type) => 'network $type',
    _ => '${error.runtimeType}',
  };
}

final class _Run {
  _Run(this.folder, this.mid);

  final OfflineFavFolder folder;

  /// The account that started the run; another one stops it.
  final int? mid;
  int calls = 0;
  int views = 0;
  int queued = 0;
  int alreadyCached = 0;
  int invalid = 0;
}

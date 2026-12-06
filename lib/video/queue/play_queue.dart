import 'dart:async';
import 'dart:math';

import 'package:bili_core/api.dart' show BiliAPIError, BiliHTTPError;
import 'package:bili_core/devlog.dart';
import 'package:flutter/foundation.dart';

/// What a [PlayQueue] was made from.
enum QueueKind { folder, watchLater }

/// The order a queue plays in. The official sheet has 正序 and 倒序 (296); 随机 is ours (GitHub issue 7).
enum QueueOrder {
  forward('正序'),
  reverse('倒序'),
  shuffle('随机');

  const QueueOrder(this.label);

  final String label;
}

/// A video in a queue, as its list gave it. [cid] is null where the list names no part (a 收藏夹's).
@immutable
final class QueueItem {
  const QueueItem({
    required this.bvid,
    required this.title,
    this.cid,
    this.cover = '',
    this.ownerName = '',
    this.duration,
    this.views,
    this.danmaku,
    this.progress,
  });

  final String bvid;
  final String title;
  final int? cid;
  final String cover;
  final String ownerName;

  /// Seconds.
  final int? duration;
  final int? views;
  final int? danmaku;

  /// Seconds watched, where the list says; -1 is watched to the end.
  final int? progress;

  @override
  bool operator ==(Object other) =>
      other is QueueItem &&
      other.bvid == bvid &&
      other.title == title &&
      other.cid == cid &&
      other.cover == cover &&
      other.ownerName == ownerName &&
      other.duration == duration &&
      other.views == views &&
      other.danmaku == danmaku &&
      other.progress == progress;

  @override
  int get hashCode => Object.hash(bvid, title, cid, cover, ownerName, duration, views, danmaku, progress);
}

typedef QueuePage = ({List<QueueItem> items, bool hasMore});

/// Page [page] (from 1) of the queue's list.
typedef QueueLoader = Future<QueuePage> Function(int page);

/// A [PlayQueue]'s paging: one page, pages until one adds a row (the next video's), or the rest of the list.
enum _Run { page, untilRow, rest }

/// The list a video page plays through: a 收藏夹 or 稍后再看 (296-298, 303-305). The page opened from the list is
/// handed one on its route; its session plays the next video when one ends and keeps [playing], its sheet, folded
/// bar and landscape 选集 list [items] and turn [order]. It notifies on every change.
///
/// Its pages come one at a time, each asked once and never sooner than [pageGap] after the last page's answer,
/// whoever asks: a failure stops the paging, keeping what came, until a tap asks that page again ([retry]); nothing is
/// looped against the account.
class PlayQueue extends ChangeNotifier {
  PlayQueue({
    required this.kind,
    required this.title,
    this.creator,
    this._total,
    List<QueueItem> items = const [],
    bool hasMore = false,
    QueueLoader? loader,
    int loadedPages = 1,
    this._playing,
    Random? random,
    Logger? logger,
    Timer Function(Duration delay, void Function() callback)? startTimer,
    bool cooling = false,
  }) : _source = List.of(items),
       _hasMore = hasMore && loader != null,
       _loader = loader,
       _pages = loadedPages,
       _random = random ?? Random(),
       _logger = logger ?? Logger.shared,
       _startTimer = startTimer ?? Timer.new {
    // The list's own last page was answered less than [pageGap] ago: the queue's first page waits a gap out too.
    if (_hasMore && cooling) _cool();
  }

  /// 倒序 and 随机 load the rest of the list, at most this many pages a run and one call a second.
  static const restPagesPerRun = 10;
  static const pageGap = Duration(seconds: 1);

  final QueueKind kind;

  /// The folder's name, or 稍后再看.
  final String title;

  /// The folder's owner (296's 创建者); null where the sheet names none.
  final String? creator;

  final QueueLoader? _loader;
  final Random _random;
  final Logger _logger;
  final Timer Function(Duration delay, void Function() callback) _startTimer;
  final List<QueueItem> _source;
  List<QueueItem>? _shuffled;
  final int? _total;
  bool _hasMore;
  int _pages;
  bool _loading = false;
  QueueOrder _order = QueueOrder.forward;
  String? _playing;

  /// The paging on its way, which another ask joins.
  Future<void>? _paging;

  /// A page failed: nothing is asked again until [retry].
  bool _failed = false;
  bool _stalled = false;
  bool _disposed = false;

  /// Runs for [pageGap] from a page's answer: the next page waits it out.
  Completer<void>? _cooling;
  Timer? _coolingTimer;

  /// The list's count as its source says, else what is loaded.
  int get total => _total ?? _source.length;

  /// In [order].
  List<QueueItem> get items => switch (_order) {
    QueueOrder.forward => List.unmodifiable(_source),
    QueueOrder.reverse => List.unmodifiable(_source.reversed),
    QueueOrder.shuffle => List.unmodifiable(_shuffled ??= _shuffle()),
  };

  QueueOrder get order => _order;

  /// 倒序 and 随机 start loading the rest of the list ([loadMore]): either is only right over all of it. 随机 starts
  /// from the video playing and keeps its order as pages come in.
  void setOrder(QueueOrder order) {
    if (order == _order) return;
    _order = order;
    _shuffled = order == QueueOrder.shuffle ? _shuffle() : null;
    notifyListeners();
    if (order != QueueOrder.forward) unawaited(loadMore());
  }

  /// The one playing first, so a pass from it reaches every video once.
  List<QueueItem> _shuffle() {
    final bvid = _playing;
    final playing = bvid == null ? null : itemOf(bvid);
    final rest = [
      for (final item in _source)
        if (item.bvid != bvid) item,
    ]..shuffle(_random);
    return [?playing, ...rest];
  }

  /// Videos that came in under 随机 go among the ones still to play, never before the one playing: nothing plays twice
  /// before the list is through.
  void _addShuffled(List<QueueItem> added) {
    final shuffled = _shuffled;
    if (shuffled == null) return;
    final after = shuffled.indexWhere((item) => item.bvid == _playing) + 1;
    for (final item in added) {
      shuffled.insert(after + _random.nextInt(shuffled.length - after + 1), item);
    }
  }

  /// The bvid of the video playing.
  String? get playing => _playing;

  void setPlaying(String? bvid) {
    if (bvid == _playing) return;
    _playing = bvid;
    notifyListeners();
  }

  /// The video [bvid], when the list loaded holds it.
  QueueItem? itemOf(String bvid) => _source.where((item) => item.bvid == bvid).firstOrNull;

  /// False while a page failed, whatever the list has left, so nothing asks by itself.
  bool get hasMore => _hasMore && !_failed;

  bool get loading => _loading;

  /// A page failed, so the list may hold more than is loaded; [retry] asks for it again.
  bool get failed => _failed;

  /// The last page added no row (all 已失效, or all known) while the list has more: paging that nobody asked for
  /// waits for the next [loadMore], so a run of such pages is never asked back to back.
  bool get stalled => _stalled && hasMore;

  /// Asks the failed page once more. For a tap only: nothing here asks again by itself.
  Future<void> retry() {
    if (!_failed || _disposed) return Future.value();
    _failed = false;
    return loadMore();
  }

  /// The next page of the list, added in source order; in 倒序 and 随机 the rest of it, [restPagesPerRun] pages at most,
  /// [pageGap] apart. An ask while one is on its way joins it; nothing once none is left or a page failed.
  Future<void> loadMore() => _startPaging(_order == QueueOrder.forward ? _Run.page : _Run.rest);

  Future<void> _startPaging(_Run run) {
    if (_paging case final paging?) return paging;
    if (!hasMore || _disposed) return Future.value();
    _loading = true;
    final paging = _paging = _run(run).whenComplete(() {
      _paging = null;
      _loading = false;
      if (_disposed) return;
      // 倒序 or 随机 picked while a page was on its way joined it; the rest is still to come.
      if (run != _Run.rest && _wantsRest) {
        unawaited(_startPaging(_Run.rest));
      } else {
        notifyListeners();
      }
    });
    notifyListeners();
    return paging;
  }

  /// Stops at a failure, at the list's end, and when the run has done its job: a rest run when the order goes back to
  /// 正序 (nothing then needs the rest), a run for the next video once a page added a row.
  Future<void> _run(_Run run) async {
    final most = run == _Run.page ? 1 : restPagesPerRun;
    for (var count = 0; count < most; count++) {
      if (_cooling case final cooling? when !cooling.isCompleted) {
        await cooling.future;
        if (!_goesOn(run)) return;
      }
      final added = await _loadPage();
      if (added == null || (run == _Run.untilRow && added > 0)) return;
      if (run != _Run.page) notifyListeners();
      if (!_goesOn(run)) return;
    }
  }

  bool _goesOn(_Run run) => !_disposed && hasMore && (run != _Run.rest || _order != QueueOrder.forward);

  bool get _wantsRest => _goesOn(_Run.rest);

  /// The rows the page added; null when it failed.
  Future<int?> _loadPage() async {
    final page = _pages + 1;
    final QueuePage answer;
    try {
      answer = await _loader!(page);
    } catch (error) {
      if (_disposed) return null;
      _cool();
      _failed = true;
      // A transport error's text carries the URL; any other error (a mapping's TypeError) is told by its type alone.
      final code = switch (error) {
        BiliAPIError(:final code) => code,
        BiliHTTPError(:final status) => status,
        _ => null,
      };
      _logger.warn(LogCategory.api, 'queue page failed', {
        'kind': kind.name,
        'page': page,
        'error': '${error.runtimeType}',
        'code': ?code,
      });
      return null;
    }
    if (_disposed) return null;
    // The list's end needs no wait: nothing can be asked after it.
    if (answer.hasMore) _cool();
    _pages = page;
    final known = {for (final item in _source) item.bvid};
    final added = [
      for (final item in answer.items)
        if (known.add(item.bvid)) item,
    ];
    _source.addAll(added);
    _hasMore = answer.hasMore;
    _stalled = added.isEmpty && _hasMore;
    _addShuffled(added);
    return added.length;
  }

  void _cool() {
    final cooling = _cooling = Completer<void>();
    _coolingTimer = _startTimer(pageGap, () {
      if (!cooling.isCompleted) cooling.complete();
    });
  }

  /// The video after the one playing is on a page not loaded yet: the one playing is the last loaded, in an order that
  /// runs on into the pages to come (倒序's last is the list's first, always loaded).
  bool get nextOnLaterPage =>
      hasMore && _order != QueueOrder.reverse && _playing != null && items.lastOrNull?.bvid == _playing;

  /// [next], once the page holding it is in: when [nextOnLaterPage], the paging on its way is waited for, then pages
  /// are asked until one adds a row ([restPagesPerRun] at most), so a run of 已失效 pages doesn't end the list early.
  Future<QueueItem?> fetchNext({bool loop = false}) async {
    if (nextOnLaterPage) {
      if (_paging case final joined?) await joined;
      if (nextOnLaterPage) await _startPaging(_Run.untilRow);
    }
    return next(loop: loop);
  }

  /// This queue as it stands, for a page that starts over on it (the small window's page brought back after its
  /// playback was let go, which disposes this one): its videos, order, paging and the one playing.
  PlayQueue copy() {
    final copy = PlayQueue(
      kind: kind,
      title: title,
      creator: creator,
      total: _total,
      items: _source,
      hasMore: _hasMore,
      loader: _loader,
      loadedPages: _pages,
      playing: _playing,
      random: _random,
      logger: _logger,
      startTimer: _startTimer,
    );
    copy
      .._order = _order
      .._failed = _failed
      .._stalled = _stalled;
    if (_shuffled case final shuffled?) copy._shuffled = List.of(shuffled);
    // This one's wait ends with its dispose; the copy waits a whole gap of its own, never less than what was left.
    if (_cooling case final cooling? when !cooling.isCompleted) copy._cool();
    return copy;
  }

  /// The video after the one playing in [order]; with [loop] the first follows the last, once the whole list is
  /// loaded (while pages are left, failed or not, the last loaded isn't the list's last). Null at the end, and when
  /// the one playing isn't in the list.
  QueueItem? next({bool loop = false}) => _step(1, loop: loop);

  /// The video before, in the same way: with [loop] the last comes before the first only over the whole list.
  QueueItem? previous({bool loop = false}) => _step(-1, loop: loop);

  QueueItem? _step(int by, {required bool loop}) {
    final list = items;
    final at = list.indexWhere((item) => item.bvid == _playing);
    if (at < 0 || list.isEmpty) return null;
    final to = at + by;
    if (to >= 0 && to < list.length) return list[to];
    if (!loop || list.length < 2 || _hasMore) return null;
    return list[to % list.length];
  }

  /// A page still on its way is dropped; a run waiting out its gap ends.
  @override
  void dispose() {
    _disposed = true;
    _coolingTimer?.cancel();
    if (_cooling case final cooling? when !cooling.isCompleted) cooling.complete();
    super.dispose();
  }
}

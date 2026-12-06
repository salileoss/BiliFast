import 'dart:async';
import 'dart:math' as math;

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:flutter/foundation.dart';

import '../home/feed_model.dart' show requestFailureMessage;
import '../video/queue/play_queue.dart';
import '../video/queue/queue_sources.dart';
import '../video/video_route.dart';
import 'watch_later_api.dart';

/// 稍后再看 (85, 86, 95, 96): the chosen chip and order, the list a page at a time, the edit mode's choice, and the
/// calls that change the list.
///
/// One list call is out at a time: changing the chip or the order while one is out lets it finish, drops its answer
/// and then asks once for the latest choice. A failure waits for 重试, so nothing loops against the account.
class WatchLaterModel extends ChangeNotifier {
  WatchLaterModel({required this.api, required this.isLoggedIn, required this.accountMid, Logger? logger})
    : _logger = logger ?? Logger.shared;

  static const copied = '复制成功';
  static const moved = '移动成功';

  final WatchLaterApi api;
  final bool Function() isLoggedIn;

  /// The account's mid, which 复制到 names; null while it isn't known.
  final int? Function() accountMid;
  final Logger _logger;

  WatchLaterFilter _filter = WatchLaterFilter.all;
  bool _oldestFirst = false;
  List<WatchLaterItem> _items = const [];

  /// How many of the server's rows the pages so far cover, counted in the list as the server now holds it. A removal
  /// moves the rows behind it up, so the next page asked is the one holding the first unseen row, and the rows it
  /// repeats drop out.
  int _covered = 0;

  /// Removal calls out, and the rows the server has taken out so far: a page answering across a removal can't tell
  /// whether the server cut it before or after.
  int _removing = 0;
  int _removedRows = 0;

  /// The server's count under the chip, as its last page said, less the rows removed since.
  int? _total;
  bool _hasMore = true;
  bool _loading = false;
  bool _refreshing = false;
  bool _loaded = false;
  bool _restartPending = false;

  /// The next call asks for page 1: the list started again, and the rows shown (kept through a pull) are the old ones.
  bool _fromTop = true;
  String? _error;
  bool _needsLogin = false;
  bool _editing = false;
  Set<int> _chosen = const {};

  /// Rows removed here: a page still in flight must not bring one back.
  final Set<int> _removed = {};

  /// Bumped whenever the list starts again, so an answer for the list before is dropped.
  int _generation = 0;
  bool _disposed = false;

  WatchLaterFilter get filter => _filter;
  bool get oldestFirst => _oldestFirst;
  List<WatchLaterItem> get items => _items;
  bool get hasMore => _hasMore;
  bool get loading => _loading;

  /// A pull to refresh is running; the rows shown stay until it answers.
  bool get refreshing => _refreshing;
  bool get loaded => _loaded;

  /// Why the next page (or, with no rows, the first) failed.
  String? get error => _error;
  bool get needsLogin => _needsLogin;
  bool get editing => _editing;
  Set<int> get chosen => _chosen;
  bool get allChosen => _items.isNotEmpty && _items.every((item) => _chosen.contains(item.aid));

  /// 管理, the sort and 播放全部 work only on a list with rows.
  bool get hasRows => _items.isNotEmpty;
  bool get canLoadMore => !_loading && _hasMore && !_needsLogin && _error == null && _loaded;

  Future<void> start() async {
    if (!isLoggedIn()) {
      _needsLogin = true;
      _notify();
      return;
    }
    _load();
  }

  void selectFilter(WatchLaterFilter filter) {
    if (_editing || filter == _filter) return;
    _filter = filter;
    _restart();
  }

  void toggleOrder() {
    if (_editing || !hasRows) return;
    _oldestFirst = !_oldestFirst;
    _restart();
  }

  void loadMore() {
    if (!canLoadMore) return;
    _load();
  }

  void retry() {
    if (_loading) return;
    _error = null;
    _load();
  }

  /// Starts over, as on pull to refresh, after a login and after 一键清除 or 移动到; the rows shown stay until the
  /// first page answers. A failure then keeps them and comes back as words for a toast.
  Future<String?> reload() {
    _needsLogin = false;
    _refreshing = _items.isNotEmpty;
    final done = Completer<String?>();
    _reloads.add(done);
    _restart(keepRows: true);
    return done.future;
  }

  final List<Completer<String?>> _reloads = [];

  void _restart({bool keepRows = false}) {
    _generation++;
    _fromTop = true;
    if (!keepRows) {
      _items = const [];
      _refreshing = false;
      _covered = 0;
      _total = null;
      _hasMore = true;
      _loaded = false;
    }
    _error = null;
    if (_loading) {
      _restartPending = true;
      _notify();
    } else {
      _load();
    }
  }

  void _load() {
    if (_loading) return;
    _loading = true;
    _error = null;
    _notify();
    final page = _fromTop ? 1 : _covered ~/ WatchLaterListPage.size + 1;
    unawaited(_fetch(_generation, _filter, _oldestFirst, page, replacing: _fromTop));
  }

  Future<void> _fetch(
    int generation,
    WatchLaterFilter filter,
    bool oldestFirst,
    int page, {
    required bool replacing,
  }) async {
    final removingAtAsk = _removing > 0;
    final removedAtAsk = _removedRows;
    try {
      final answer = await api.list(filter: filter, oldestFirst: oldestFirst, page: page);
      if (!_answered(generation)) return;
      final kept = replacing ? <WatchLaterItem>[] : [..._items];
      // A page asked again after a removal can hold new rows among ones already shown: each goes in after the shown
      // row before it in the page, or before the first shown one.
      final ahead = <WatchLaterItem>[];
      int? at;
      for (final item in answer.items) {
        final shown = kept.indexWhere((row) => row.aid == item.aid);
        if (shown >= 0) {
          kept.insertAll(shown, ahead);
          at = shown + ahead.length + 1;
          ahead.clear();
        } else if (_removed.contains(item.aid) || ahead.any((row) => row.aid == item.aid)) {
          continue;
        } else if (at == null) {
          ahead.add(item);
        } else {
          kept.insert(at++, item);
        }
      }
      kept.addAll(ahead);
      _items = kept;
      _total = answer.total;
      _fromTop = false;
      const size = WatchLaterListPage.size;
      final shifted = _removedRows - removedAtAsk;
      if (removingAtAsk || _removing > 0 || shifted > 0) {
        // The server may have cut this page before the removal, or after it, when the rows moving up past the page's
        // start went unseen. Asking again from its start, less the rows removed, covers both.
        _covered = math.max(0, (page - 1) * size - shifted);
        _hasMore = answer.hasMore || _covered < answer.total;
      } else {
        _covered = page * size;
        _hasMore = answer.hasMore;
      }
      _loaded = true;
      _refreshing = false;
      if (_editing) _chosen = _chosen.where((aid) => _items.any((item) => item.aid == aid)).toSet();
      _finishReloads(null);
    } catch (error) {
      if (!_answered(generation)) return;
      _logger.warn(LogCategory.ui, 'watch later failed', {'error': '${error.runtimeType}'});
      _refreshing = false;
      if (error is BiliError && error.needsLogin) {
        _loggedOut();
        _finishReloads(null);
      } else {
        final message = requestFailureMessage(error);
        if (replacing && _items.isNotEmpty && _reloads.isNotEmpty) {
          // A pull to refresh that failed keeps the rows, and paging goes on from where they end.
          _fromTop = false;
          _finishReloads(message);
        } else {
          if (replacing) _items = const [];
          _error = message;
          _finishReloads(null);
        }
      }
    }
    _notify();
  }

  void _finishReloads(String? message) {
    for (final done in _reloads) {
      done.complete(message);
    }
    _reloads.clear();
  }

  /// Ends the call that was out, and says whether its answer belongs to the list shown. When the list started again
  /// meanwhile, the answer is dropped and the new list's first page asked for.
  bool _answered(int generation) {
    if (_disposed) return false;
    _loading = false;
    if (generation == _generation) return true;
    if (_restartPending) {
      _restartPending = false;
      _load();
    }
    return false;
  }

  void signOut() {
    _generation++;
    _loading = false;
    _restartPending = false;
    _removed.clear();
    _loggedOut();
    _finishReloads(null);
    _notify();
  }

  void _loggedOut() {
    _needsLogin = true;
    _items = const [];
    _fromTop = true;
    _covered = 0;
    _total = null;
    _hasMore = true;
    _loaded = false;
    _error = null;
    _editing = false;
    _chosen = const {};
  }

  void setEditing(bool on) {
    if (on && !hasRows) return;
    _editing = on;
    _chosen = const {};
    _notify();
  }

  void toggleChosen(WatchLaterItem item) {
    if (!_editing) return;
    final next = {..._chosen};
    if (!next.remove(item.aid)) next.add(item.aid);
    _chosen = next;
    _notify();
  }

  /// 全选: every row loaded so far, or none once they all are.
  void toggleAll() {
    if (!_editing) return;
    _chosen = allChosen ? const {} : {for (final item in _items) item.aid};
    _notify();
  }

  void clearChoice() {
    _chosen = const {};
    _notify();
  }

  /// ⋮'s 删除: the row goes at once; if the call fails it comes back where it was and the words for a toast are
  /// returned (null on success).
  Future<String?> remove(WatchLaterItem item) => _removeAll([item]);

  /// The edit bar's 删除: the chosen rows in one call, leaving edit mode.
  Future<String?> removeChosen() {
    final rows = [
      for (final item in _items)
        if (_chosen.contains(item.aid)) item,
    ];
    if (rows.isEmpty) return Future.value();
    _editing = false;
    _chosen = const {};
    return _removeAll(rows);
  }

  Future<String?> _removeAll(List<WatchLaterItem> rows) async {
    final before = _items;
    final aids = {for (final item in rows) item.aid};
    if (!before.any((item) => aids.contains(item.aid))) return null;
    _items = [
      for (final item in before)
        if (!aids.contains(item.aid)) item,
    ];
    _removed.addAll(aids);
    _removing++;
    _notify();
    try {
      await api.remove(aids: aids.toList());
      _removedOnServer(aids.length);
      return null;
    } catch (error) {
      _logger.warn(LogCategory.ui, 'watch later remove failed', {'error': '${error.runtimeType}'});
      _removed.removeAll(aids);
      if (_disposed) return null;
      if (error is BiliError && error.needsLogin) {
        _generation++;
        _loading = false;
        _loggedOut();
        _notify();
        return null;
      }
      final restored = [..._items];
      for (final item in rows) {
        if (restored.any((row) => row.aid == item.aid)) continue;
        final at = before.indexWhere((row) => row.aid == item.aid);
        final after = before.skip(at + 1).map((row) => row.aid).toSet();
        final index = restored.indexWhere((row) => after.contains(row.aid));
        restored.insert(index < 0 ? restored.length : index, item);
      }
      _items = restored;
      _notify();
      return requestFailureMessage(error);
    } finally {
      _removing--;
    }
  }

  void _removedOnServer(int rows) {
    _removedRows += rows;
    _covered = math.max(0, _covered - rows);
    if (_total case final total?) _total = math.max(0, total - rows);
  }

  /// 一键清除: the server clears, then the list starts over. Returns the words for a toast on failure.
  Future<String?> clear(WatchLaterClean kind) async {
    try {
      await api.clear(kind);
    } catch (error) {
      _logger.warn(LogCategory.ui, 'watch later clear failed', {'error': '${error.runtimeType}'});
      if (error is BiliError && error.needsLogin && !_disposed) {
        signOut();
        return null;
      }
      return requestFailureMessage(error);
    }
    if (!_disposed) unawaited(reload());
    return null;
  }

  /// 复制到 or 移动到 [folder] with the chosen rows. On success edit mode ends, moved rows leave and the list starts
  /// over. Returns the words for a toast, or null when a -101 turned the list to its login state.
  Future<String?> sendChosen(FavFolder folder, {required bool move}) async {
    final aids = [
      for (final item in _items)
        if (_chosen.contains(item.aid)) item.aid,
    ];
    if (aids.isEmpty) return requestFailureMessage(StateError('nothing chosen'));
    if (move) _removing++;
    try {
      if (move) {
        await api.moveToFolder(aids: aids, folderId: folder.id);
      } else {
        final mid = accountMid();
        if (mid == null) throw const BiliError.api(code: -101, message: '账号未登录');
        await api.copyToFolder(aids: aids, folderId: folder.id, mid: mid);
      }
    } catch (error) {
      _logger.warn(LogCategory.ui, 'watch later ${move ? 'move' : 'copy'} failed', {'error': '${error.runtimeType}'});
      if (error is BiliError && error.needsLogin) {
        if (!_disposed) signOut();
        return null;
      }
      return requestFailureMessage(error);
    } finally {
      if (move) _removing--;
    }
    if (_disposed) return move ? moved : copied;
    if (move) {
      _items = [
        for (final item in _items)
          if (!aids.contains(item.aid)) item,
      ];
      _removed.addAll(aids);
      _removedOnServer(aids.length);
    }
    _editing = false;
    _chosen = const {};
    unawaited(reload());
    return move ? moved : copied;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _finishReloads(null);
    super.dispose();
  }

  /// 播放全部's queue (304): the rows shown, under the chip and in the order shown, [playing] among them, then the
  /// list's pages after them, asked as this list's own.
  PlayQueue queueFrom(WatchLaterItem playing) => watchLaterQueue(
    api: api,
    filter: _filter,
    oldestFirst: _oldestFirst,
    items: [for (final item in _items) queueItemOfWatchLater(item)],
    total: math.max(_total ?? 0, _items.length),
    hasMore: _hasMore && _loaded,
    // The page this list would ask next; rows it repeats after a removal drop out as already listed.
    loadedPages: _covered ~/ WatchLaterListPage.size,
    playing: playing.bvid,
  );

  /// Opens at the progress, as 历史记录's rows do; a finished video (-1) starts from the beginning. With a [queue] the
  /// page plays on through it.
  static VideoRoute route(WatchLaterItem item, {PlayQueue? queue}) => VideoRoute(
    bvid: item.bvid,
    cid: item.cid == 0 ? null : item.cid,
    start: item.progress < 0 ? 0 : item.progress.toDouble(),
    title: item.title,
    cover: item.cover.isEmpty ? null : item.cover,
    queue: queue,
  );

  /// `00:01 / 06:52` once started, 已看完 at the end, else the length.
  static String progressLabel(WatchLaterItem item) {
    if (item.progress < 0) return '已看完';
    if (item.progress == 0) return _clock(item.duration);
    return '${_clock(item.progress)} / ${_clock(item.duration)}';
  }

  static String _clock(int seconds) {
    final total = seconds < 0 ? 0 : seconds;
    final h = total ~/ 3600, m = total % 3600 ~/ 60, s = total % 60;
    return h > 0 ? '${_two(h)}:${_two(m)}:${_two(s)}' : '${_two(m)}:${_two(s)}';
  }

  static String _two(int n) => n < 10 ? '0$n' : '$n';
}

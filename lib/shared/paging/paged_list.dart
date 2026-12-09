import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:flutter/foundation.dart';

import '../request_failure.dart';

/// A page of a list and where the next starts; [next] is null at the end.
final class PageChunk<T> {
  const PageChunk(this.items, {this.next});

  final List<T> items;
  final Object? next;
}

/// The page after [after] (null for the first).
typedef PageFetch<T> = Future<PageChunk<T>> Function(Object? after);

/// A page's calls, one after another: two lists on one page never have calls out at the same time.
class PagedCalls {
  Future<void> _last = Future<void>.value();

  Future<R> run<R>(Future<R> Function() call) {
    final result = _last.then((_) => call());
    _last = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }
}

/// Where a [PagedList] stands. A pull over rows on screen is [PagedList.refreshing] beside it, not a phase.
enum PagedPhase {
  /// Nothing asked yet.
  idle,

  /// The first page is out and no rows are on screen: the page's loading TV.
  loadingFirst,

  /// The first page failed: [PagedList.error] says why, and 重试 asks again.
  firstFailed,

  /// Logged out, or Bilibili answered -101: the page shows its 登录 and nothing asks until [PagedList.refresh].
  needsLogin,

  /// Rows on screen, more to come, nothing out.
  ready,

  /// The next page is out: the small spinner under the rows.
  loadingMore,

  /// The next page failed: [PagedList.error] says why; nothing asks again until 重试.
  moreFailed,

  /// No more pages. With no rows, the list is empty.
  ended,
}

/// One paged list: its rows, where the next page starts, and the call out.
///
/// It drops a row whose id is already listed; stops as a failed page once [emptyPagesAllowed] pages in a row add
/// nothing yet still point on, so a server answering the same page can't keep it asking, and 重试 asks on from there;
/// has one call out at a time; keeps the rows on screen through a refresh until it answers; turns a -101 into
/// [PagedPhase.needsLogin] rather than an error whose 重试 asks again; drops an answer that lands after a refresh, a
/// reset or a sign-out; and keeps a removed row out of every page that answers after its removal. A failure is logged
/// by its kind and code only.
///
/// A list gives it a fetch and an id and keeps only what is its own (sections, counts, its server calls) outside.
class PagedList<T> extends ChangeNotifier {
  PagedList({
    required this.name,
    required this.fetch,
    required this.idOf,
    this.calls,
    this.emptyPagesAllowed = 1,
    this.isLoggedIn,
    Logger? logger,
  }) : assert(emptyPagesAllowed >= 1),
       _logger = logger ?? Logger.shared,
       _calls = calls ?? PagedCalls();

  /// The list's name in the log.
  final String name;
  final PageFetch<T> fetch;

  /// A row's identity; rows with equal ids are one row.
  final Object Function(T item) idOf;

  /// Shared with the page's other lists, when they must not call at once.
  final PagedCalls? calls;

  /// Pages in a row that may add no new row before the list stops for 重试. A load more asks that many pages at most,
  /// one after another, until one adds a row.
  final int emptyPagesAllowed;

  /// Checked before the first page and before a refresh from [PagedPhase.needsLogin]: false shows the 登录 without
  /// asking Bilibili. Null for a list that needs no login.
  final bool Function()? isLoggedIn;

  final Logger _logger;

  /// [calls], or the list's own, so a refresh waits for a page already out.
  final PagedCalls _calls;

  List<T> _items = const [];
  PagedPhase _phase = PagedPhase.idle;
  String? _error;
  bool _refreshing = false;

  /// Where the next page starts; in [PagedPhase.firstFailed], where 重试 asks on after pages that only repeated rows.
  Object? _next;

  /// Pages in a row that added nothing, kept past a failed load more so its 重试 doesn't start the count again.
  int _emptyInRow = 0;

  /// The first page's load while [PagedPhase.loadingFirst], which a refresh then waits for.
  Future<String?>? _firstLoad;

  /// The ids [remove] keeps out of later pages, each with the token its put-back callbacks hold.
  final Map<Object, Object> _excluded = {};

  /// The rows [remove] took off the list, by id, with the index each had.
  final Map<Object, (T, int)> _taken = {};

  /// Bumped by a refresh, a reset, a sign-out and dispose: an answer to a call made before changes nothing.
  int _generation = 0;
  bool _disposed = false;

  List<T> get items => _items;

  PagedPhase get phase => _phase;

  /// Why the last call failed, in the user's words; set in [PagedPhase.firstFailed] and [PagedPhase.moreFailed].
  String? get error => _error;

  /// A pull is out: [phase] is unchanged meanwhile, and the rows stay on screen until it answers.
  bool get refreshing => _refreshing;

  /// The first page has answered.
  bool get loaded => switch (_phase) {
    PagedPhase.ready || PagedPhase.loadingMore || PagedPhase.moreFailed || PagedPhase.ended => true,
    PagedPhase.idle || PagedPhase.loadingFirst || PagedPhase.firstFailed || PagedPhase.needsLogin => false,
  };

  /// The small spinner under the rows: the next page is out.
  bool get loadingMore => _phase == PagedPhase.loadingMore;

  /// The words under the rows after a failed next page or when a rolled-back removal restores rows after a failed pull.
  String? get moreError =>
      !_refreshing && (_phase == PagedPhase.moreFailed || (_phase == PagedPhase.firstFailed && _items.isNotEmpty))
      ? _error
      : null;

  /// [loadMore] would ask: [PagedPhase.ready] and no pull out.
  bool get canLoadMore => _phase == PagedPhase.ready && !_refreshing && !_disposed;

  /// The first page, once.
  Future<void> start() async {
    if (_disposed || _phase != PagedPhase.idle) return;
    await _first();
  }

  /// The next page, when [canLoadMore].
  Future<void> loadMore() async {
    if (!canLoadMore) return;
    await _more();
  }

  /// 重试: the first page again after [PagedPhase.firstFailed], the next after [PagedPhase.moreFailed]; after pages
  /// that only repeated rows, the page they pointed on to.
  Future<void> retry() async {
    if (_disposed || _refreshing) return;
    if (_phase == PagedPhase.firstFailed) {
      await _first(from: _next);
    } else if (_phase == PagedPhase.moreFailed) {
      await _more();
    }
  }

  /// The first page again, put in place of the rows once it answers; a load more out meanwhile lands nowhere and its
  /// spinner goes. With rows on screen a failure keeps them and comes back as words for a toast (null otherwise); with
  /// none, the list shows it. From [PagedPhase.idle] or [PagedPhase.needsLogin] it is the first page, in
  /// [PagedPhase.loadingFirst] with no pull, unless [isLoggedIn] says no; in [PagedPhase.loadingFirst] it waits for the
  /// first page already out.
  Future<String?> refresh() async {
    if (_disposed) return null;
    if (_phase == PagedPhase.idle || _phase == PagedPhase.needsLogin) {
      await _first();
      return null;
    }
    if (_phase == PagedPhase.loadingFirst) {
      await _firstLoad;
      return null;
    }
    _generation += 1;
    _change(() {
      _refreshing = true;
      if (_phase == PagedPhase.loadingMore) _phase = PagedPhase.ready;
    });
    return _load(first: true, pull: true);
  }

  /// Back to [PagedPhase.idle] with nothing kept, for another account.
  void reset() {
    _generation += 1;
    _change(() {
      _items = const [];
      _phase = PagedPhase.idle;
      _error = null;
      _refreshing = false;
      _next = null;
      _emptyInRow = 0;
      _excluded.clear();
      _taken.clear();
    });
  }

  /// The account left: its rows go at once, a page out lands nowhere, and [PagedPhase.needsLogin] holds until
  /// [refresh].
  void signOut() {
    _generation += 1;
    _change(_loggedOut);
  }

  /// Takes the row off at once and keeps its id out of every page that answers later, until the returned callback runs
  /// or the list is reset or signed out. The callback puts the row back, for a removal the server refused: at the
  /// index [backAt] gives for the rows as they are then, or else where it was.
  VoidCallback remove(Object id, {int Function(T item, List<T> rows)? backAt}) {
    final token = _excluded[id] ??= Object();
    final index = _items.indexWhere((item) => idOf(item) == id);
    if (index >= 0) {
      _taken[id] = (_items[index], index);
      _change(() => _items = [..._items]..removeAt(index));
    }
    return () => _putBack(id, token, backAt);
  }

  void update(Object id, T Function(T item) change) {
    final index = _items.indexWhere((item) => idOf(item) == id);
    if (index < 0) return;
    _change(() => _items = [..._items]..[index] = change(_items[index]));
  }

  void _putBack(Object id, Object token, int Function(T item, List<T> rows)? backAt) {
    if (_disposed || !identical(_excluded[id], token)) return;
    _excluded.remove(id);
    final taken = _taken.remove(id);
    if (taken == null || _items.any((item) => idOf(item) == id)) return;
    final (item, index) = taken;
    final at = backAt?.call(item, _items) ?? index;
    _change(() => _items = [..._items]..insert(at.clamp(0, _items.length), item));
  }

  /// The first page, or the page at [from] that pages repeating rows pointed on to.
  Future<void> _first({Object? from}) async {
    if (isLoggedIn?.call() == false) {
      _change(_loggedOut);
      return;
    }
    _change(() {
      _phase = PagedPhase.loadingFirst;
      _error = null;
    });
    await (_firstLoad = _load(first: true, pull: false, from: from));
  }

  Future<void> _more() async {
    _change(() {
      _phase = PagedPhase.loadingMore;
      _error = null;
    });
    await _load(first: false, pull: false);
  }

  /// The first page (or the one at [from]) or the next, then the ones after it while each adds no row, up to
  /// [emptyPagesAllowed] in a row.
  Future<String?> _load({required bool first, required bool pull, Object? from}) async {
    final generation = _generation;
    var after = first ? from : _next;
    var empty = first ? 0 : _emptyInRow;
    try {
      while (true) {
        final asked = after;
        // A call queued behind another that a refresh or reset has since made pointless is never sent.
        final chunk = await _calls.run(() async => _current(generation) ? await fetch(asked) : null);
        if (chunk == null || !_current(generation)) return null;
        // Against the rows and removals as they are now, not as they were when the call went out.
        final seen = <Object>{
          if (!first)
            for (final item in _items) idOf(item),
          ..._excluded.keys,
        };
        final added = [
          for (final item in chunk.items)
            if (seen.add(idOf(item))) item,
        ];
        after = chunk.next;
        empty = added.isEmpty ? empty + 1 : 0;
        if (added.isEmpty && after != null) {
          if (empty < emptyPagesAllowed) continue;
          // The server keeps pointing on to pages of rows already listed: stop until 重试, which asks on from there.
          _logger.warn(LogCategory.api, 'paged list failed', {
            'list': name,
            'page': asked == null ? 'first' : 'later',
            'error': 'pages repeat listed rows',
          });
          return _failed(requestFailureMessage(StateError('pages repeat listed rows')), first, pull, after, 0);
        }
        _change(() {
          if (first) {
            _items = added;
          } else if (added.isNotEmpty) {
            _items = [..._items, ...added];
          }
          _next = after;
          _emptyInRow = 0;
          _phase = after == null ? PagedPhase.ended : PagedPhase.ready;
          _error = null;
          _refreshing = false;
        });
        return null;
      }
    } catch (error) {
      _logger.warn(LogCategory.api, 'paged list failed', {
        'list': name,
        'page': after == null ? 'first' : 'later',
        ...failureLogFields(error),
      });
      if (!_current(generation)) return null;
      if (error is BiliError && error.needsLogin) {
        _change(_loggedOut);
        return null;
      }
      return _failed(requestFailureMessage(error), first, pull, after, first ? 0 : empty);
    }
  }

  /// Shows a failure: as words for a toast over the rows on a pull, else as [PagedPhase.firstFailed] or
  /// [PagedPhase.moreFailed] with [next] and [empty] kept for 重试.
  String? _failed(String message, bool first, bool pull, Object? next, int empty) {
    if (pull && _items.isNotEmpty) {
      _change(() => _refreshing = false);
      return message;
    }
    _change(() {
      _next = next;
      _emptyInRow = empty;
      _phase = first ? PagedPhase.firstFailed : PagedPhase.moreFailed;
      _error = message;
      _refreshing = false;
    });
    return null;
  }

  bool _current(int generation) => !_disposed && generation == _generation;

  void _loggedOut() {
    _items = const [];
    _phase = PagedPhase.needsLogin;
    _error = null;
    _refreshing = false;
    _next = null;
    _emptyInRow = 0;
    _excluded.clear();
    _taken.clear();
  }

  /// Runs [change] and tells the listeners if the rows, the phase, the error or the pull changed.
  void _change(void Function() change) {
    final items = _items, phase = _phase, error = _error, refreshing = _refreshing;
    change();
    final sameItems = identical(items, _items) || (items.isEmpty && _items.isEmpty);
    if (_disposed || (sameItems && phase == _phase && error == _error && refreshing == _refreshing)) return;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation += 1;
    super.dispose();
  }
}

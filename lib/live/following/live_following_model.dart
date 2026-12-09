import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';

import '../../shared/paging/paged_list.dart';
import '../live_api.dart';

/// 206's followed rooms live now, a page at a time, and the 人正在直播 count the answers give.
class LiveFollowingModel {
  LiveFollowingModel({required this._api, this._isLoggedIn, this._logger});

  final LiveApi _api;

  /// False shows the 登录 without asking Bilibili.
  final bool Function()? _isLoggedIn;
  final Logger? _logger;

  late final list = PagedList<LiveCard>(
    name: 'live following',
    fetch: _page,
    idOf: (card) => card.roomId,
    isLoggedIn: _isLoggedIn,
    logger: _logger,
  );

  /// 人正在直播's count: the answer's, else the rooms shown.
  int get total => _total > 0 ? _total : list.items.length;
  int _total = 0;

  /// A page 1 has answered for this account: the count stays up through a failed pull over no rooms and its 重试.
  bool get answered => _answered && list.phase != PagedPhase.needsLogin;
  bool _answered = false;

  /// Bumped by a refresh and a sign-out, so a page sent before can't set the count.
  int _generation = 0;

  void start() => unawaited(list.start());

  /// Page 1 again in place of the list; with rooms on screen a failure comes back for a toast.
  Future<String?> refresh() {
    // A pull during the first load joins the page already out, which must still set the count.
    if (list.phase != PagedPhase.loadingFirst) _generation += 1;
    if (list.phase == PagedPhase.needsLogin) _answered = false;
    return list.refresh();
  }

  /// The account left: the rooms and the count go, and the 登录 holds until [refresh].
  void signOut() {
    _generation += 1;
    _answered = false;
    _total = 0;
    list.signOut();
  }

  void dispose() => list.dispose();

  Future<PageChunk<LiveCard>> _page(Object? after) async {
    final generation = _generation;
    final page = after as int? ?? 1;
    final answer = await _api.following(page: page);
    if (generation == _generation) {
      if (page == 1 || answer.total > 0) _total = answer.total;
      if (page == 1) _answered = true;
    }
    return PageChunk(answer.cards, next: answer.hasMore ? page + 1 : null);
  }
}

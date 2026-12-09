import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:flutter/widgets.dart';

import '../../app/app_environment.dart';
import '../../app/app_scope.dart';
import '../../comments/comments_tab.dart' show CommentListFooter;
import '../../shared/loading_tv.dart';
import '../../shared/menu.dart' show PressHighlight;
import '../../shared/paging/near_end.dart';
import '../../shared/paging/paged_list.dart';
import '../../shared/remote_image.dart';
import '../../shared/theme.dart';
import '../../shared/toast.dart';
import '../../space/follow_book.dart';
import '../../space/uploader_tap.dart';
import '../../video/actions/actions_model.dart' show ActionsModel;
import '../card/dynamic_open.dart';
import '../dynamic_api.dart';
import 'post_author.dart';

/// A post's 赞和转发 as a paged list: rows known by [DynamicReaction.key], the next page from the answer's offset.
/// Bilibili answers a logged-out ask with an empty last page, so while [isLoggedIn] says no the list shows its 登录
/// without asking.
PagedList<DynamicReaction> postReactionsList(
  DynamicApi api,
  String id, {
  PagedCalls? calls,
  bool Function()? isLoggedIn,
  Logger? logger,
}) {
  final log = logger ?? Logger.shared;
  return PagedList<DynamicReaction>(
    name: 'post reactions',
    calls: calls,
    isLoggedIn: isLoggedIn,
    logger: log,
    idOf: (reaction) => reaction.key,
    fetch: (after) async {
      final page = await api.reactions(id, offset: after as String?);
      if (page.skipped > 0) log.warn(LogCategory.api, 'post reactions skipped', {'skipped': page.skipped});
      final more = page.hasMore && page.offset.isNotEmpty;
      return PageChunk(page.items, next: more ? page.offset : null);
    },
  );
}

/// The 关注 calls out from the 赞和转发, each with what its box shows until it answers. The page keeps it, so a call
/// still out when the list slides away shows, and holds its presses, when the list comes back.
class PostReactionFollows extends ChangeNotifier {
  final _out = <int, bool>{};
  bool _disposed = false;

  /// What [mid]'s box shows while a call is out, null with none.
  bool? out(int mid) => _out[mid];

  /// False, changing nothing, when a call for [mid] is already out.
  bool send(int mid, {required bool on}) {
    if (_out.containsKey(mid)) return false;
    _out[mid] = on;
    notifyListeners();
    return true;
  }

  void answered(int mid) {
    if (_out.remove(mid) != null && !_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// [list] asks for its next page as the end of the view [NearEnd.listen] wraps nears.
NearEnd postReactionsPaging(PagedList<DynamicReaction> list) =>
    NearEnd(canAsk: () => list.canLoadMore, ask: list.loadMore, rows: () => list.items.length);

/// 赞和转发 (306), the post page's second list: the TV over its first page, then a row for each 赞 and 转发 with
/// + 关注, and under them the small spinner or 重试. Asks for its first page once it first shows. Its scroll
/// view takes the page's primary controller.
class PostReactionsView extends StatefulWidget {
  const PostReactionsView({
    super.key,
    required this.list,
    required this.paging,
    required this.follows,
    required this.onLogin,
  });

  final PagedList<DynamicReaction> list;
  final NearEnd paging;
  final PostReactionFollows follows;

  /// The page's login, for 登录, a logged-out + 关注 and a call Bilibili answered -101.
  final VoidCallback onLogin;

  @override
  State<PostReactionsView> createState() => _PostReactionsViewState();
}

class _PostReactionsViewState extends State<PostReactionsView> {
  FollowBook? _follows;

  @override
  void initState() {
    super.initState();
    widget.list.addListener(_changed);
    widget.follows.addListener(_followsChanged);
    // Starting notifies, which mustn't happen while the page builds this.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(widget.list.start());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final follows = AppScope.of(context).follows;
    if (identical(follows, _follows)) return;
    _follows?.removeListener(_followsChanged);
    _follows = follows..addListener(_followsChanged);
  }

  @override
  void didUpdateWidget(PostReactionsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.list, widget.list)) {
      oldWidget.list.removeListener(_changed);
      widget.list.addListener(_changed);
    }
    if (!identical(oldWidget.follows, widget.follows)) {
      oldWidget.follows.removeListener(_followsChanged);
      widget.follows.addListener(_followsChanged);
    }
  }

  @override
  void dispose() {
    widget.list.removeListener(_changed);
    widget.follows.removeListener(_followsChanged);
    _follows?.removeListener(_followsChanged);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    setState(() {});
    widget.paging.check();
  }

  void _followsChanged() {
    if (mounted) setState(() {});
  }

  /// Its press still out, else a change Bilibili took on any page this run, else what the list said.
  bool _following(DynamicReaction reaction) =>
      widget.follows.out(reaction.mid) ?? _follows?.following(reaction.mid) ?? reaction.attend == 2;

  /// Logged out it asks for a login and changes nothing; otherwise the box turns at once and turns back if Bilibili
  /// refuses, with a toast, or with the login for a -101. Once Bilibili takes it, every page showing the person is
  /// told.
  Future<void> _follow(DynamicReaction reaction) async {
    final services = AppScope.of(context);
    final login = widget.onLogin;
    if (services.environment.account case LoggedOut() || LoginExpired()) {
      login();
      return;
    }
    final follows = widget.follows;
    final mid = reaction.mid;
    final on = !_following(reaction);
    if (!follows.send(mid, on: on)) return;
    try {
      await services.pageApi.follow(mid: mid, on: on);
      services.follows.changed(mid, following: on);
    } catch (error) {
      if (error is BiliError && error.needsLogin) {
        login();
        return;
      }
      Logger.shared.warn(LogCategory.ui, 'reaction follow failed', {'error': _reason(error)});
      if (mounted) showToast(context, ActionsModel.failureMessage(error));
    } finally {
      follows.answered(mid);
    }
  }

  static String _reason(Object error) => switch (error) {
    BiliHTTPError(:final status) => 'http $status',
    BiliAPIError(:final code) => 'api $code',
    _ => '${error.runtimeType}',
  };

  void _open(DynamicReaction reaction) =>
      unawaited(DynamicOpen.space(context, UploaderRef(mid: reaction.mid, name: reaction.name, face: reaction.face)));

  @override
  Widget build(BuildContext context) {
    final list = widget.list;
    final items = list.items;
    return ColoredBox(
      color: DynamicReactionsTheme.row,
      child: widget.paging.listen(
        CustomScrollView(
          key: const PageStorageKey('post-reactions-list'),
          primary: true,
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            if (items.isEmpty)
              SliverFillRemaining(hasScrollBody: false, child: _state(list))
            else ...[
              SliverFixedExtentList.builder(
                itemExtent: DynamicReactionsTheme.rowHeight,
                itemCount: items.length,
                itemBuilder: (context, index) {
                  final reaction = items[index];
                  return PostReactionRow(
                    key: ValueKey('post-reaction-${reaction.mid}-${reaction.kind.name}'),
                    reaction: reaction,
                    following: _following(reaction),
                    onOpen: () => _open(reaction),
                    onFollow: () => unawaited(_follow(reaction)),
                  );
                },
              ),
              SliverToBoxAdapter(child: _footer(list)),
            ],
          ],
        ),
      ),
    );
  }

  /// In place of the rows.
  Widget _state(PagedList<DynamicReaction> list) => switch (list.phase) {
    PagedPhase.needsLogin => Center(child: PostReactionsLogin(onTap: widget.onLogin)),
    PagedPhase.firstFailed => Align(
      alignment: Alignment.topCenter,
      child: CommentListFooter(
        key: const ValueKey('post-reactions-failed'),
        loading: false,
        error: list.error ?? '',
        isEnd: false,
        isEmpty: true,
        onRetry: () => unawaited(list.retry()),
      ),
    ),
    PagedPhase.ended => const Align(alignment: Alignment.topCenter, child: PostReactionsEmpty()),
    _ => const Center(child: LoadingTvState(key: ValueKey('post-reactions-loading'))),
  };

  Widget _footer(PagedList<DynamicReaction> list) => switch (list.phase) {
    PagedPhase.ended => const PostReactionsEnd(),
    PagedPhase.moreFailed => CommentListFooter(
      key: const ValueKey('post-reactions-more-failed'),
      loading: false,
      error: list.error ?? '',
      isEnd: false,
      isEmpty: false,
      onRetry: () => unawaited(list.retry()),
    ),
    _ => CommentListFooter(
      key: const ValueKey('post-reactions-more'),
      loading: list.phase == PagedPhase.loadingMore,
      error: null,
      isEnd: false,
      isEmpty: false,
      onRetry: () {},
    ),
  };
}

/// Under the last row once there are no more: nothing, as 306's list ends on its last row.
class PostReactionsEnd extends StatelessWidget {
  const PostReactionsEnd({super.key = const ValueKey('post-reactions-end')});

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

/// A post nobody has liked or forwarded, in the comment list's empty look.
class PostReactionsEmpty extends StatelessWidget {
  const PostReactionsEmpty({super.key = const ValueKey('post-reactions-empty')});

  @override
  Widget build(BuildContext context) => _FooterWords('还没有人赞和转发', padding: CommentListTheme.emptyPadding);
}

/// Bilibili wants a login first: 登录 opens it.
class PostReactionsLogin extends StatelessWidget {
  const PostReactionsLogin({super.key = const ValueKey('post-reactions-login'), required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: '登录后查看',
    onTap: onTap,
    excludeSemantics: true,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: CommentListTheme.emptyPadding),
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(text: '登录', style: _footerStyle(CommentListTheme.retryAction)),
              TextSpan(text: '后查看', style: _footerStyle(CommentListTheme.footerInk)),
            ],
          ),
          textAlign: TextAlign.center,
        ),
      ),
    ),
  );
}

/// The comment list's footer words.
TextStyle _footerStyle(Color color) => TextStyle(
  fontFamily: BiliFonts.family,
  fontSize: CommentListTheme.footerText,
  color: color,
  height: CommentListTheme.footerLine / CommentListTheme.footerText,
  leadingDistribution: TextLeadingDistribution.even,
  letterSpacing: 0,
);

class _FooterWords extends StatelessWidget {
  const _FooterWords(this.words, {required this.padding});

  final String words;
  final double padding;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.symmetric(vertical: padding),
    child: Text(words, textAlign: TextAlign.center, style: _footerStyle(CommentListTheme.footerInk)),
  );
}

/// One 赞 or 转发 (306): the face, the name with 赞了 or 转发了 after it, and + 关注 at the right. A tap on the row
/// opens the person's space.
class PostReactionRow extends StatelessWidget {
  const PostReactionRow({
    super.key,
    required this.reaction,
    required this.following,
    required this.onOpen,
    required this.onFollow,
  });

  final DynamicReaction reaction;
  final bool following;
  final VoidCallback onOpen;
  final VoidCallback onFollow;

  static String verb(DynamicReactionKind kind) => switch (kind) {
    DynamicReactionKind.like => '赞了',
    DynamicReactionKind.forward => '转发了',
  };

  @override
  Widget build(BuildContext context) {
    const face = DynamicReactionsTheme.face;
    const textLeft = DynamicReactionsTheme.gutter + face + DynamicReactionsTheme.nameGap;
    const textRight =
        DynamicReactionsTheme.gutter + DynamicReactionsTheme.followWidth + DynamicReactionsTheme.followGap;
    final nameStyle = postStyle(
      DynamicReactionsTheme.nameText,
      DynamicReactionsTheme.nameInk,
      line: DynamicReactionsTheme.nameLine,
      weight: DynamicReactionsTheme.nameWeight,
    );
    final verbStyle = postStyle(
      DynamicReactionsTheme.verbText,
      DynamicReactionsTheme.verbInk,
      line: DynamicReactionsTheme.nameLine,
    ).copyWith(letterSpacing: DynamicReactionsTheme.verbTracking);
    final action = verb(reaction.kind);
    return ColoredBox(
      color: DynamicReactionsTheme.row,
      child: Stack(
        children: [
          Positioned.fill(
            child: Semantics(
              button: true,
              label: '${reaction.name}$action',
              onTap: onOpen,
              excludeSemantics: true,
              child: PressHighlight(onTap: onOpen, child: const SizedBox.expand()),
            ),
          ),
          Positioned(
            left: DynamicReactionsTheme.gutter,
            top: (DynamicReactionsTheme.rowHeight - face) / 2,
            width: face,
            height: face,
            child: IgnorePointer(
              child: ClipOval(
                key: const ValueKey('post-reaction-face'),
                child: RemoteImage.avatar(reaction.face, size: const Size.square(face)),
              ),
            ),
          ),
          Positioned(
            left: textLeft,
            right: textRight,
            top: 0,
            bottom: 0,
            child: IgnorePointer(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      reaction.name,
                      key: const ValueKey('post-reaction-name'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: nameStyle,
                      strutStyle: BiliFonts.strut(nameStyle),
                    ),
                  ),
                  const SizedBox(width: DynamicReactionsTheme.verbGap),
                  Text(
                    action,
                    key: const ValueKey('post-reaction-verb'),
                    maxLines: 1,
                    softWrap: false,
                    style: verbStyle,
                    strutStyle: BiliFonts.strut(verbStyle),
                  ),
                ],
              ),
            ),
          ),
          Positioned(
            right: DynamicReactionsTheme.gutter,
            top: (DynamicReactionsTheme.rowHeight - DynamicReactionsTheme.followHeight) / 2,
            width: DynamicReactionsTheme.followWidth,
            height: DynamicReactionsTheme.followHeight,
            child: PostReactionFollow(
              key: const ValueKey('post-reaction-follow'),
              following: following,
              onTap: onFollow,
            ),
          ),
        ],
      ),
    );
  }
}

/// + 关注 in a pink rim (306), or 简介's grey 已关注 once followed; the change cross-fades and the box gives under the
/// finger.
class PostReactionFollow extends StatefulWidget {
  const PostReactionFollow({super.key, required this.following, required this.onTap});

  final bool following;
  final VoidCallback onTap;

  @override
  State<PostReactionFollow> createState() => _PostReactionFollowState();
}

class _PostReactionFollowState extends State<PostReactionFollow> {
  bool _pressed = false;

  void _press(bool pressed) {
    if (_pressed != pressed) setState(() => _pressed = pressed);
  }

  @override
  Widget build(BuildContext context) {
    final following = widget.following;
    final still = MediaQuery.disableAnimationsOf(context);
    final duration = still ? Duration.zero : DynamicReactionsTheme.followMotion;
    final ink = following ? DynamicReactionsTheme.followedInk : DynamicReactionsTheme.followInk;
    final label = Text(
      following ? '已关注' : '关注',
      maxLines: 1,
      softWrap: false,
      style: postStyle(
        DynamicReactionsTheme.followText,
        ink,
      ).copyWith(height: 1, letterSpacing: DynamicReactionsTheme.followTracking),
    );
    return Semantics(
      button: true,
      label: following ? '已关注' : '关注',
      onTap: widget.onTap,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => _press(true),
        onTapUp: (_) => _press(false),
        onTapCancel: () => _press(false),
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _pressed ? DynamicReactionsTheme.followPressedScale : 1,
          duration: still ? Duration.zero : DynamicReactionsTheme.followPressMotion,
          curve: Curves.easeOut,
          child: AnimatedContainer(
            duration: duration,
            curve: Curves.easeOut,
            decoration: BoxDecoration(
              color: following ? DynamicReactionsTheme.followedFill : null,
              border: following
                  ? null
                  : Border.all(color: DynamicReactionsTheme.followInk, width: DynamicReactionsTheme.followRim),
              borderRadius: BorderRadius.circular(DynamicReactionsTheme.followRadius),
            ),
            alignment: Alignment.center,
            child: AnimatedSwitcher(
              duration: duration,
              child: following
                  ? KeyedSubtree(key: const ValueKey('followed'), child: label)
                  : Row(
                      key: const ValueKey('follow'),
                      mainAxisSize: MainAxisSize.min,
                      spacing: DynamicReactionsTheme.followPlusGap,
                      children: [
                        CustomPaint(
                          key: const ValueKey('post-reaction-plus'),
                          size: const Size.square(DynamicReactionsTheme.followPlus),
                          painter: _PlusPainter(ink),
                        ),
                        label,
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// + 关注's thin cross.
class _PlusPainter extends CustomPainter {
  const _PlusPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final line = Paint()
      ..color = color
      ..strokeWidth = DynamicReactionsTheme.followPlusStroke;
    final centre = size.center(Offset.zero);
    canvas
      ..drawLine(Offset(0, centre.dy), Offset(size.width, centre.dy), line)
      ..drawLine(Offset(centre.dx, 0), Offset(centre.dx, size.height), line);
  }

  @override
  bool shouldRepaint(_PlusPainter oldDelegate) => oldDelegate.color != color;
}

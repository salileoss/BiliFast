import 'dart:async';
import 'dart:math' as math;

import 'package:bili_core/api.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import '../app/app_environment.dart';
import '../app/app_scope.dart';
import '../dynamic/card/dynamic_open.dart' show DynamicArt;
import '../dynamic/follow_tab/follow_parts.dart';
import '../home/home_tab_bar.dart' show TabCount;
import '../home/tab_bar_icons.dart' show SkinDecodeGate;
import '../shared/loading_tv.dart';
import '../shared/paging/near_end.dart';
import '../shared/release_refresh.dart';
import '../shared/theme.dart';
import '../shared/toast.dart';
import '../skin/skin.dart';
import 'feed/feed_page_state.dart' show FeedPageState;
import 'message_model.dart';
import 'message_routes.dart';
import 'message_sheets.dart';
import 'session_row.dart';
import 'session_swipe.dart';
import '../shared/request_failure.dart';

/// The bottom bar's 消息 (196): the header with 一键已读 and ⋮, the three entries, and the session list.
class MessagePage extends StatefulWidget {
  const MessagePage({super.key, required this.active, this.skin, this.reloads, @visibleForTesting this.clock});

  /// The place is shown.
  final bool active;

  /// The equipped 装扮, dressing the header as 关注's.
  final Skin? skin;

  /// 消息 tapped again while shown.
  final Listenable? reloads;

  /// The time the dates are told from and the list's age is measured by; the wall clock unless a test sets one.
  final DateTime Function()? clock;

  @override
  State<MessagePage> createState() => _MessagePageState();
}

class _MessagePageState extends State<MessagePage> with SkinRefreshRoom, WidgetsBindingObserver {
  /// A list older than this is asked again when 消息 shows.
  static const _stale = Duration(minutes: 1);

  late AppServices _services;
  late AppEnvironment _environment;
  MessageModel? _model;
  bool _signedOut = false;

  /// 消息 has shown, not logged out; until then the list draws nothing, so no TV is built out of sight.
  bool _started = false;

  /// 消息 showed while the launch's or a login's account check was still out: it starts once the account reads
  /// logged in.
  bool _waiting = false;

  /// The next start asks the list whatever its age: a tapped 私信 notification while 消息 was hidden.
  bool _listWanted = false;

  /// 一键已读 is out, from its alert to Bilibili's answer; the broom does nothing meanwhile.
  bool _readingAll = false;

  /// When the list last loaded without a failure, as [MessagePage.clock] tells it.
  DateTime? _loadedAt;

  final _scroll = ScrollController();

  /// The chat row whose 置顶 and 删除 are out (259).
  final _swipes = SessionSwipes();

  /// Rows with a 置顶 or 删除 out, from its tap to Bilibili's answer: their actions only close the row meanwhile.
  final _busy = <String>{};

  late final _paging = NearEnd(
    canAsk: () {
      final model = _model!;
      return model.hasMore && model.error == null && !model.loading && model.sessions.isNotEmpty;
    },
    ask: () => _model!.loadMore(),
    rows: () => _model?.sessions.length ?? 0,
  );

  /// The refresh running, from a pull, a tap on 消息 or the page showing; another waits on it.
  Future<void>? _refreshing;

  /// 消息's tap holds the TV open at the top until its refresh is done; [_reloadRoom] keeps it built while closing.
  bool _reloadHeader = false;
  bool _reloadRoom = false;
  bool _still = false;

  DateTime get _now => (widget.clock ?? DateTime.now)();

  @override
  void initState() {
    super.initState();
    widget.reloads?.addListener(_reload);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_model != null) return;
    _services = AppScope.of(context);
    _environment = _services.environment..addListener(_accountChanged);
    _signedOut = _loggedOut;
    _model = _services.messages
      ..addListener(_modelChanged)
      ..showRequests.addListener(_showRequested);
    if (widget.active) _activateAfterBuild();
  }

  @override
  void didUpdateWidget(MessagePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.reloads, widget.reloads)) {
      oldWidget.reloads?.removeListener(_reload);
      widget.reloads?.addListener(_reload);
    }
    if (widget.active && !oldWidget.active) _activateAfterBuild();
    if (!widget.active) _swipes.closeAll();
  }

  /// The model tells its listeners as a refresh starts, which mustn't happen while the shell is building.
  void _activateAfterBuild() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && widget.active) _activate();
  });

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.reloads?.removeListener(_reload);
    _environment.removeListener(_accountChanged);
    _model
      ?..removeListener(_modelChanged)
      ..showRequests.removeListener(_showRequested);
    _paging.dispose();
    _scroll.dispose();
    _swipes.dispose();
    super.dispose();
  }

  /// A return to the app with 消息 on screen checks again as its showing does.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted || !widget.active) return;
    if (ModalRoute.isCurrentOf(context) ?? true) _activate();
  }

  /// A tapped 私信 notification: 消息 checks again with the list asked whatever its age, now if it is shown, else as
  /// the shell shows it.
  void _showRequested() {
    if (!mounted) return;
    if (widget.active) {
      _activate(list: true);
    } else {
      _listWanted = true;
    }
  }

  bool get _loggedOut => switch (_environment.account) {
    LoggedOut() || LoginExpired() => true,
    LoggedIn() || AccountUnknown() => false,
  };

  /// A -101 with nothing shown asks for the login too: the app may still think it is logged in.
  bool get _needsLogin {
    final model = _model!;
    final error = model.error;
    return _loggedOut || (error is BiliError && error.needsLogin && model.sessions.isEmpty);
  }

  /// 消息 shown: the counts asked at once, the list when it was never loaded, is over a minute old or [list] asks
  /// for it. While the account is still being checked the TV shows and this waits for it to read logged in.
  void _activate({bool list = false}) {
    if (_loggedOut) return;
    if (!_started) setState(() => _started = true);
    _listWanted |= list;
    if (_environment.account is! LoggedIn) {
      _waiting = true;
      return;
    }
    _waiting = false;
    unawaited(_model!.refreshUnread(force: true));
    final loaded = _loadedAt;
    if (_listWanted || loaded == null || _now.difference(loaded) > _stale) {
      _listWanted = false;
      unawaited(_refresh());
    }
  }

  void _accountChanged() {
    final out = _loggedOut;
    if (out == _signedOut) {
      if (_waiting && widget.active && _environment.account is LoggedIn) _activate();
      return;
    }
    _signedOut = out;
    _loadedAt = null;
    _started = false;
    _waiting = false;
    if (!out && widget.active) _activate();
    setState(() {});
  }

  void _modelChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _refresh() {
    if (_refreshing case final running?) return running;
    late final Future<void> refresh;
    refresh = _load().whenComplete(() {
      if (identical(_refreshing, refresh)) _refreshing = null;
    });
    return _refreshing = refresh;
  }

  Future<void> _load() async {
    final model = _model!;
    if (await model.refresh() && model.error == null) _loadedAt = _now;
  }

  /// A pull, or 点击重试 under the rows when the first page failed. Failed over rows already shown, a -101 asks for
  /// the login and anything else says why ([toast]; the footer says it already); with none, the page's own state does.
  Future<void> _pull({bool toast = true}) async {
    await _refresh();
    final model = _model!;
    final error = model.error;
    if (error == null || model.sessions.isEmpty || !mounted) return;
    if (error is BiliError && error.needsLogin) {
      unawaited(_login());
    } else if (toast) {
      showToast(context, requestFailureMessage(error));
    }
  }

  /// 消息 tapped while shown, as 关注's: back to the top, then the TV held open there until the refresh is done.
  /// With no session shown the list's own state stands for it.
  Future<void> _reload() async {
    if (_refreshing != null || _environment.account is! LoggedIn) return;
    _swipes.closeAll();
    if (_model!.sessions.isEmpty) {
      unawaited(_refresh());
      return;
    }
    final refresh = _refresh();
    if (_scroll.hasClients) {
      if (_still) {
        _scroll.jumpTo(0);
      } else {
        await _scroll.animateTo(0, duration: MessageTabTheme.reloadScroll, curve: Curves.easeOut);
      }
    }
    if (!mounted || !identical(_refreshing, refresh)) return;
    setState(() => _reloadHeader = _reloadRoom = true);
    await refresh;
    if (!mounted) return;
    setState(() => _reloadHeader = false);
  }

  /// The login page; it replays nothing.
  Future<void> _login() async {
    final loggedIn = await _services.loginGate.request(context);
    // A login that changed the account has started the page already (_accountChanged); one after a -101 under an
    // account the app still held changes nothing there.
    if (!loggedIn || !mounted || !widget.active || _refreshing != null) return;
    if (_loadedAt != null && _model!.error == null) return;
    _loadedAt = null;
    _activate();
  }

  Future<void> _readAll() async {
    if (_readingAll) return;
    if (_environment.account is AccountUnknown) {
      await _environment.refreshAccount();
      if (!mounted) return;
      if (_environment.account is AccountUnknown) {
        showToast(context, '账号确认失败，请稍后重试');
        return;
      }
    }
    if (_loggedOut) {
      unawaited(_login());
      return;
    }
    _readingAll = true;
    try {
      if (!await confirmReadAll(context) || !mounted) return;
      await _model!.readAll();
    } on Exception catch (error) {
      // The model has logged it.
      if (!mounted) return;
      if (error is BiliError && error.needsLogin) {
        unawaited(_login());
      } else {
        showToast(context, requestFailureMessage(error));
      }
    } finally {
      _readingAll = false;
    }
  }

  void _more() {
    if (_loggedOut) {
      unawaited(_login());
      return;
    }
    unawaited(showMessageMoreSheet(context, sessions: _model!.sessions, now: _now));
  }

  /// The pages clear their own counts as they open (a notification opens them too).
  void _openFeed(NoticeFeed feed) {
    if (_swipes.takesTap()) return;
    unawaited(feed == NoticeFeed.like ? openLikes(context) : openReplies(context));
  }

  /// 置顶 or 取消置顶 (259): the row closes at once, and goes to the top or back in time order once Bilibili agrees.
  Future<void> _setTop(ChatSession session) async {
    _swipes.closeAll();
    final id = _rowId(session);
    if (!_busy.add(id)) return;
    try {
      await _model!.setTop(session, on: !session.top);
    } on Exception catch (error) {
      _actionFailed(error);
    } finally {
      _busy.remove(id);
    }
  }

  /// 删除 (259): the row stays open under 260's alert and closes on either button; 确认 takes it off the list once
  /// Bilibili agrees.
  Future<void> _delete(ChatSession session) async {
    final id = _rowId(session);
    if (!_busy.add(id)) {
      _swipes.closeAll();
      return;
    }
    try {
      final confirmed = await confirmDeleteChat(context);
      if (!mounted) return;
      _swipes.closeAll();
      if (confirmed) await _model!.removeSession(session);
    } on Exception catch (error) {
      _actionFailed(error);
    } finally {
      _busy.remove(id);
    }
  }

  /// The model has logged it.
  void _actionFailed(Exception error) {
    if (!mounted) return;
    if (error is BiliError && error.needsLogin) {
      unawaited(_login());
    } else {
      showToast(context, FeedPageState.failureMessage(error));
    }
  }

  static String _rowId(ChatSession session) => session.box?.name ?? '${session.sessionType}-${session.talkerId}';

  /// Notice boxes don't swipe (no screenshot of one swiped).
  Widget _sessionRow(BuildContext context, ChatSession session, {required DateTime now, required bool counts}) {
    final id = _rowId(session);
    final name = session.box?.name ?? '${session.talkerId}';
    final actions = session.box != null
        ? const <SwipeAction>[]
        : [
            SwipeAction(
              key: ValueKey('message-session-top-$name'),
              label: session.top ? '取消置顶' : '置顶',
              fill: MessageTabTheme.actionTopFill,
              onTap: () => unawaited(_setTop(session)),
            ),
            SwipeAction(
              key: ValueKey('message-session-delete-$name'),
              label: '删除',
              fill: MessageTabTheme.actionDeleteFill,
              onTap: () => unawaited(_delete(session)),
            ),
          ];
    return SessionSwipe(
      key: ValueKey(id),
      id: id,
      swipes: _swipes,
      actions: actions,
      onTap: () => unawaited(openMessageChat(context, session)),
      builder: (context, onTap) => SessionRow(
        session: session,
        now: now,
        counts: counts,
        onTap: onTap,
        actions: {for (final action in actions) CustomSemanticsAction(label: action.label): action.onTap},
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final head = widget.skin?.headBg != null ? widget.skin : null;
    return SkinDecodeGate(
      pictures: [?head?.headBg],
      builder: (context, decoded) => _page(context, decoded ? head : null),
    );
  }

  /// [head] dresses the header once its picture has decoded. The header is 首页's top row's height, so the status bar
  /// goes by 首页's measure where the skin cuts it the same way (with a tab picture), else by 关注's.
  Widget _page(BuildContext context, Skin? head) {
    _still = MediaQuery.disableAnimationsOf(context);
    final light = head == null
        ? BiliTheme.dark
        : (head.headTabBg != null ? head.lightStatusHome : head.lightStatusFollow);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: light ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: Material(
        color: MessageTabTheme.page,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) => _swipes.pointerDown(),
          onPointerUp: (_) => _swipes.pointerUp(),
          onPointerCancel: (_) => _swipes.pointerUp(),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Header(skin: head, onReadAll: () => unawaited(_readAll()), onMore: _more),
              Expanded(child: _body(context)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_needsLogin) {
      return Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.only(top: MessageTabTheme.stateTop),
          child: Column(
            key: const ValueKey('message-logged-out'),
            mainAxisSize: MainAxisSize.min,
            children: [
              Image.asset(
                'assets/images/friends/page_status_empty.png',
                width: MessageTabTheme.emptyPicture,
                height: MessageTabTheme.emptyPicture,
                excludeFromSemantics: true,
              ),
              const SizedBox(height: MessageTabTheme.emptyGap),
              FollowStateMessage(
                message: '登录后查看消息',
                button: FollowPinkButton(
                  key: const ValueKey('message-login'),
                  label: '登录',
                  onTap: () => unawaited(_login()),
                  text: DynamicFeedTheme.loginText,
                  height: DynamicFeedTheme.loginHeight,
                  padX: DynamicFeedTheme.loginPadX,
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (!_started) return const SizedBox.shrink();
    final model = _model!;
    final sessions = model.sessions;
    final counts = model.badgeOn;
    final unread = model.unread;
    final now = _now;
    final room = refreshRoom;
    final bottom = MediaQuery.paddingOf(context).bottom;
    return _paging.listen(
      NotificationListener<ScrollStartNotification>(
        onNotification: (notification) {
          if (notification.dragDetails != null) _swipes.closeAll();
          return false;
        },
        child: CustomScrollView(
          key: const ValueKey('message-list'),
          controller: _scroll,
          physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
          slivers: [
            ReleaseRefreshControl(
              refreshTriggerPullDistance: refreshTrigger,
              refreshIndicatorExtent: room,
              builder: _reloadHeader ? null : loadingTvRefreshIndicator,
              onRefresh: _reloadHeader ? null : _pull,
            ),
            SliverToBoxAdapter(
              child: AnimatedContainer(
                duration: _still
                    ? Duration.zero
                    : _reloadHeader
                    ? MessageTabTheme.reloadHeader
                    : MessageTabTheme.reloadCollapse,
                curve: Curves.easeInOut,
                height: _reloadHeader ? room : 0,
                onEnd: () {
                  if (!_reloadHeader && mounted) setState(() => _reloadRoom = false);
                },
                child: _reloadRoom
                    ? ClipRect(
                        child: OverflowBox(
                          key: const ValueKey('message-reload'),
                          alignment: Alignment.bottomCenter,
                          minHeight: room,
                          maxHeight: room,
                          child: Center(child: RefreshLoading(room: room)),
                        ),
                      )
                    : null,
              ),
            ),
            SliverToBoxAdapter(
              child: _Entries(
                replies: counts ? unread.reply + unread.at : 0,
                likes: counts ? unread.like : 0,
                onReplies: () => _openFeed(NoticeFeed.reply),
                onLikes: () => _openFeed(NoticeFeed.like),
                onFans: () {
                  if (!_swipes.takesTap()) unawaited(openNewFans(context));
                },
              ),
            ),
            if (sessions.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Padding(
                  padding: EdgeInsets.only(top: MessageTabTheme.stateTop, bottom: bottom),
                  child: Align(alignment: Alignment.topCenter, child: _state(model)),
                ),
              )
            else ...[
              // Keyed, so a row's swipe stays with it when 置顶 moves it.
              SliverList.builder(
                itemCount: sessions.length,
                findChildIndexCallback: (key) {
                  final index = sessions.indexWhere((session) => ValueKey(_rowId(session)) == key);
                  return index < 0 ? null : index;
                },
                itemBuilder: (context, index) => _sessionRow(context, sessions[index], now: now, counts: counts),
              ),
              SliverToBoxAdapter(
                child: !model.hasMore && model.error == null
                    ? const _ListEnd()
                    : FollowFooter(
                        keyPrefix: 'message',
                        loading: model.hasMore && model.error == null,
                        error: model.error == null ? null : requestFailureMessage(model.error!),
                        isEnd: false,
                        onRetry: () => unawaited(model.nextPageFailed ? model.retryMore() : _pull(toast: false)),
                      ),
              ),
              SliverToBoxAdapter(child: SizedBox(height: bottom)),
            ],
          ],
        ),
      ),
    );
  }

  /// No session to show: the TV while the first page is out, why it failed with 重试, or the empty picture.
  Widget _state(MessageModel model) {
    final error = model.error;
    if (error != null && !model.loading) {
      return FollowStateMessage(
        key: const ValueKey('message-failed'),
        message: requestFailureMessage(error),
        button: FollowPinkButton(
          key: const ValueKey('message-retry'),
          label: '重试',
          onTap: () => unawaited(_refresh()),
          text: DynamicFeedTheme.retryText,
          height: DynamicFeedTheme.retryHeight,
          padX: DynamicFeedTheme.retryPadX,
        ),
      );
    }
    if (model.loading || _loadedAt == null) return const LoadingTvState(key: ValueKey('message-loading'));
    return Column(
      key: const ValueKey('message-empty'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Image.asset(
          'assets/images/friends/page_status_empty.png',
          width: MessageTabTheme.emptyPicture,
          height: MessageTabTheme.emptyPicture,
          excludeFromSemantics: true,
        ),
        const SizedBox(height: MessageTabTheme.emptyGap),
        const FollowStateMessage(message: '这里还什么都没有呢～'),
      ],
    );
  }
}

/// 261: the list's end under its last row.
class _ListEnd extends StatelessWidget {
  const _ListEnd();

  @override
  Widget build(BuildContext context) => SizedBox(
    key: const ValueKey('message-end'),
    height: MessageTabTheme.endFoot,
    child: Padding(
      padding: const EdgeInsets.only(top: MessageTabTheme.endCentre - MessageTabTheme.endLine / 2),
      child: Align(
        alignment: Alignment.topCenter,
        child: SizedBox(
          height: MessageTabTheme.endLine,
          child: messageLine(
            '我可是有底线的_(:3ゝ∠)_',
            messageStyle(MessageTabTheme.endText, MessageTabTheme.endInk, line: MessageTabTheme.endLine),
            align: TextAlign.center,
          ),
        ),
      ),
    ),
  );
}

/// 196's header: the 装扮's `head_bg` or white, 消息 on the row under the status bar, the broom and ⋮ at its right.
class _Header extends StatelessWidget {
  const _Header({required this.skin, required this.onReadAll, required this.onMore});

  /// A skin with a `head_bg`, its picture decoded, or null.
  final Skin? skin;
  final VoidCallback onReadAll;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    final head = skin?.headBg;
    final ink = skin?.color ?? MessageTabTheme.titleInk;
    final glyphInk = skin?.color ?? MessageTabTheme.buttonInk;
    Widget button(String key, String label, double centreRight, String asset, VoidCallback onTap) => Positioned(
      right: centreRight - MessageTabTheme.buttonTarget / 2,
      bottom: 0,
      width: MessageTabTheme.buttonTarget,
      height: MessageTabTheme.barRow,
      child: FollowTap(
        key: ValueKey(key),
        label: label,
        onTap: onTap,
        child: Center(child: Image.asset(asset, scale: 3, color: glyphInk, excludeFromSemantics: true)),
      ),
    );
    return SizedBox(
      key: const ValueKey('message-header'),
      height: MediaQuery.paddingOf(context).top + MessageTabTheme.barRow,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (head != null)
            SkinDecodeGate.image(head, key: const ValueKey('message-head-art'))
          else
            ColoredBox(color: MessageTabTheme.bar),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: MessageTabTheme.barRow,
            child: Padding(
              padding: const EdgeInsets.only(top: MessageTabTheme.titleDrop * 2),
              child: Center(
                child: Semantics(
                  header: true,
                  child: Text(
                    '消息',
                    key: const ValueKey('message-title'),
                    style: messageStyle(MessageTabTheme.titleText, ink, weight: MessageTabTheme.titleWeight),
                  ),
                ),
              ),
            ),
          ),
          button(
            'message-read-all-button',
            '一键已读',
            MessageTabTheme.broomCentreRight,
            'assets/images/message/tab_broom.png',
            onReadAll,
          ),
          button('message-more-button', '更多', MessageTabTheme.moreCentreRight, DynamicArt.more, onMore),
        ],
      ),
    );
  }
}

/// 回复与@, 收到喜欢 and 新增粉丝 (196), each a coloured glyph on its grey square with its label under it and, while
/// it has some, its red count on the square's corner.
class _Entries extends StatelessWidget {
  const _Entries({
    required this.replies,
    required this.likes,
    required this.onReplies,
    required this.onLikes,
    required this.onFans,
  });

  final int replies;
  final int likes;
  final VoidCallback onReplies;
  final VoidCallback onLikes;
  final VoidCallback onFans;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: MessageTabTheme.entries,
    child: Row(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Entry(
          name: 'replies',
          label: '回复与@',
          count: replies,
          onTap: onReplies,
          glyph: Image.asset(
            'assets/images/message/tab_entry_reply.png',
            scale: 3,
            color: MessageTabTheme.replyInk,
            excludeFromSemantics: true,
          ),
        ),
        _Entry(
          name: 'likes',
          label: '收到喜欢',
          count: likes,
          onTap: onLikes,
          glyph: Transform.translate(
            offset: const Offset(0, -MessageTabTheme.likeRise),
            child: Image.asset(
              'assets/images/message/tab_entry_like.png',
              scale: 3,
              color: MessageTabTheme.likeInk,
              excludeFromSemantics: true,
            ),
          ),
        ),
        _Entry(
          name: 'fans',
          label: '新增粉丝',
          count: 0,
          onTap: onFans,
          glyph: const CustomPaint(
            size: Size(MessageTabTheme.fansWidth, MessageTabTheme.fansHeight),
            painter: _BustPainter(),
          ),
        ),
      ],
    ),
  );
}

class _Entry extends StatelessWidget {
  const _Entry({
    required this.name,
    required this.label,
    required this.count,
    required this.onTap,
    required this.glyph,
  });

  final String name;
  final String label;
  final int count;
  final VoidCallback onTap;
  final Widget glyph;

  @override
  Widget build(BuildContext context) {
    const square = MessageTabTheme.entrySquare;
    const labelTop =
        MessageTabTheme.entryTop + square + MessageTabTheme.entryLabelCentre - MessageTabTheme.entryLabelLine / 2;
    final style = messageStyle(
      MessageTabTheme.entryLabelText,
      MessageTabTheme.entryLabelInk,
      line: MessageTabTheme.entryLabelLine,
    );
    return SizedBox(
      width: MessageTabTheme.entryPitch,
      child: Semantics(
        button: true,
        label: label,
        value: count > 0 ? TabCount.label(count) : null,
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(
          key: ValueKey('message-entry-$name'),
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned(
                top: MessageTabTheme.entryTop,
                left: (MessageTabTheme.entryPitch - square) / 2,
                width: square,
                height: square,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: MessageTabTheme.entryFill,
                    borderRadius: BorderRadius.circular(MessageTabTheme.entryRadius),
                  ),
                  child: Center(child: glyph),
                ),
              ),
              if (count > 0)
                Positioned(
                  top: MessageTabTheme.entryTop,
                  left: (MessageTabTheme.entryPitch + square) / 2,
                  child: FractionalTranslation(
                    translation: const Offset(-0.5, -0.5),
                    child: TabCount(count, key: ValueKey('message-entry-count-$name')),
                  ),
                ),
              Positioned(
                top: labelTop,
                left: 0,
                right: 0,
                height: MessageTabTheme.entryLabelLine,
                child: messageLine(label, style, align: TextAlign.center),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 新增粉丝's bust, traced on 196 in its pixels: a round head over a dome of shoulders with a flat foot.
class _BustPainter extends CustomPainter {
  const _BustPainter();

  static const _width = 64.5;
  static const _height = 74.0;

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..scale(size.width / _width, size.height / _height);
    final ink = Paint()..color = MessageTabTheme.fansInk;
    const middle = _width / 2;
    const foot = Radius.circular(6);
    canvas
      ..drawPath(
        Path()..addArc(Rect.fromCenter(center: const Offset(middle, 67), width: _width, height: 48), math.pi, math.pi),
        ink,
      )
      ..drawRRect(RRect.fromLTRBAndCorners(0, 66, _width, _height, bottomLeft: foot, bottomRight: foot), ink)
      ..drawCircle(const Offset(middle, 25), 25, ink)
      ..restore();
  }

  @override
  bool shouldRepaint(_BustPainter oldDelegate) => false;
}

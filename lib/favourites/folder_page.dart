import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';

import '../account/login_gate.dart';
import '../app/app_environment.dart';
import '../app/app_scope.dart';
import '../comments/comments_tab.dart' show NearEndPaging;
import '../history/history_glyphs.dart' show HistoryBackPainter;
import '../offline/auto/folder_cache.dart';
import '../offline/offline_models.dart' show OfflineFavFolder;
import '../player_ui/end_screen_portrait.dart' show ShareLink, shareThroughSystem;
import '../settings/autoplay_policy.dart';
import '../shared/action_glyphs.dart';
import '../shared/bili_alert.dart';
import '../shared/release_refresh.dart';
import '../shared/theme.dart';
import '../shared/toast.dart';
import '../video/queue/play_queue.dart';
import '../video/queue/queue_sources.dart';
import '../video/video_route.dart';
import 'favourite_rows.dart';
import 'favourites_api.dart';
import 'favourites_glyphs.dart';
import 'favourites_model.dart';
import 'folder_more_sheet.dart';
import 'unfavourite_sheet.dart';

/// Opens a row's video.
typedef OpenFavourite = void Function(BuildContext context, VideoRoute route);

/// A folder (81), from its card: the bar with 🔍 and multi-select (暂未开放) and ⋮ (275's sheet, where only our
/// 播放全部 and 缓存全部 work), the title, 创建者 and the count, 点赞 and 收藏 (暂未开放) and 分享, then its videos 20
/// at a time. A row opens its video with the folder as the page's queue (303); its ⋮ opens 82's sheet.
class FolderPage extends StatefulWidget {
  const FolderPage({
    super.key,
    required this.folder,
    required this.api,
    this.onRemoved,
    this.loginGate,
    this.share = shareThroughSystem,
    this.open,
  });

  final FavFolder folder;
  final FavouritesApi api;

  /// Told when a video left this folder, with the newest left, so the folder list follows.
  final void Function(FavouriteRow removed, FavouriteRow? newest)? onRemoved;

  /// Tests hand in a fake; otherwise [AppScope]'s.
  final LoginGate? loginGate;

  /// Hands 分享's link to the system share sheet; tests record it instead.
  final ShareLink share;

  /// [openVideoPage] unless a test watches it instead.
  final OpenFavourite? open;

  @override
  State<FolderPage> createState() => _FolderPageState();
}

class _FolderPageState extends State<FolderPage> {
  FolderVideosModel? _model;
  AppEnvironment? _environment;
  final _sheet = ValueNotifier<FavouriteRow?>(null);
  final _more = ValueNotifier(false);
  late final _sheets = Listenable.merge([_sheet, _more]);
  late final _paging = NearEndPaging(canAsk: () => _model?.canLoadMore ?? false, ask: () => _model!.loadMore());
  bool _playingAll = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_model != null) return;
    final environment = AppScope.of(context).environment;
    _environment = environment..addListener(_accountChanged);
    _model = FolderVideosModel(
      api: widget.api,
      folder: widget.folder,
      onRemoved: widget.onRemoved,
      isLoggedIn: () => switch (environment.account) {
        LoggedOut() || LoginExpired() => false,
        _ => true,
      },
    );
    unawaited(_model!.start());
  }

  void _accountChanged() {
    final model = _model;
    if (model == null || !model.needsLogin) return;
    if (_environment?.account is LoggedIn) unawaited(model.reload());
  }

  @override
  void dispose() {
    _environment?.removeListener(_accountChanged);
    _paging.dispose();
    _sheet.dispose();
    _more.dispose();
    _model?.dispose();
    super.dispose();
  }

  void _soon() => showToast(context, '暂未开放');

  bool get _loggedIn => switch (_environment?.account) {
    LoggedOut() || LoginExpired() || null => false,
    _ => true,
  };

  Future<void> _cacheAll() async {
    final services = AppScope.of(context);
    final gate = widget.loginGate ?? services.loginGate;
    final model = _model;
    if (model == null) return;
    if (!_loggedIn) {
      await gate.request(context);
      return;
    }
    final cache = services.folderCache;
    final folderId = widget.folder.id;
    if (cache.isRunning(folderId)) {
      showToast(context, '正在加入缓存…');
      return;
    }
    final count = model.info.count;
    if (count <= 0) {
      showToast(context, '这个收藏夹还没有内容哦');
      return;
    }
    final confirmed = await showBiliAlert(
      context,
      AlertWords(key: 'fav-folder-cache-all-alert', title: '缓存全部 $count 个视频?', action: '缓存'),
    );
    if (!confirmed || !mounted) return;
    showToast(context, '正在加入缓存…');
    final title = _title(model);
    FolderCacheOutcome? outcome;
    try {
      outcome = await cache.cacheAll(OfflineFavFolder(id: folderId, title: title));
    } catch (error) {
      Logger.shared.warn(LogCategory.ui, 'favourites cache all failed', {
        'folder': folderId,
        'error': '${error.runtimeType}',
      });
    }
    // The run outlives the page: once it is gone the answer goes up on the app's navigator.
    final where = mounted ? context : _inAppOverlay(services);
    if (where == null || !where.mounted) return;
    if (outcome?.stop == FolderCacheStop.loggedOut) {
      unawaited(gate.request(where));
      return;
    }
    final waitsForWifi = services.offlinePrefs.autoCacheWifiOnly && !AutoplayPolicy.shared.onWifi;
    final message = _cacheAllMessage(outcome, waitsForWifi: waitsForWifi);
    if (message != null) showToast(where, message);
  }

  /// A context inside one of the app navigator's overlay entries: Overlay.of finds the overlay only from there, a few
  /// levels under the overlay itself.
  static BuildContext? _inAppOverlay(AppServices services) {
    BuildContext? context = services.navigator.currentState?.overlay?.context;
    for (var depth = 0; context != null && depth < 8; depth++) {
      if (Overlay.maybeOf(context, rootOverlay: true) != null) return context;
      BuildContext? child;
      context.visitChildElements((element) => child ??= element);
      context = child;
    }
    return null;
  }

  static String? _cacheAllMessage(FolderCacheOutcome? outcome, {bool waitsForWifi = false}) {
    if (outcome == null) return '缓存失败，请稍后再试';
    final queued = outcome.queued;
    final message = switch (outcome.stop) {
      FolderCacheStop.riskControl => '操作太频繁，请稍后再试',
      FolderCacheStop.loggedOut => null,
      FolderCacheStop.limit when queued > 0 => '已加入缓存 $queued 个视频，一次最多${FolderCache.maxVideos}个',
      FolderCacheStop.failed when queued > 0 => '已加入缓存 $queued 个视频，其余未能加入',
      _ when queued > 0 => '已加入缓存 $queued 个视频',
      FolderCacheStop.failed => '缓存失败，请稍后再试',
      FolderCacheStop.limit => '没有新的视频加入缓存，一次最多${FolderCache.maxVideos}个',
      _ when outcome.alreadyCached > 0 => '视频都已缓存',
      _ => '没有可缓存的视频',
    };
    // 仅Wi-Fi下自动缓存 holds these parts, so on mobile data the toast says why nothing moves.
    return queued > 0 && waitsForWifi ? '$message，将在Wi-Fi下缓存' : message;
  }

  Future<void> _login() async {
    final gate = widget.loginGate ?? AppScope.of(context).loginGate;
    final loggedIn = await gate.request(context);
    final model = _model;
    if (loggedIn && mounted && model != null && model.needsLogin) await model.reload();
  }

  Future<void> _refresh() async {
    final message = await _model?.reload();
    if (message != null && mounted) showToast(context, message);
  }

  String _title(FolderVideosModel model) => model.info.title.isEmpty ? widget.folder.title : model.info.title;

  /// A 已失效 row opens alone, as it isn't in the queue.
  void _open(FavouriteRow row) {
    final model = _model;
    final route = model == null || row.queueItem == null ? row.route : row.routeIn(_queue(model, row));
    final open = widget.open;
    if (open != null) {
      open(context, route);
    } else {
      unawaited(openVideoPage(context, route));
    }
  }

  PlayQueue _queue(FolderVideosModel model, FavouriteRow playing) {
    final owner = _owner;
    return folderQueue(
      api: widget.api,
      folderId: widget.folder.id,
      title: _title(model),
      creator: owner.isEmpty ? null : owner,
      total: model.info.count,
      loaded: model.queueItems,
      hasMore: !model.isEnd,
      loadedPages: model.loadedPages,
      pageSize: model.pageSize,
      playing: playing.bvid,
      cooling: model.pageCooling,
    );
  }

  /// Ours (GitHub issue 7): the folder's first video that plays, with the folder as its queue.
  Future<void> _playAll() async {
    final model = _model;
    if (model == null || _playingAll) return;
    if (model.needsLogin) {
      await _login();
      return;
    }
    _playingAll = true;
    final FavouriteRow? row;
    try {
      row = await model.firstPlayable();
    } finally {
      _playingAll = false;
    }
    // A row tapped while the page was on its way has opened a video over this one: a second must not follow it.
    if (!mounted || ModalRoute.isCurrentOf(context) == false) return;
    if (row != null) {
      _open(row);
    } else if (model.needsLogin) {
      await _login();
    } else {
      // One tap asks one more page at most, so 已失效 rows may be all it saw of a folder with more to come.
      showToast(context, model.error ?? (model.canLoadMore ? '前面的视频已失效，再点一次继续找' : '没有可播放的视频'));
    }
  }

  Future<void> _remove(FavouriteRow row) async {
    _sheet.value = null;
    final failure = await _model?.remove(row);
    if (failure != null && mounted) showToast(context, failure);
  }

  Future<void> _share() async {
    try {
      await widget.share(FavouriteFormat.folderLink(widget.folder.id));
    } catch (error) {
      Logger.shared.warn(LogCategory.ui, 'favourites share failed', {'error': '$error'});
      if (mounted) showToast(context, '分享失败');
    }
  }

  String get _owner {
    final named = _model?.info.ownerName ?? '';
    if (named.isNotEmpty) return named;
    // Only the account's own folders are listed, so before the first page the creator is the account.
    return switch (_environment?.account) {
      LoggedIn(:final name) => name,
      _ => '',
    };
  }

  @override
  Widget build(BuildContext context) {
    final model = _model!;
    final top = MediaQuery.paddingOf(context).top;
    return ListenableBuilder(
      listenable: _sheets,
      builder: (context, page) => PopScope<Object?>(
        canPop: _sheet.value == null && !_more.value,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          _sheet.value = null;
          _more.value = false;
        },
        child: page!,
      ),
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: BiliTheme.dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
        child: DefaultTextStyle(
          style: favStyle(FavouritesTheme.stateText, BiliColors.text),
          child: ColoredBox(
            color: BiliColors.card,
            child: Stack(
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(height: top),
                    _FolderBar(onSoon: _soon, onMore: () => _more.value = true),
                    Expanded(
                      child: ListenableBuilder(
                        listenable: model,
                        builder: (context, _) => _paging.listen(
                          CustomScrollView(
                            key: const ValueKey('fav-folder-list'),
                            physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                            slivers: [
                              ReleaseRefreshControl(onRefresh: _refresh),
                              SliverToBoxAdapter(
                                child: _FolderHeader(
                                  info: model.info,
                                  owner: _owner,
                                  onSoon: _soon,
                                  onShare: () => unawaited(_share()),
                                ),
                              ),
                              ...favouriteRowSlivers(
                                context: context,
                                model: model,
                                keyPrefix: 'fav-folder',
                                stateTop: LoadingTvTheme.stateTop - FavouritesTheme.folderHeader,
                                onLogin: () => unawaited(_login()),
                                onOpen: _open,
                                onMore: (row) => _sheet.value = row,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                Positioned.fill(
                  child: UnfavouriteSheet(row: _sheet, onRemove: (row) => unawaited(_remove(row))),
                ),
                Positioned.fill(
                  child: FolderMoreSheet(
                    open: _more,
                    onPlayAll: () => unawaited(_playAll()),
                    onCacheAll: () => unawaited(_cacheAll()),
                    onSoon: _soon,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// ‹, then 🔍 and multi-select (暂未开放) and ⋮ on the right.
class _FolderBar extends StatelessWidget {
  const _FolderBar({required this.onSoon, required this.onMore});

  final VoidCallback onSoon;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    const slot = FavouritesTheme.folderToolSlot;
    Widget tool(String key, String label, double centreRight, Widget glyph, {VoidCallback? onTap}) => Positioned(
      right: centreRight - slot / 2,
      width: slot,
      top: 0,
      bottom: 0,
      child: FavTap(
        key: ValueKey(key),
        label: label,
        onTap: onTap ?? onSoon,
        child: Center(
          child: Transform.translate(offset: const Offset(0, FavouritesTheme.folderToolDrop), child: glyph),
        ),
      ),
    );
    return SizedBox(
      height: FavouritesTheme.barHeight,
      child: Stack(
        children: [
          Positioned(
            left: FavouritesTheme.backTipX + FavouritesTheme.backWidth / 2 - FavouritesTheme.backTarget / 2,
            top: 0,
            bottom: 0,
            width: FavouritesTheme.backTarget,
            child: FavTap(
              key: const ValueKey('fav-folder-back'),
              label: '返回',
              onTap: () => unawaited(Navigator.of(context).maybePop()),
              child: const CustomPaint(painter: HistoryBackPainter()),
            ),
          ),
          tool(
            'fav-folder-search',
            '搜索',
            FavouritesTheme.folderSearchRight,
            FavGlyphIcon(
              FavGlyph.search,
              width: FavouritesTheme.folderSearch,
              height: FavouritesTheme.folderSearch,
              color: FavouritesTheme.folderBarInk,
              stroke: FavouritesTheme.folderBarStroke,
            ),
          ),
          tool(
            'fav-folder-select',
            '批量管理',
            FavouritesTheme.folderSelectRight,
            FavGlyphIcon(
              FavGlyph.select,
              width: FavouritesTheme.folderSelectWidth,
              height: FavouritesTheme.folderSelectHeight,
              color: FavouritesTheme.folderBarInk,
              stroke: FavouritesTheme.folderBarStroke,
            ),
          ),
          tool(
            'fav-folder-more',
            '更多',
            FavouritesTheme.folderMoreRight,
            FavGlyphIcon(
              FavGlyph.more,
              width: FavouritesTheme.folderMoreDot,
              height: FavouritesTheme.folderMoreDot + FavouritesTheme.folderMorePitch * 2,
              color: FavouritesTheme.folderBarInk,
            ),
            onTap: onMore,
          ),
        ],
      ),
    );
  }
}

/// The title, 创建者 and the count on the left; 点赞, 收藏 and 分享 on the right.
class _FolderHeader extends StatelessWidget {
  const _FolderHeader({required this.info, required this.owner, required this.onSoon, required this.onShare});

  final FavFolderInfo info;
  final String owner;
  final VoidCallback onSoon;
  final VoidCallback onShare;

  @override
  Widget build(BuildContext context) {
    final title = favStyle(FavouritesTheme.folderTitleText, BiliColors.text, line: FavouritesTheme.folderTitleLine);
    final meta = favStyle(
      FavouritesTheme.folderMetaText,
      FavouritesTheme.folderMetaInk,
      line: FavouritesTheme.folderMetaLine,
    );
    final label = favStyle(
      FavouritesTheme.folderActionText,
      FavouritesTheme.folderActionLabelInk,
      line: FavouritesTheme.folderActionLine,
    );
    final textRight = FavouritesTheme.folderActionRights.first + FavouritesTheme.folderActionWidth / 2;
    Widget line(String text, TextStyle style, double centre, {Key? key}) => Positioned(
      left: FavouritesTheme.folderInset,
      right: textRight,
      top: centre - style.height! * style.fontSize! / 2,
      child: Text(
        text,
        key: key,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
        strutStyle: BiliFonts.strut(style),
      ),
    );
    Widget action(int index, String name, String key, Widget glyph, VoidCallback onTap) {
      final centreRight = FavouritesTheme.folderActionRights[index];
      return Positioned(
        right: centreRight - FavouritesTheme.folderActionWidth / 2,
        width: FavouritesTheme.folderActionWidth,
        top: 0,
        bottom: 0,
        child: FavTap(
          key: ValueKey(key),
          label: name,
          onTap: onTap,
          child: Stack(
            children: [
              Positioned(
                left: 0,
                right: 0,
                top: FavouritesTheme.folderActionGlyphCentre - FavouritesTheme.folderActionWidth / 2,
                height: FavouritesTheme.folderActionWidth,
                child: Center(child: glyph),
              ),
              Positioned(
                left: 0,
                right: 0,
                top: FavouritesTheme.folderActionLabelCentre - FavouritesTheme.folderActionLine / 2,
                child: Text(name, textAlign: TextAlign.center, style: label, strutStyle: BiliFonts.strut(label)),
              ),
            ],
          ),
        ),
      );
    }

    return SizedBox(
      height: FavouritesTheme.folderHeader,
      child: Stack(
        children: [
          line(info.title, title, FavouritesTheme.folderTitleCentre, key: const ValueKey('fav-folder-title')),
          line('创建者：$owner', meta, FavouritesTheme.folderOwnerCentre, key: const ValueKey('fav-folder-owner')),
          line(
            FavouriteFormat.folderCount(info.count),
            meta,
            FavouritesTheme.folderCountCentre,
            key: const ValueKey('fav-folder-count'),
          ),
          action(
            0,
            '点赞',
            'fav-folder-like',
            ActionIcon(
              ActionGlyph.like,
              solid: true,
              size: FavouritesTheme.folderLikeInk / ActionIcon.inkShare,
              color: FavouritesTheme.folderActionInk,
            ),
            onSoon,
          ),
          action(
            1,
            '收藏',
            'fav-folder-favourite',
            Transform.translate(
              offset: const Offset(0, FavouritesTheme.folderAddDrop),
              child: FavGlyphIcon(
                FavGlyph.folderAdd,
                width: FavouritesTheme.folderAddWidth,
                height: FavouritesTheme.folderAddHeight,
                color: FavouritesTheme.folderActionFaint,
                stroke: FavouritesTheme.folderAddStroke,
              ),
            ),
            onSoon,
          ),
          action(
            2,
            '分享',
            'fav-folder-share',
            ActionIcon(
              ActionGlyph.share,
              solid: true,
              size: FavouritesTheme.folderShareInk / ActionIcon.inkShare,
              color: FavouritesTheme.folderActionInk,
            ),
            onShare,
          ),
        ],
      ),
    );
  }
}

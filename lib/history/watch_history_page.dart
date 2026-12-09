import 'dart:async';
import 'dart:math' as math;

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';

import '../account/login_gate.dart';
import '../app/app_environment.dart';
import '../app/app_scope.dart';
import '../player_ui/end_screen_portrait.dart' show ShareLink, shareThroughSystem;
import '../shared/cover_preset.dart';
import '../shared/loading_tv.dart';
import '../shared/menu.dart';
import '../shared/paging/near_end.dart';
import '../shared/paging/paged_list.dart';
import '../shared/release_refresh.dart';
import '../shared/remote_image.dart';
import '../shared/theme.dart';
import '../shared/toast.dart';
import '../space/uploader_tap.dart';
import '../video/video_route.dart';
import 'history_glyphs.dart';
import 'history_model.dart';
import 'history_sheet.dart';

/// 历史记录 (28, 45-48), pushed from 首页's header, the avatar page (49) and 我的 (87): the title bar and the list
/// grouped 今天, 昨天, 更早. A row's ⋮ opens 48's sheet over the page.
class WatchHistoryPage extends StatefulWidget {
  const WatchHistoryPage({super.key, this.model, this.loginGate, this.share = shareThroughSystem, this.open});

  /// Tests hand in their own; the app builds one over the page calls of [AppScope].
  final HistoryModel? model;

  /// Tests hand in a fake; otherwise [AppScope]'s.
  final LoginGate? loginGate;

  /// Hands 分享's link to the system share sheet; tests record it instead.
  final ShareLink share;

  /// Opens a row's video; [openVideoPage] unless a test watches it instead.
  final void Function(BuildContext context, VideoRoute route)? open;

  @override
  State<WatchHistoryPage> createState() => _WatchHistoryPageState();
}

class _WatchHistoryPageState extends State<WatchHistoryPage> {
  HistoryModel? _model;
  bool _ownsModel = false;
  AppEnvironment? _environment;
  final _menu = ValueNotifier<HistoryItem?>(null);
  late final _paging = NearEnd(
    canAsk: () => _model?.list.canLoadMore ?? false,
    ask: () => _model!.list.loadMore(),
    rows: () => _model?.list.items.length ?? 0,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_model != null) return;
    final given = widget.model;
    if (given != null) {
      _model = given;
    } else {
      final services = AppScope.of(context);
      final environment = services.environment;
      _environment = environment..addListener(_accountChanged);
      _ownsModel = true;
      _model = HistoryModel(
        api: services.pageApi,
        isLoggedIn: () => switch (environment.account) {
          LoggedOut() || LoginExpired() => false,
          LoggedIn() || AccountUnknown() => true,
        },
      );
    }
    unawaited(_model!.list.start());
  }

  /// Logging in elsewhere (or the account check finishing) while the page asks for a login loads the list.
  void _accountChanged() {
    final list = _model?.list;
    if (list == null || list.phase != PagedPhase.needsLogin) return;
    if (_environment?.account is LoggedIn) unawaited(list.refresh());
  }

  @override
  void dispose() {
    _environment?.removeListener(_accountChanged);
    _paging.dispose();
    _menu.dispose();
    if (_ownsModel) _model?.dispose();
    super.dispose();
  }

  Future<void> _login() async {
    final gate = widget.loginGate ?? AppScope.of(context).loginGate;
    final loggedIn = await gate.request(context);
    // The account change has usually reloaded the list already.
    final list = _model?.list;
    if (loggedIn && mounted && list != null && list.phase == PagedPhase.needsLogin) await list.refresh();
  }

  Future<void> _refresh() async {
    final message = await _model?.list.refresh();
    if (message != null && mounted) showToast(context, message);
  }

  void _openRow(HistoryItem item) {
    final route = HistoryModel.route(item);
    final open = widget.open;
    if (open != null) {
      open(context, route);
    } else {
      unawaited(openVideoPage(context, route));
    }
  }

  Future<void> _share(HistoryItem item) async {
    _menu.value = null;
    try {
      await widget.share(HistoryModel.shareLink(item));
    } catch (error) {
      Logger.shared.warn(LogCategory.ui, 'history share failed', {'error': '$error'});
      if (mounted) showToast(context, '分享失败');
    }
  }

  Future<void> _delete(HistoryItem item) async {
    _menu.value = null;
    final failure = await _model?.delete(item);
    if (failure != null && mounted) showToast(context, failure);
  }

  @override
  Widget build(BuildContext context) {
    final model = _model!;
    final top = MediaQuery.paddingOf(context).top;
    return ValueListenableBuilder<HistoryItem?>(
      valueListenable: _menu,
      builder: (context, open, page) => PopScope<Object?>(
        canPop: open == null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _menu.value = null;
        },
        child: page!,
      ),
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: BiliTheme.dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
        // Pushed on a plain page route with no Material above it, the words would otherwise inherit the app's
        // fallback style, a synthetic w900.
        child: DefaultTextStyle(
          style: _style(HistoryTheme.stateText, BiliColors.text),
          child: ColoredBox(
            color: BiliColors.card,
            child: Stack(
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(height: top),
                    const _TitleBar(),
                    SizedBox(
                      height: HistoryTheme.barHairline,
                      child: ColoredBox(color: HistoryTheme.divider),
                    ),
                    Expanded(
                      child: ListenableBuilder(listenable: model.list, builder: (context, _) => _body(model)),
                    ),
                  ],
                ),
                Positioned.fill(
                  child: HistorySheet(
                    item: _menu,
                    onShare: (item) => unawaited(_share(item)),
                    onDelete: (item) => unawaited(_delete(item)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _body(HistoryModel model) {
    final list = model.list;
    if (list.phase == PagedPhase.needsLogin) return _LoggedOut(onLogin: () => unawaited(_login()));
    if (list.items.isEmpty) {
      final error = list.error;
      if (error != null && !list.refreshing) {
        return _Failed(message: error, onRetry: () => unawaited(list.retry()));
      }
      if (list.phase == PagedPhase.ended && !list.refreshing) {
        return const Center(key: ValueKey('history-empty'), child: _StateText('还没有看过视频'));
      }
      return const Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: EdgeInsets.only(top: LoadingTvTheme.stateTop),
          child: LoadingTvState(key: ValueKey('history-loading')),
        ),
      );
    }
    final sections = model.sections;
    return _paging.listen(
      CustomScrollView(
        key: const ValueKey('history-list'),
        physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
        slivers: [
          ReleaseRefreshControl(onRefresh: _refresh),
          for (final section in sections)
            SliverMainAxisGroup(
              slivers: [
                SliverPersistentHeader(pinned: true, delegate: _SectionHeader(section.title)),
                SliverList.builder(
                  itemCount: section.items.length,
                  itemBuilder: (context, index) {
                    final item = section.items[index];
                    return _HistoryRow(
                      key: ValueKey('history-${item.id}'),
                      item: item,
                      time: model.timeLabel(item),
                      last: index == section.items.length - 1,
                      onOpen: () => _openRow(item),
                      onMore: () => _menu.value = item,
                    );
                  },
                ),
              ],
            ),
          SliverToBoxAdapter(
            child: _Footer(
              loading: list.loadingMore,
              error: list.moreError,
              isEnd: list.phase == PagedPhase.ended,
              onRetry: () => unawaited(list.retry()),
            ),
          ),
          SliverToBoxAdapter(child: SizedBox(height: MediaQuery.paddingOf(context).bottom)),
        ],
      ),
    );
  }
}

TextStyle _style(double size, Color color, {FontWeight weight = HistoryTheme.textWeight, double? height}) => TextStyle(
  fontFamily: BiliFonts.family,
  fontFamilyFallback: BiliFonts.fallback,
  fontSize: size,
  fontWeight: weight,
  color: color,
  height: height,
  leadingDistribution: height == null ? null : TextLeadingDistribution.even,
  letterSpacing: 0,
  decoration: TextDecoration.none,
);

class _TitleBar extends StatelessWidget {
  const _TitleBar();

  @override
  Widget build(BuildContext context) => SizedBox(
    height: HistoryTheme.barHeight,
    child: Stack(
      alignment: Alignment.center,
      children: [
        Text('历史记录', style: _style(HistoryTheme.titleText, BiliColors.text, weight: HistoryTheme.titleWeight)),
        Positioned(
          left: HistoryTheme.backTipX + HistoryTheme.backWidth / 2 - HistoryTheme.backTarget / 2,
          top: 0,
          bottom: 0,
          width: HistoryTheme.backTarget,
          child: Semantics(
            button: true,
            label: '返回',
            onTap: () => unawaited(Navigator.of(context).maybePop()),
            excludeSemantics: true,
            child: GestureDetector(
              key: const ValueKey('history-back'),
              behavior: HitTestBehavior.opaque,
              onTap: () => unawaited(Navigator.of(context).maybePop()),
              child: const CustomPaint(painter: HistoryBackPainter()),
            ),
          ),
        ),
      ],
    ),
  );
}

class _SectionHeader extends SliverPersistentHeaderDelegate {
  const _SectionHeader(this.title);

  final String title;

  @override
  double get minExtent => HistoryTheme.headerHeight;

  @override
  double get maxExtent => HistoryTheme.headerHeight;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) => ColoredBox(
    color: BiliColors.card,
    child: Padding(
      padding: const EdgeInsets.only(left: HistoryTheme.headerInset, top: HistoryTheme.headerTextTop),
      child: Align(
        alignment: Alignment.topLeft,
        child: Text(title, style: _style(HistoryTheme.headerText, BiliColors.text, height: 1)),
      ),
    ),
  );

  @override
  bool shouldRebuild(_SectionHeader oldDelegate) => oldDelegate.title != title;
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({
    super.key,
    required this.item,
    required this.time,
    required this.last,
    required this.onOpen,
    required this.onMore,
  });

  final HistoryItem item;
  final String time;
  final bool last;
  final VoidCallback onOpen;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    const textLeft = HistoryTheme.gutter + HistoryTheme.coverWidth + HistoryTheme.textGap;
    const coverBottom = HistoryTheme.rowPadTop + HistoryTheme.coverHeight;
    const metaRoom = HistoryTheme.moreCentreRight + HistoryTheme.moreTarget / 2;
    const metaTop = coverBottom + HistoryTheme.metaBottom - HistoryTheme.metaLine * 2 - HistoryTheme.metaGap;
    final titleStyle = _style(
      HistoryTheme.rowTitleText,
      HistoryTheme.rowTitle,
      height: HistoryTheme.rowTitleLine / HistoryTheme.rowTitleText,
    );
    return SizedBox(
      height: HistoryTheme.rowHeight,
      child: Stack(
        children: [
          Positioned.fill(
            child: Semantics(
              button: true,
              label: '${item.title}，${item.ownerName}，${HistoryModel.progressLabel(item)}',
              onTap: onOpen,
              excludeSemantics: true,
              child: PressHighlight(onTap: onOpen, child: const SizedBox.expand()),
            ),
          ),
          Positioned(
            left: HistoryTheme.gutter,
            top: HistoryTheme.rowPadTop,
            width: HistoryTheme.coverWidth,
            height: HistoryTheme.coverHeight,
            child: IgnorePointer(child: _Cover(item: item)),
          ),
          Positioned(
            left: textLeft,
            right: HistoryTheme.titleRight,
            top: HistoryTheme.rowPadTop + HistoryTheme.rowTitleTop,
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: Text(
                  item.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: titleStyle,
                  strutStyle: BiliFonts.strut(titleStyle),
                ),
              ),
            ),
          ),
          Positioned(
            left: textLeft,
            right: metaRoom,
            top: metaTop,
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _MetaLine(glyph: const HistoryUpGlyph(), text: item.ownerName),
                    const SizedBox(height: HistoryTheme.metaGap),
                    _MetaLine(glyph: HistoryDeviceGlyph(item.deviceKind), text: time),
                  ],
                ),
              ),
            ),
          ),
          if (item.ownerMid > 0 && item.ownerName.isNotEmpty)
            Positioned(
              left: textLeft,
              right: metaRoom,
              top: metaTop - _nameSlopAbove,
              height: _nameSlopAbove + HistoryTheme.metaLine + _nameSlopBelow,
              child: Align(
                alignment: Alignment.topLeft,
                child: _UploaderName(item: item),
              ),
            ),
          Positioned(
            right: HistoryTheme.moreCentreRight - HistoryTheme.moreTarget / 2,
            width: HistoryTheme.moreTarget,
            top: coverBottom + HistoryTheme.metaBottom - HistoryTheme.metaLine / 2 - HistoryTheme.moreTarget / 2,
            height: HistoryTheme.moreTarget,
            child: Semantics(
              button: true,
              label: '更多操作',
              onTap: onMore,
              excludeSemantics: true,
              child: GestureDetector(
                key: ValueKey('history-more-${item.id}'),
                behavior: HitTestBehavior.opaque,
                onTap: onMore,
                child: const CustomPaint(painter: HistoryMorePainter()),
              ),
            ),
          ),
          if (!last)
            Positioned(
              left: HistoryTheme.gutter,
              right: 0,
              bottom: 0,
              height: HistoryTheme.hairline,
              child: ColoredBox(color: HistoryTheme.divider),
            ),
        ],
      ),
    );
  }
}

const _nameSlopAbove = 6.0;

// Half the gap, so the time line under it stays the row's.
const _nameSlopBelow = HistoryTheme.metaGap / 2;

/// The uploader's UP glyph and name as one target over the drawn line, as wide as the name: the uploader's space.
class _UploaderName extends StatelessWidget {
  const _UploaderName({required this.item});

  final HistoryItem item;

  static const _lead = HistoryTheme.glyphBox + HistoryTheme.glyphGap;

  /// The width [_MetaLine] gives the name, measured the way its Text lays it out.
  double _nameWidth(BuildContext context, double room) {
    final style = DefaultTextStyle.of(context).style
        .merge(_style(HistoryTheme.metaText, HistoryTheme.meta, height: HistoryTheme.metaLine / HistoryTheme.metaText));
    final painter = TextPainter(
      text: TextSpan(text: item.ownerName, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      strutStyle: BiliFonts.strut(style),
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: room);
    final width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    void open() => openUploader(
      context,
      UploaderRef(mid: item.ownerMid, name: item.ownerName, face: item.ownerFace.isEmpty ? null : item.ownerFace),
    );
    return LayoutBuilder(
      builder: (context, constraints) => Semantics(
        button: true,
        label: item.ownerName,
        onTap: open,
        excludeSemantics: true,
        child: GestureDetector(
          key: ValueKey('history-uploader-${item.id}'),
          behavior: HitTestBehavior.opaque,
          onTap: open,
          child: SizedBox(
            width: _lead + _nameWidth(context, math.max(0, constraints.maxWidth - _lead)),
            height: _nameSlopAbove + HistoryTheme.metaLine + _nameSlopBelow,
          ),
        ),
      ),
    );
  }
}

class _MetaLine extends StatelessWidget {
  const _MetaLine({required this.glyph, required this.text});

  final Widget glyph;
  final String text;

  @override
  Widget build(BuildContext context) {
    final style = _style(
      HistoryTheme.metaText,
      HistoryTheme.meta,
      height: HistoryTheme.metaLine / HistoryTheme.metaText,
    );
    return SizedBox(
      height: HistoryTheme.metaLine,
      child: Row(
        children: [
          SizedBox(width: HistoryTheme.glyphBox, height: HistoryTheme.metaLine, child: glyph),
          const SizedBox(width: HistoryTheme.glyphGap),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
              strutStyle: BiliFonts.strut(style),
            ),
          ),
        ],
      ),
    );
  }
}

class _Cover extends StatelessWidget {
  const _Cover({required this.item});

  final HistoryItem item;

  @override
  Widget build(BuildContext context) {
    final fraction = HistoryModel.progressFraction(item);
    return ClipRRect(
      borderRadius: BorderRadius.circular(HistoryTheme.coverRadius),
      child: Stack(
        fit: StackFit.expand,
        children: [
          RemoteImage(
            item.cover,
            size: const Size(HistoryTheme.coverWidth, HistoryTheme.coverHeight),
            cover: true,
            preset: CoverPreset.history,
          ),
          Positioned(
            right: HistoryTheme.pillRight,
            bottom: HistoryTheme.pillBottom,
            height: HistoryTheme.pillHeight,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: HistoryTheme.pillFill,
                borderRadius: BorderRadius.circular(HistoryTheme.pillRadius),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: HistoryTheme.pillPadX),
                child: Center(
                  widthFactor: 1,
                  child: Text(
                    HistoryModel.progressLabel(item),
                    key: const ValueKey('history-progress'),
                    style: _style(HistoryTheme.pillText, HistoryTheme.pillInk, height: 1),
                  ),
                ),
              ),
            ),
          ),
          if (fraction > 0)
            Positioned(
              left: 0,
              bottom: 0,
              height: HistoryTheme.progressHeight,
              width: math.max(fraction * HistoryTheme.coverWidth, HistoryTheme.progressMin),
              child: ColoredBox(key: const ValueKey('history-progress-line'), color: HistoryTheme.progress),
            ),
        ],
      ),
    );
  }
}

class _StateText extends StatelessWidget {
  const _StateText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, textAlign: TextAlign.center, style: _style(HistoryTheme.stateText, HistoryTheme.stateInk));
}

class _PinkButton extends StatelessWidget {
  const _PinkButton({
    super.key,
    required this.label,
    required this.onTap,
    required this.text,
    required this.height,
    required this.padX,
  });

  final String label;
  final VoidCallback onTap;
  final double text;
  final double height;
  final double padX;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: label,
    onTap: onTap,
    excludeSemantics: true,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        height: height,
        padding: EdgeInsets.symmetric(horizontal: padX),
        decoration: ShapeDecoration(color: BiliColors.pink, shape: const StadiumBorder()),
        child: Center(
          widthFactor: 1,
          child: Text(label, style: _style(text, BiliColors.onPink, weight: HistoryTheme.buttonWeight)),
        ),
      ),
    ),
  );
}

class _LoggedOut extends StatelessWidget {
  const _LoggedOut({required this.onLogin});

  final VoidCallback onLogin;

  @override
  Widget build(BuildContext context) => Center(
    key: const ValueKey('history-logged-out'),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const _StateText('登录后查看历史记录'),
        const SizedBox(height: HistoryTheme.stateGap),
        _PinkButton(
          key: const ValueKey('history-login'),
          label: '登录',
          onTap: onLogin,
          text: HistoryTheme.loginText,
          height: HistoryTheme.loginHeight,
          padX: HistoryTheme.loginPadX,
        ),
      ],
    ),
  );
}

class _Failed extends StatelessWidget {
  const _Failed({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    key: const ValueKey('history-failed'),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: HistoryTheme.gutter),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _StateText(message),
          const SizedBox(height: HistoryTheme.stateGap),
          _PinkButton(
            key: const ValueKey('history-retry'),
            label: '重试',
            onTap: onRetry,
            text: HistoryTheme.retryText,
            height: HistoryTheme.retryHeight,
            padX: HistoryTheme.retryPadX,
          ),
        ],
      ),
    ),
  );
}

/// Under the list: the spinner while the next page loads, 没有更多了, or 加载失败，点击重试.
class _Footer extends StatelessWidget {
  const _Footer({required this.loading, required this.error, required this.isEnd, required this.onRetry});

  final bool loading;
  final String? error;
  final bool isEnd;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    const padding = EdgeInsets.symmetric(vertical: HistoryTheme.footerPad);
    final style = _style(HistoryTheme.footerText, HistoryTheme.footerInk);
    if (error != null) {
      return Semantics(
        key: const ValueKey('history-footer-retry'),
        button: true,
        label: '加载失败，点击重试',
        onTap: onRetry,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onRetry,
          child: Padding(
            padding: padding,
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: '加载失败，', style: style),
                  TextSpan(
                    text: '点击重试',
                    style: style.copyWith(color: BiliColors.link),
                  ),
                ],
              ),
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }
    if (isEnd) {
      return Padding(
        padding: padding,
        child: Text('没有更多了', key: const ValueKey('history-end'), textAlign: TextAlign.center, style: style),
      );
    }
    return Padding(
      padding: padding,
      child: SizedBox(
        height: HistoryTheme.spinnerRadius * 2,
        child: loading ? const CupertinoActivityIndicator(radius: HistoryTheme.spinnerRadius) : null,
      ),
    );
  }
}

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_environment.dart';
import '../app/app_scope.dart';
import '../app/form_factor.dart';
import '../app/interface_prefs.dart';
import '../dynamic/follow_tab/face_sheet.dart';
import '../dynamic/follow_tab/follow_badge.dart';
import '../dynamic/follow_tab/follow_tab_page.dart';
import '../me/me_page.dart';
import '../message/message_model.dart';
import '../message/message_page.dart';
import '../shared/theme.dart';
import '../shared/toast.dart';
import '../settings/icon_notice.dart';
import '../sideload/sideload_prompts.dart';
import '../skin/skin.dart';
import '../skin/skin_model.dart';
import 'glass_bar.dart';
import 'home_page.dart';
import 'home_tab_bar.dart';

/// The bottom bar's places: 首页, 关注, 消息 and 我的 kept alive side by side, the bar under them (01, 02, 127). A bar dressed
/// by the equipped 装扮 lies over the pages' bottom instead, so they show behind its picture (109, 110), and so does
/// the phone's glass bar (界面设置's 液态玻璃底栏), which takes no 装扮 and on iOS is the system's own tab bar. 关注's
/// face sheet lies over everything, the bar included (139), and a sideloaded install's alerts over that (the
/// reminder question at launch, a release's change list when its banner is tapped).
/// 消息's counts start with the shell; their total
/// is the bar's badge (211), and a tapped 私信 notification shows 消息. 关注's count (238) starts with it too, and isn't
/// drawn while 关注 shows. The iPad has no 消息 and no count on 动态.
class MainShell extends StatefulWidget {
  const MainShell({super.key, this.developerPage, this.initialLink, @visibleForTesting this.skin});

  final WidgetBuilder? developerPage;

  /// Passed to 首页 (`--play=` on the PC).
  final String? initialLink;

  /// The equipped 装扮 in place of [AppServices.skin], for 首页, the bar and 我的 alike.
  final SkinModel? skin;

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> with SingleTickerProviderStateMixin {
  final _reloads = _Reloads();
  final _followReloads = _Reloads();
  final _followCountReloads = _Reloads();
  final _messageReloads = _Reloads();
  final _faceSheet = FaceSheetController();
  HomeTab _tab = HomeTab.home;
  MessageModel? _messages;
  FollowBadge? _followBadge;
  AppEnvironment? _environment;
  int _session = 0;
  int _observedGeneration = 0;
  int? _activeMid;
  bool _initialLink = true;

  /// What the bar's counts follow: 消息's, and on the phone 关注's.
  late Listenable _counts;

  /// The glass bar's surface is plain while the face sheet is up and while it closes: the sheet's full-screen frost
  /// over the native glass makes iOS draw the capsule's ends square. [_faceSheet] turns closed as the close starts, so
  /// the frost's fade is waited out on a motion of the sheet's own length, ticking in step with it.
  late final AnimationController _sheetClosing;
  final _plainBar = ValueNotifier(false);
  bool _sheetOpen = false;

  /// Whether iOS has made the glass bar's own tab bar: while it shows, the Flutter row stays away.
  final _nativeBar = ValueNotifier(false);
  InterfacePrefs? _prefs;

  /// Reduce Motion as the last build saw it: the sheet then closes at once.
  bool _still = false;

  @override
  void initState() {
    super.initState();
    _sheetClosing = AnimationController(vsync: this, duration: DynamicFeedTheme.sheetOut)
      ..addStatusListener((status) {
        if (status.isCompleted) _plainBar.value = _faceSheet.isOpen;
      });
    _faceSheet.addListener(_sheetChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final services = AppScope.of(context);
    final prefs = services.interfacePrefs;
    if (!identical(_prefs, prefs)) {
      _prefs?.removeListener(_prefsChanged);
      _prefs = prefs..addListener(_prefsChanged);
    }
    final environment = services.environment;
    if (!identical(_environment, environment)) {
      _environment?.sessions.removeListener(_sessionChanged);
      _environment?.removeListener(_accountStateChanged);
      _environment = environment;
      _session = environment.sessionGeneration;
      _observedGeneration = environment.sessionGeneration;
      _activeMid = environment.activeAccountMid;
      environment.sessions.addListener(_sessionChanged);
      environment.addListener(_accountStateChanged);
    }
    if (_messages != null) return;
    final messages = _messages = services.messages;
    _counts = messages;
    // The iPad's bar has no 消息 and no count on 动态: nothing asks for either, and a tapped 私信 notification only
    // opens the app.
    if (FormFactor.of(context).isPad) return;
    messages
      ..start()
      ..showRequests.addListener(_showMessages);
    final followBadge = _followBadge = services.followBadge;
    followBadge.start();
    _counts = Listenable.merge([messages, followBadge]);
  }

  void _accountStateChanged() {
    if (_environment!.sessionGeneration == _observedGeneration) {
      _activeMid = _environment!.activeAccountMid;
    }
  }

  void _sessionChanged() {
    if (!mounted) return;
    _faceSheet.close();
    final previous = _activeMid;
    _activeMid = _environment!.activeAccountMid;
    _observedGeneration = _environment!.sessionGeneration;
    // Guest login/logout already refresh their mounted pages. A remembered-account replacement must rebuild
    // them even though both sides read logged in; the switcher's destination is 我的.
    if (!_environment!.hasAccountVault || previous == null || _activeMid == null) return;
    setState(() {
      _session = _environment!.sessionGeneration;
      _tab = HomeTab.mine;
      _initialLink = false;
    });
  }

  @override
  void dispose() {
    _messages?.showRequests.removeListener(_showMessages);
    _prefs?.removeListener(_prefsChanged);
    _nativeBar.dispose();
    _environment?.sessions.removeListener(_sessionChanged);
    _environment?.removeListener(_accountStateChanged);
    _reloads.dispose();
    _followReloads.dispose();
    _followCountReloads.dispose();
    _messageReloads.dispose();
    _faceSheet.dispose();
    _sheetClosing.dispose();
    _plainBar.dispose();
    super.dispose();
  }

  /// Switched on again, the bar is a new one, not made yet.
  void _prefsChanged() {
    if (!_prefs!.glassBar) _nativeBar.value = false;
  }

  void _sheetChanged() {
    final open = _faceSheet.isOpen;
    if (open != _sheetOpen) {
      _sheetOpen = open;
      if (open) {
        _sheetClosing.reset();
      } else if (!_still) {
        unawaited(_sheetClosing.forward(from: 0));
      }
    }
    _plainBar.value = open || _sheetClosing.isAnimating;
  }

  /// Already on 消息, the page checks again by itself.
  void _showMessages() {
    if (!mounted) return;
    _faceSheet.close();
    if (_tab != HomeTab.messages) setState(() => _tab = HomeTab.messages);
  }

  /// 首页 again on 首页 refreshes its page on screen, and 关注 again on 关注 its list, closing the face sheet first (a
  /// guess: no recording); coming back from another place only shows it, where it was. 关注 opened over its count also
  /// clears the count and refreshes its list.
  void _tapped(HomeTab tab) {
    switch (tab) {
      case HomeTab.home when _tab == HomeTab.home:
        _reloads.request();
      case HomeTab.follow when _tab == HomeTab.follow:
        _faceSheet.close();
        _followReloads.request();
      case HomeTab.messages when _tab == HomeTab.messages:
        _messageReloads.request();
      case HomeTab.home || HomeTab.follow || HomeTab.messages || HomeTab.mine:
        if (tab == _tab) return;
        _faceSheet.close();
        if (tab == HomeTab.follow && (_followBadge?.count ?? 0) > 0) {
          _followBadge!.clear();
          _followCountReloads.request();
        }
        setState(() => _tab = tab);
      case HomeTab.post:
        showToast(context, '暂未开放');
    }
  }

  @override
  Widget build(BuildContext context) {
    final services = AppScope.of(context);
    return ListenableBuilder(
      listenable: services.interfacePrefs,
      builder: (context, _) => ValueListenableBuilder<Skin?>(
        valueListenable: widget.skin ?? services.skin,
        builder: (context, skin, _) => _build(context, skin),
      ),
    );
  }

  Widget _build(BuildContext context, Skin? skin) {
    final mine = _tab == HomeTab.mine;
    final follow = _tab == HomeTab.follow;
    final messages = _tab == HomeTab.messages;
    final media = MediaQuery.of(context);
    _still = MediaQuery.disableAnimationsOf(context);
    final glass = GlassBar.shows(AppScope.of(context).interfacePrefs, FormFactor.of(context));
    // Gone for a reason other than its switch (the window stopped reading as a phone), the next bar is a new one too.
    if (!glass && _nativeBar.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _nativeBar.value = false;
      });
    }
    final dressed = !glass && HomeTabBar.dresses(skin);
    final bar = glass
        ? GlassBarTheme.extent(media.padding.bottom)
        : HomeTabBar.heightOf(context) + media.padding.bottom;
    // Under a dressed bar the pages run to the screen's bottom, inset by the stock bar, so lists end above its row
    // and scroll on behind its picture; under the glass bar, inset by the capsule, behind the glass.
    final pages = dressed || glass
        ? media.copyWith(
            padding: media.padding.copyWith(bottom: bar),
            viewPadding: media.viewPadding.copyWith(bottom: bar),
          )
        : media.removePadding(removeBottom: true);
    return Material(
      color: HomeTabBarTheme.bar,
      child: Stack(
        children: [
          Positioned(
            left: 0,
            top: 0,
            right: 0,
            bottom: dressed || glass ? 0 : bar,
            child: MediaQuery(
              data: pages,
              child: IndexedStack(
                index: switch (_tab) {
                  HomeTab.home || HomeTab.post => 0,
                  HomeTab.follow => 1,
                  HomeTab.messages => 2,
                  HomeTab.mine => 3,
                },
                sizing: StackFit.expand,
                children: [
                  _Place(
                    key: ValueKey('home-$_session'),
                    shown: _tab == HomeTab.home,
                    child: HomePage(
                      developerPage: widget.developerPage,
                      initialLink: _initialLink ? widget.initialLink : null,
                      reloads: _reloads,
                      skin: skin,
                    ),
                  ),
                  _Place(
                    key: ValueKey('follow-$_session'),
                    shown: follow,
                    child: FollowTabPage(
                      active: follow,
                      faceSheet: _faceSheet,
                      reloads: _followReloads,
                      countReloads: _followCountReloads,
                      skin: skin,
                    ),
                  ),
                  _Place(
                    key: ValueKey('messages-$_session'),
                    shown: messages,
                    child: MessagePage(active: messages, skin: skin, reloads: _messageReloads),
                  ),
                  _Place(
                    shown: mine,
                    child: AnnotatedRegion<SystemUiOverlayStyle>(
                      value: BiliTheme.dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
                      child: MePage(active: mine, developerPage: widget.developerPage, skin: widget.skin),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (glass)
            // Keyed, so the layers above keep their state as the switch comes and goes.
            Positioned(
              key: const ValueKey('glass-bar'),
              left: GlassBarTheme.side - GlassBarTheme.room,
              right: GlassBarTheme.side - GlassBarTheme.room,
              bottom: GlassBarTheme.bottom(media.padding.bottom) - GlassBarTheme.room,
              height: GlassBarTheme.height + 2 * GlassBarTheme.room,
              child: ListenableBuilder(
                listenable: Listenable.merge([_counts, _plainBar]),
                builder: (context, _) => GlassBarSurface(
                  plain: _plainBar.value,
                  selected: _tab,
                  onTap: _tapped,
                  messageBadge: _messages!.badge,
                  followBadge: follow ? 0 : _followBadge?.count ?? 0,
                  onNative: () => _nativeBar.value = true,
                ),
              ),
            ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: ListenableBuilder(
              listenable: Listenable.merge([_counts, _plainBar, _nativeBar]),
              // The system's tab bar draws the places itself; the row comes back with the plain capsule.
              builder: (context, _) => Offstage(
                offstage: glass && _nativeBar.value && !_plainBar.value,
                child: HomeTabBar(
                  selected: _tab,
                  onTap: _tapped,
                  onPartition: () => showToast(context, '暂未开放'),
                  skin: skin,
                  glass: glass,
                  messageBadge: _messages!.badge,
                  followBadge: follow ? 0 : _followBadge?.count ?? 0,
                ),
              ),
            ),
          ),
          Positioned.fill(child: FaceSheetLayer(controller: _faceSheet)),
          Positioned.fill(child: SideloadPrompts(model: AppScope.of(context).sideload)),
          IconNoticePrompt(notice: AppScope.of(context).iconNotice, host: AppScope.of(context).appIcons),
        ],
      ),
    );
  }
}

/// A place kept alive while hidden: still, and out of Hero flights, which an [IndexedStack] doesn't stop. Otherwise a
/// hidden 推荐 cover flies over 我的 to or from a pushed page holding the same tag (a space row's `cover-<bvid>`).
class _Place extends StatelessWidget {
  const _Place({super.key, required this.shown, required this.child});

  final bool shown;
  final Widget child;

  @override
  Widget build(BuildContext context) => TickerMode(
    enabled: shown,
    child: HeroMode(enabled: shown, child: child),
  );
}

class _Reloads extends ChangeNotifier {
  void request() => notifyListeners();
}

import 'dart:async';

import 'package:bili_core/api.dart' show FeedCard, VideoDetail;
import 'package:bili_core/devlog.dart';
import 'package:bili_core/logic.dart' show GestureMath;
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../app/app_scope.dart';
import '../player/bili_player.dart';
import '../player_ui/chrome_state.dart';
import '../player_ui/player_loading.dart';
import '../player_ui/seek_bar.dart';
import '../playback/playback_controller.dart';
import '../settings/autoplay_policy.dart';
import '../shared/theme.dart';
import '../video/page_playback.dart';
import '../video/pip_keeper.dart';
import '../video/player_prefs.dart';
import '../video/player_session.dart';
import '../video/video_page.dart';
import '../video/video_route.dart';

/// The big cards' sound and 弹, kept for the app's run: with danmaku at launch, as the official app starts them, and
/// muted unless 大卡默认声音 says 默认打开.
abstract final class FeedInlineChoices {
  /// 大卡默认声音 takes effect at the next launch (重启后生效, 170): the first read takes it, after main has loaded the
  /// prefs, and 首页 reads it at launch.
  static final sound = ValueNotifier<bool>(PlayerPrefs.shared.bigCardSound);
  static final danmaku = ValueNotifier<bool>(true);

  @visibleForTesting
  static void reset() {
    sound.value = false;
    danmaku.value = true;
  }
}

/// What an inline player plays: a 推荐 big card's video, or a 动态 card's.
@immutable
final class InlineVideo {
  const InlineVideo({required this.bvid, this.cid = 0, this.title = '', this.duration = 0, this.detail});

  InlineVideo.of(FeedCard card, {VideoDetail? detail})
    : this(bvid: card.bvid, cid: card.cid, title: card.title, duration: card.duration, detail: detail);

  final String bvid;
  final VideoDetail? detail;

  /// 0 when unknown: the player asks for the first part's.
  final int cid;
  final String title;

  /// Seconds; 0 when unknown.
  final int duration;
}

/// Which of 自动播放设置's rules a host's cards follow.
enum InlineAutoplay {
  /// 首页自动播放 (179): 推荐's big cards.
  home('home'),

  /// 动态视频是否自动播放 (178): 动态's video cards, and every other list's.
  list('dynamic');

  const InlineAutoplay(this.logName);

  final String logName;

  /// Why [AutoplayPolicy.shared] holds these cards now, or null when they may play by themselves.
  String? held() {
    final policy = AutoplayPolicy.shared;
    if (this == home ? policy.home : policy.list) return null;
    final prefs = PlayerPrefs.shared;
    return switch (this == home ? prefs.homeAutoplay : prefs.listAutoplay) {
      AutoplayChoice.off => 'off',
      _ when policy.onCellular == null => 'unknown',
      AutoplayChoice.wifiOnly => 'wifiOnly',
      // Held only by 流量网络下自动播放 off, on mobile data.
      AutoplayChoice.always => 'cellular',
    };
  }
}

/// A big card as [FeedInlineHost] sees it.
abstract interface class FeedInlineCard {
  /// Its video box on screen, in global coordinates; null before it is laid out.
  Rect? videoRect();

  /// Whether the list it sits in is being dragged or flung; null outside a scrolling list.
  ValueListenable<bool>? scrolling();

  void inlinePlay();

  /// Held where it is, its player kept a while for a quick return.
  void inlinePause();

  /// Its player let go at once; a later play starts again where it stood.
  void inlineRelease();
}

/// The list [context] scrolls in, as [FeedInlineCard.scrolling] reports it.
ValueListenable<bool>? scrollingOf(BuildContext context) =>
    context.findAncestorStateOfType<ScrollableState>()?.position.isScrollingNotifier;

/// Which of 推荐's cards plays: the one with the most of its video box on screen, at least
/// [FeedBigCardTheme.visibleToPlay] for a new focus and over [FeedBigCardTheme.visibleToKeepPlaying] to retain it.
/// Visibility is checked while the list scrolls, while 首页 shows with nothing over it and the app is in front. One at a time, and
/// only while [autoplay]'s rule lets it, read at each settle: a choice changed in 设置 applies once the list shows again,
/// a change of network at once. A card that stops being the one is let go when another takes over or the app leaves,
/// and only paused (for [FeedBigCardTheme.releaseAfter]) while nothing plays in its place. A new card starts only once
/// its list has rested [FeedBigCardTheme.startAfterRest].
class FeedInlineHost extends ChangeNotifier with WidgetsBindingObserver {
  FeedInlineHost({required this.viewport, required this._pip, required this.autoplay, Logger? logger})
    : _logger = logger ?? Logger.shared {
    _pip.addListener(settleSoon);
    _policy.addListener(settleSoon);
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state != AppLifecycleState.hidden && state != AppLifecycleState.paused;
  }

  /// The part of the screen the feed shows its cards in, in global coordinates.
  final Rect? Function() viewport;

  /// While a page's video is in the small window (or kept for it), no card plays: one video at a time.
  final PipKeeper _pip;

  final InlineAutoplay autoplay;
  final Logger _logger;
  final _policy = AutoplayPolicy.shared;

  /// Why the last card that would have played was held, until one plays; logged when it changes.
  String? _heldFor;

  /// Where each video stood when its player was let go or its page closed, so the card starts again there.
  final positions = <String, double>{};

  /// Upload dates and avatars missing from feed cards, fetched near the viewport.
  final metadata = <String, Future<VideoDetail>>{};

  final _cards = <FeedInlineCard>{};
  FeedInlineCard? _playing;

  /// The lists the cards sit in, heard so a start waits for them to rest: a card passed on the way, or a fling caught
  /// by a finger and dragged on, would otherwise start a player only to throw it away.
  final _lists = <ValueListenable<bool>>{};
  bool _moving = false;

  /// From the lists coming to rest until a new card may start.
  Timer? _rest;
  bool _shown = false;
  bool _foreground = true;
  bool _queued = false;
  bool _disposed = false;
  bool _scrolling = false;

  @visibleForTesting
  FeedInlineCard? get playing => _playing;

  /// Exposure waits until scrolling rests; covered/background tiles never count.
  bool get allowsExposure => _shown && _foreground && !_pip.showing && !_moving && _rest == null;

  /// 首页 is the tab shown and no route is over it (a page, a sheet, ⋮'s menu).
  set shown(bool value) {
    if (value == _shown) return;
    _shown = value;
    settleSoon();
  }

  void register(FeedInlineCard card) {
    _cards.add(card);
    settleSoon();
  }

  void unregister(FeedInlineCard card) {
    _cards.remove(card);
    if (identical(_playing, card)) {
      _playing = null;
      settleSoon();
    }
  }

  /// Listen to the outer list, including ballistic scrolling. A fresh gesture cancels the idle wait.
  bool onScroll(ScrollNotification notification) {
    if (notification.depth != 0 || _disposed) return false;
    if (notification is ScrollStartNotification ||
        notification is ScrollUpdateNotification ||
        notification is OverscrollNotification) {
      _scrolling = true;
      _listsMoved();
      settleSoon();
    } else if (notification is ScrollEndNotification) {
      _scrolling = false;
      _listsMoved();
      settleSoon();
    }
    return false;
  }

  /// After the frame being built, once everything has its place.
  void settleSoon() {
    if (_queued || _disposed) return;
    _queued = true;
    SchedulerBinding.instance
      ..addPostFrameCallback((_) {
        _queued = false;
        if (!_disposed) settle();
      })
      ..ensureVisualUpdate();
  }

  void settle() {
    if (_disposed) return;
    _hearLists();
    final area = _shown && _foreground && !_pip.showing ? viewport() : null;
    FeedInlineCard? best;
    var bestShare = 0.0;
    var playingSeen = false;
    var bestTop = double.infinity;
    if (area != null) {
      for (final card in _cards) {
        final box = card.videoRect();
        if (box == null || box.isEmpty || !box.overlaps(area)) continue;
        final seen = box.intersect(area);
        final share = (seen.width * seen.height) / (box.width * box.height);
        final active = identical(card, _playing);
        final eligible = active
            ? share > FeedBigCardTheme.visibleToKeepPlaying
            : share >= FeedBigCardTheme.visibleToPlay;
        if (!eligible) continue;
        if (active) playingSeen = true;
        if (share > bestShare || (share == bestShare && box.top < bestTop)) {
          best = card;
          bestShare = share;
          bestTop = box.top;
        }
      }
    }
    if (best != null) {
      final held = autoplay.held();
      if (held != null && held != _heldFor) {
        _logger.info(LogCategory.player, 'inline autoplay held', {'list': autoplay.logName, 'reason': held});
      }
      _heldFor = held;
      if (held != null) best = null;
    }
    // Nothing new starts until the lists have rested; the card playing goes on while enough of it shows.
    if (best != null && !identical(best, _playing) && (_moving || _rest != null)) {
      best = playingSeen ? _playing : null;
    }
    for (final card in List.of(_cards)) {
      if (identical(card, best)) continue;
      if (best != null || !_foreground) {
        card.inlineRelease();
      } else {
        card.inlinePause();
      }
    }
    _playing = best;
    best?.inlinePlay();
    notifyListeners();
  }

  void _hearLists() {
    final lists = {for (final card in _cards) ?card.scrolling()};
    for (final list in _lists.difference(lists)) {
      list.removeListener(_listsMoved);
    }
    for (final list in lists.difference(_lists)) {
      list.addListener(_listsMoved);
    }
    _lists
      ..clear()
      ..addAll(lists);
    _listsMoved();
  }

  void _listsMoved() {
    final moving = _scrolling || _lists.any((list) => list.value);
    if (moving == _moving || _disposed) return;
    _moving = moving;
    _rest?.cancel();
    _rest = moving
        ? null
        : Timer(FeedBigCardTheme.startAfterRest, () {
            _rest = null;
            settleSoon();
          });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state != AppLifecycleState.hidden && state != AppLifecycleState.paused;
    if (foreground == _foreground) return;
    _foreground = foreground;
    if (foreground) {
      settleSoon();
    } else {
      settle();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pip.removeListener(settleSoon);
    _policy.removeListener(settleSoon);
    for (final list in _lists) {
      list.removeListener(_listsMoved);
    }
    _lists.clear();
    _rest?.cancel();
    _rest = null;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}

/// One big card's video (122, 123): a playback of the app's own ([PagePlayback], inline) on the shared engine, muted
/// unless [FeedInlineChoices.sound] says otherwise. Paused it keeps its player, and plays on from there; paused for
/// [FeedBigCardTheme.releaseAfter] it lets it go. At its end it starts over, as the official card does (125). No
/// watch reports while it plays inline: they start when a page takes it over ([handOver]).
class FeedInlinePlayback extends ChangeNotifier {
  FeedInlinePlayback({
    required this._services,
    required this.video,
    required this._startAt,
    required this._released,
    Logger? logger,
  }) : _logger = logger ?? Logger.shared {
    FeedInlineChoices.sound.addListener(_applySound);
    _services.danmakuSettings.addListener(_applyFilter);
    _services.blockRules.addListener(_applyFilter);
  }

  final AppServices _services;
  final InlineVideo video;

  /// Where a new player starts.
  final double Function() _startAt;

  /// Hears where the video stood when its player was let go.
  final void Function(double seconds) _released;
  final Logger _logger;

  PagePlayback? _playback;
  PlaybackController? _controller;
  PlayerSession? _session;
  StreamSubscription<void>? _endings;
  PlayerWait? _wait;
  Timer? _release;
  bool _wanted = false;
  bool _shown = false;
  int _laps = 0;
  bool _disposed = false;

  /// Asked to play, whether it does yet or is loading.
  bool get wanted => _wanted;

  PlaybackController? get controller => _controller;
  PlayerSession? get session => _session;

  final gestureChrome = ChromeState();
  double? _seekStart;
  double _seekWidth = 0;
  double _seekTarget = 0;
  double? _restAnchor;
  Timer? _seekRest;
  bool _holding = false;

  bool get canGesture => _wanted && shown && !failed && (_session?.readout.wantsPlay ?? false);

  void beginSeek(double width) {
    final session = _session;
    if (!canGesture || session == null || !(session.duration.value > 0)) return;
    _seekStart = session.position;
    _seekTarget = session.position;
    _seekWidth = width;
  }

  void updateSeek(double dx) {
    final start = _seekStart;
    final session = _session;
    if (start == null || session == null) return;
    final duration = session.duration.value;
    final target = _seekTarget = GestureMath.seekTarget(
      start: start,
      dx: dx,
      width: _seekWidth,
      duration: duration,
      limitToDuration: true,
    );
    session.scrub(target);
    gestureChrome.showHud(SeekHud(target: target, duration: duration));
    final anchor = _restAnchor;
    if (anchor != null && (dx - anchor).abs() <= SeekBar.restSlop) return;
    _restAnchor = dx;
    _seekRest?.cancel();
    _seekRest = Timer(SeekBar.restDelay, () {
      if (_seekStart != null) _session?.hint(_seekTarget);
    });
  }

  void endSeek() {
    if (_seekStart == null) return;
    _seekStart = null;
    _clearSeekRest();
    gestureChrome.showHud(null);
    if (_session case final session?) {
      // Keyframe snapping can undo a small adjustment on a short clip.
      final duration = session.duration.value;
      final precise = duration < GestureMath.seekSecondsPerWidth(duration);
      unawaited(session.commitSeek(_seekTarget, precise: precise));
    }
  }

  void beginHold() {
    if (!canGesture || _holding) return;
    _holding = true;
    _session!.speedUp(true);
    gestureChrome.showHud(const SpeedUpHud());
    unawaited(HapticFeedback.mediumImpact());
  }

  void endHold() {
    if (!_holding) return;
    _holding = false;
    _session?.speedUp(false);
    gestureChrome.showHud(null);
  }

  /// A lost focus, cancelled touch, or page handoff must leave no seek hint or temporary speed behind.
  void cancelGesture() {
    if (_seekStart != null) {
      _seekStart = null;
      _session?.cancelScrub();
      gestureChrome.showHud(null);
    }
    _clearSeekRest();
    endHold();
  }

  void _clearSeekRest() {
    _seekRest?.cancel();
    _seekRest = null;
    _restAnchor = null;
  }

  /// The video has played since its player came, so it shows over the cover.
  bool get shown => _shown && _controller != null;

  /// Times it has played to its end and started over.
  int get laps => _laps;

  /// The TV and 正在缓冲... show only while it loads: the player still starting, a load, or a wait for data past the
  /// player's grace.
  bool get loading {
    if (!_wanted || failed) return false;
    final controller = _controller;
    final session = _session;
    if (controller == null || session == null) return true;
    if (controller.phase == PlaybackPhase.failed) return false;
    final status = session.readout.status.value;
    return controller.phase == PlaybackPhase.loading ||
        status == PlayerStatus.loading ||
        status == PlayerStatus.idle ||
        (_wait?.value ?? false);
  }

  /// The player didn't start, or the video didn't load: the cover and its ▶ again.
  bool get failed => _playback?.startError != null || _controller?.phase == PlaybackPhase.failed;

  void play() {
    _release?.cancel();
    _release = null;
    if (_wanted || _disposed) return;
    _wanted = true;
    final playback = _playback;
    if (playback == null) {
      _start();
    } else {
      playback.localVisible = true;
      if (_controller case final controller?) {
        _hold(controller, false);
        controller.holdAutoplay(false, play: true);
        _quietly(controller.player.play, 'play');
      }
    }
    notifyListeners();
  }

  void pause() {
    if (!_wanted || _disposed) return;
    _wanted = false;
    _playback?.localVisible = false;
    cancelGesture();
    if (_controller case final controller?) {
      controller.holdAutoplay(true);
      _quietly(controller.player.pause, 'pause');
      _hold(controller, true);
    }
    if (_playback != null) _release = Timer(FeedBigCardTheme.releaseAfter, release);
    notifyListeners();
  }

  static const _heldAhead = Duration(seconds: 1);
  static const _playingAhead = Duration(seconds: 8);

  /// A held card keeps little in its engine session and its player, and prefetches no more than a few seconds ahead
  /// until it plays again.
  void _hold(PlaybackController controller, bool held) {
    controller.setIdle(held);
    _quietly(() => controller.player.setForwardBuffer(held ? _heldAhead : _playingAhead), 'buffer');
  }

  void _start() {
    final at = _startAt();
    // A video left at its end (the page played it out) starts over, as the official card did after back (124).
    final start = video.duration > 0 && at > video.duration - 3 ? 0.0 : at;
    final playback = _playback = PagePlayback(
      services: _services,
      route: VideoRoute(
        bvid: video.bvid,
        cid: video.cid > 0 ? video.cid : null,
        start: start,
        title: video.title,
        detail: video.detail,
      ),
      createSession: pageSession,
      restorePage: (route) => VideoPage(route: route),
      inline: true,
    )..addListener(_playbackChanged);
    _logger.info(LogCategory.player, 'inline start', {'bvid': video.bvid, 'start': start.round()});
    playback.start();
  }

  void _playbackChanged() {
    final playback = _playback;
    if (playback == null) return;
    final controller = playback.controller;
    if (controller != null && !identical(controller, _controller)) {
      _controller = controller;
      controller.addListener(_changed);
      controller.danmaku.addListener(_changed);
      _endings = controller.endings.listen((_) => _lap());
      if (!_wanted) {
        controller.holdAutoplay(true);
        _quietly(controller.player.pause, 'pause');
      }
      _hold(controller, !_wanted);
      _applySound();
      _applyFilter();
    }
    final session = playback.session;
    if (session != null && !identical(session, _session)) {
      _session = session;
      session.readout.status.addListener(_statusChanged);
      _wait = PlayerWait(session.readout.status)..addListener(_changed);
      _statusChanged();
    }
    _changed();
  }

  void _statusChanged() {
    if (_session?.readout.status.value == PlayerStatus.playing) _shown = true;
    _changed();
  }

  void _changed() {
    if (_disposed) return;
    if (!canGesture) cancelGesture();
    notifyListeners();
  }

  /// Played to its end: from the start again, the counts gone and the buttons dimmed from the second time on (125).
  /// The session's replay tells the watch reports, so a page taking it over later reports again.
  void _lap() {
    final session = _session;
    if (session == null || _disposed || !_wanted) return;
    _laps += 1;
    unawaited(session.replay());
    notifyListeners();
  }

  void _applySound() {
    final controller = _controller;
    if (controller == null) return;
    final muted = !FeedInlineChoices.sound.value || _services.playback.muted;
    _quietly(() => controller.player.setMuted(muted), 'mute');
  }

  /// The user's 弹幕设置 filters and 屏蔽词, as a page's danmaku session applies them.
  void _applyFilter() =>
      _controller?.danmaku.setFilter(_services.danmakuSettings.value.filter, _services.blockRules.rules);

  /// The playback for a page to take over as it stands (with sound, from where it is): playing on if it played, else
  /// still held, for the page to play or not ([PagePlayback.attach]); null while it has none to give. The card is left
  /// with its cover until it plays again.
  PagePlayback? handOver() {
    final playback = _playback;
    final controller = _controller;
    // A failed one isn't worth taking: the page opens the video afresh.
    if (playback == null || controller == null || _session == null || failed) return null;
    _logger.info(LogCategory.player, 'inline handed over', {'bvid': video.bvid, 'playing': _wanted});
    final playing = _wanted;
    _forget();
    // Back in use; the page sets its own forward buffer.
    controller.setIdle(false);
    if (playing) {
      controller.holdAutoplay(false, play: true);
      if (controller.phase == PlaybackPhase.playing) _quietly(controller.player.play, 'play');
    }
    _wanted = false;
    notifyListeners();
    return playback;
  }

  /// Stops and frees the player; the card plays again from where it stood.
  void release() {
    final playback = _playback;
    if (playback == null) return;
    final at = _controller?.currentSeconds;
    _forget();
    _wanted = false;
    playback.close();
    if (at != null) _released(at);
    _logger.info(LogCategory.player, 'inline released', {'bvid': video.bvid});
    _changed();
  }

  void _forget() {
    cancelGesture();
    _release?.cancel();
    _release = null;
    _playback?.removeListener(_playbackChanged);
    _playback = null;
    _controller?.removeListener(_changed);
    _controller?.danmaku.removeListener(_changed);
    _controller = null;
    unawaited(_endings?.cancel());
    _endings = null;
    _session?.readout.status.removeListener(_statusChanged);
    _session = null;
    _wait?.dispose();
    _wait = null;
    _shown = false;
    _laps = 0;
  }

  @override
  void dispose() {
    release();
    _disposed = true;
    FeedInlineChoices.sound.removeListener(_applySound);
    _services.danmakuSettings.removeListener(_applyFilter);
    _services.blockRules.removeListener(_applyFilter);
    gestureChrome.dispose();
    super.dispose();
  }

  static void _quietly(Future<void> Function() action, String what) {
    unawaited(
      Future.sync(action).catchError((Object error) {
        Logger.shared.warn(LogCategory.player, 'inline $what failed', {'error': '$error'});
      }),
    );
  }
}

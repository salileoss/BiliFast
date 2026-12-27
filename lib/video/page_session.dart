import 'dart:async';
import 'dart:math' show max;

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart' show PlaybackMode;
import 'package:bili_core/logic.dart'
    as logic
    show Autoplay, LoopMode, NextPlay, NextReplay, NextStop, PlayItem, QualityRules;
import 'package:bili_core/shared.dart' show MonotonicClock;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../app/app_environment.dart';
import '../app/app_scope.dart';
import '../playback/overlay_stats.dart';
import '../playback/playback_controller.dart';
import '../player/bili_player.dart';
import '../player/playback_clock.dart';
import '../player_ui/bar_marks.dart';
import '../player_ui/player_notes.dart';
import '../player_ui/player_readout.dart';
import '../shared/image_disk_cache.dart';
import '../shared/remote_image.dart' show secureImageUrl;
import '../sponsor/sponsor_skipper.dart';
import 'page_api.dart';
import 'player_prefs.dart';
import 'player_session.dart';
import 'queue/play_queue.dart';
import '../shared/request_failure.dart';

/// Plays another part or video on the same playback: PagePlayback opens it, so its watch reports stay right.
/// [followed] when it follows the one that just ended on its own, with nobody asking.
typedef SessionOpen = void Function(String bvid, {int? cid, bool followed});

typedef PeriodicTimer = Timer Function(Duration period, void Function() tick);

/// A picture file on the phone for the cover at [url], for the lock screen; [CoverMissing] when there is none.
typedef CoverFile = Future<String> Function(String url);

/// Why there is no cover file: `no cache`, `empty` (the answer had no bytes) or `store failed`; never the address.
final class CoverMissing implements Exception {
  const CoverMissing(this.reason);

  final String reason;

  @override
  String toString() => 'CoverMissing: $reason';
}

/// [ImageDiskCache]'s copy of [url], once written.
Future<String> cachedCoverFile(String url) async {
  final cache = ImageDiskCache.shared;
  if (cache == null) throw const CoverMissing('no cache');
  var empty = false;
  final file = await cache.storedFile(
    url,
    headers: BiliClient.mediaHeaders,
    onDownloaded: (download) => empty = download.bytes == 0,
  );
  if (file == null) throw CoverMissing(empty ? 'empty' : 'store failed');
  return file.path;
}

/// A timestamp in the description seeks there and plays.
extension SeekAndPlay on PlayerSession {
  /// Plays once the seek has landed, unless already playing. Not [PlayerSession.togglePlay], which would play an
  /// ended video again from the start.
  Future<void> seekAndPlay(double seconds) async {
    // Before the duration is known commitSeek does nothing, and playing would start from the wrong place.
    if (duration.value <= 0) return;
    await commitSeek(seconds);
    if (readout.wantsPlay) return;
    if (this case final PagePlayerSession session) session._willPlay?.call();
    try {
      await player.play();
    } catch (error) {
      Logger.shared.warn(LogCategory.player, 'play failed', failureLogFields(error));
    }
  }
}

/// A page's 倍速 above [PlaybackController.playlistMaxRate]; a live room's stand-in session has none.
extension FastRate on PlayerSession {
  /// The 倍速 choices are showing (the 倍速 panel, portrait ⋮'s strip): a pick above 2.0X then switches with no wait.
  void readyFast() {
    if (this case final PagePlayerSession session) session.readyFast();
  }

  /// What the session says by itself, later than any call, for the page's toast.
  Stream<String> get toasts => switch (this) {
    final PagePlayerSession session => session.toasts,
    _ => const Stream.empty(),
  };
}

/// The video page's [PlayerSession] over the page's own controller. [onSeeked] hears every seek the session makes,
/// for the page's watch reports; ⋮'s 稍后再看 goes to [requestLogin] without an account; [willPlay] runs before it
/// plays.
PlayerSession createPageSession({
  required PlaybackController controller,
  required AppServices services,
  required SessionOpen open,
  required VoidCallback requestLogin,
  void Function(double seconds)? onSeeked,
  VoidCallback? willPlay,
  PlayerPrefs? prefs,
  SessionPlaylist? playlist,
}) {
  final environment = services.environment;
  return PagePlayerSession(
    controller: controller,
    client: environment.client,
    pageApi: services.pageApi,
    open: open,
    isVip: () => switch (environment.account) {
      LoggedIn(:final vip) => vip,
      _ => false,
    },
    isLoggedIn: () => environment.account is LoggedIn,
    requestLogin: requestLogin,
    accountChanges: environment,
    onSeeked: onSeeked,
    willPlay: willPlay,
    prefs: prefs,
    playlist: playlist,
    sponsorApi: services.sponsorApi,
  );
}

/// What an offline page plays in turn (离线缓存): its cached videos in place of the parts and the 合集, for 选集, ⏭ and
/// 自动连播. It notifies when the list changes; the session it is handed to disposes it.
abstract interface class SessionPlaylist implements Listenable {
  /// In order; [Episode.current] is left false, the session sets it.
  List<Episode> get episodes;

  /// The cover saved with part [cid], for the lock screen; null when none was saved.
  String? coverFileOf(int cid);

  void dispose();
}

/// The video page's player over its [PlaybackController]: seeks, speed, the end rules (单集循环, 自动连播, 列表循环),
/// 定时关闭, 看点 and related videos, and the panels' switches. [willPlay] runs before every play it starts (play, 重播,
/// a timestamp), so another page's small window closes first. With a [playlist] it is an offline page's: the cached
/// videos stand in for the parts and the 合集, and it fetches nothing and changes no quality, codec or mode. Handed the
/// page's [queue] ([followQueue]), it plays on through it while the video playing is one of its own.
///
/// Once a page has shown its video playing, the lock screen shows it ([NowPlayingInfo]) until the page lets the player
/// go or it pauses while covered; 推荐's card, which never shows on a page, sets nothing.
class PagePlayerSession extends ChangeNotifier with WidgetsBindingObserver implements PlayerSession {
  PagePlayerSession({
    required PlaybackController controller,
    required BiliClient client,
    PageApi? pageApi,
    required this._open,
    required this._isVip,
    required this._isLoggedIn,
    required this._requestLogin,
    Listenable? accountChanges,
    this._onSeeked,
    this._willPlay,
    PlayerPrefs? prefs,
    SessionPlaylist? playlist,
    SponsorApi sponsorApi = const NoSponsorApi(),
    CoverFile? coverFile,
    MonotonicClock? clock,
    PeriodicTimer? periodic,
    StartTimer? startTimer,
    Logger? logger,
  }) : _controller = controller,
       _client = client,
       _pageApi = pageApi ?? ClientPageApi(client),
       _accountChanges = accountChanges,
       _prefs = prefs ?? PlayerPrefs.shared,
       _pageDanmaku = danmakuAtStart(prefs ?? PlayerPrefs.shared),
       _playlist = playlist,
       _coverFile = coverFile ?? cachedCoverFile,
       _monotonic = clock ?? MonotonicClock.system,
       _periodic = periodic ?? _systemPeriodic,
       _startTimer = startTimer ?? Timer.new,
       _logger = logger ?? Logger.shared {
    readout = PlayerReadout(clock: controller.clock, events: controller.player.events);
    final state = WidgetsBinding.instance.lifecycleState;
    _background = state == AppLifecycleState.hidden || state == AppLifecycleState.paused;
    controller.inBackground = _background;
    WidgetsBinding.instance.addObserver(this);
    controller.addListener(_controllerChanged);
    accountChanges?.addListener(_accountChanged);
    playlist?.addListener(_playlistChanged);
    readout.status.addListener(_statusChanged);
    _endings = controller.endings.listen((_) => unawaited(_handleEnd()));
    _commands = controller.remoteCommands.listen(_remoteCommand);
    _interruptions = controller.interruptions.listen(_interrupted);
    _flacRefusals = controller.hiResRefusals.listen((_) => _flacRefused());
    _fastFellBack = controller.fastFellBack.listen((_) => _fastRefused());
    _sponsor = SponsorSkipper(
      events: controller.player.events,
      clock: controller.clock,
      duration: controller.duration,
      scrubbing: scrubbing,
      seek: (seconds) => commitSeek(seconds, precise: true),
      muted: () => controller.player.muted,
      setMuted: controller.player.setMuted,
      notes: notes,
      prefs: _prefs,
      api: sponsorApi,
      monotonic: _monotonic,
      startTimer: _startTimer,
      logger: _logger,
    );
    _applyPrefs();
    _applyBackgroundListen();
    _controllerChanged();
    // Made after the app went to the background (the controller comes asynchronously), no lifecycle change follows.
    if (_background && _active) _startBackgroundCheck();
  }

  /// Hold to speed up plays at this rate.
  static const speedUpRate = 2.0;

  /// Auto picture in picture can report its start after the app is already in the background.
  static const backgroundGrace = Duration(seconds: 1);

  /// A page shown again, or one taking a card's playback over, is still sliding in (CupertinoPageRoute's 500 ms) and
  /// may then turn into full screen (up to 250 ms waiting for the turn, then 300 ms drawing it); a reopen for Hi-Res
  /// would stop its picture mid-way, so it waits for [settled], or this long at most.
  static const hiResSettle = Duration(milliseconds: 1500);

  /// A pause this close before an interruption is reported is the one the interruption made.
  static const interruptionPause = Duration(seconds: 1);

  static Timer _systemPeriodic(Duration period, void Function() tick) => Timer.periodic(period, (_) => tick());

  /// The danmaku switch a page starts with, which its row shows before the session is made: the saved one under
  /// 记忆弹幕开关状态, else on.
  static bool danmakuAtStart(PlayerPrefs prefs) => !prefs.rememberDanmaku || prefs.danmakuOn;

  final PlaybackController _controller;
  final BiliClient _client;
  final PageApi _pageApi;
  final SessionOpen _open;
  final bool Function() _isVip;
  final bool Function() _isLoggedIn;
  final VoidCallback _requestLogin;
  final Listenable? _accountChanges;
  final void Function(double seconds)? _onSeeked;
  final VoidCallback? _willPlay;
  final PlayerPrefs _prefs;
  final SessionPlaylist? _playlist;
  final CoverFile _coverFile;
  final MonotonicClock _monotonic;
  final PeriodicTimer _periodic;
  final StartTimer _startTimer;
  final Logger _logger;
  late final StreamSubscription<void> _endings;
  late final StreamSubscription<RemoteCommand> _commands;
  late final StreamSubscription<AudioInterruption> _interruptions;
  late final StreamSubscription<void> _flacRefusals;
  late final StreamSubscription<String> _fastFellBack;
  final _toasts = StreamController<String>.broadcast();

  /// 空降助手: told each part as the page follows it.
  late final SponsorSkipper _sponsor;

  @override
  late final PlayerReadout readout;

  @override
  final ValueNotifier<double?> scrubbing = ValueNotifier(null);

  @override
  final ValueNotifier<Duration?> sleepRemaining = ValueNotifier(null);

  /// Bumped by every scrub and seek, so a seek that lands after a newer drag began leaves [scrubbing] alone.
  int _seekCount = 0;

  /// A hint went out during this drag.
  bool _hinted = false;
  bool _speedingUp = false;
  bool _ended = false;
  bool _background = false;
  Timer? _backgroundCheck;

  /// In the background, waiting for a load to start playing so it can be paused.
  bool _watchingLoad = false;
  Duration? _sleepTimer;
  double _sleepDeadlineMs = 0;
  Timer? _sleepTicker;

  /// What 定时关闭 had left when the page was covered; it counts on from there once the page is active again.
  double? _sleepLeftMs;
  List<Chapter> _chapters = const [];
  List<VideoCard> _related = const [];

  /// The part [chapters] belong to, and the video [related] belongs to.
  logic.PlayItem? _chaptersFor;
  String? _relatedFor;
  String? _relatedWaiting;
  logic.PlayItem? _current;
  PlaybackPhase? _phaseSeen;
  double? _playerRateSeen;
  bool _disposed = false;
  bool _active = true;

  /// What the lock screen was last told, and for which part; null while the lock screen isn't this page's.
  NowPlayingInfo? _nowPlaying;
  logic.PlayItem? _nowPlayingFor;

  /// The lock screen is this page's but taken off it while [_heldAway]; it comes back on return.
  bool _nowPlayingAway = false;

  /// The cover asked for the lock screen, and its file once there.
  String? _coverUrl;
  String? _coverPath;

  /// The cover asked for once more after its first ask got no file.
  String? _coverRetried;

  bool _wasPlaying = false;

  /// When the player last went from playing to paused by itself, not at the page's ask.
  double? _pausedAtMs;

  /// When the page last asked the player to pause ([_pause]); forgotten once it plays again.
  double? _pauseAskedAtMs;

  /// It was playing, or the player had paused by itself within [interruptionPause], when the interruption under way
  /// began.
  bool _resumeAfterInterruption = false;

  /// 推荐's card's ([holdForCard]), on AAC until a page shows it.
  bool _hiResHeld = false;

  /// The page's own danmaku switch, from [danmakuAtStart].
  bool _pageDanmaku;

  /// The controller's open whose picks last took the pref ([PlaybackController.opens]).
  int? _hiResOpen;

  /// The open whose picks last took 优先播放HDR清晰度.
  int? _preferHdrOpen;

  /// Hi-Res无损音质开启中 is up, waiting for the FLAC stream to play.
  bool _hiResPending = false;
  bool? _hiResOfferSeen;
  Timer? _hiResSettle;

  /// What a new page starts with: the saved settings, at 1× and unmirrored. Before the part is chosen none of these
  /// restarts anything.
  void _applyPrefs() {
    final controller = _controller;
    if (controller.rate != 1) _quietly(() => controller.setRate(1), 'rate');
    if (controller.mirrored) _quietly(() => controller.setMirrored(false), 'mirror');
    if (controller.fit != _prefs.fit) _quietly(() => controller.setFit(_prefs.fit), 'fit');
    if (offline) return;
    _followPreferHdr();
    final mode = _prefs.btr ? PlaybackMode.btr : PlaybackMode.direct;
    if (controller.mode != mode) _quietly(() => controller.setMode(mode), 'mode');
    final quality = _prefs.quality;
    if (quality != null && quality != controller.selectedQuality) {
      _quietly(() => controller.setQuality(quality), 'quality');
    }
    final codec = _prefs.codec;
    if (codec != null && codec != controller.codec) _quietly(() => controller.setCodec(codec), 'codec');
  }

  /// Each open chooses by 优先播放HDR清晰度 as it stands then (清晰度设置 opens over the page), and so does 竖屏's next
  /// video warmed ahead of its open; the part playing keeps what it opened with.
  void _followPreferHdr() {
    final controller = _controller;
    if (offline) return;
    controller.nextPreferHdr = _prefs.preferHdr;
    if (controller.opens == _preferHdrOpen) return;
    _preferHdrOpen = controller.opens;
    controller.preferHdr = _prefs.preferHdr;
  }

  @override
  BiliPlayer get player => _controller.player;

  @override
  PlaybackClock get clock => _controller.clock;

  @override
  ValueListenable<double> get duration => _controller.duration;

  @override
  ValueListenable<OverlayStats> get stats => _controller.stats;

  @override
  VideoView? get video => _controller.video;

  @override
  VideoPage? get part => _controller.page;

  bool get _inParts => (video?.pages.length ?? 0) > 1;

  @override
  String get title {
    final part = this.part;
    if (_inParts && part != null && part.part.isNotEmpty) return part.part;
    return video?.title ?? '';
  }

  /// The stream's shape once known, before that the signed view's.
  @override
  bool get isVertical {
    final size = _controller.videoSize;
    if (size != null) return size.height > size.width;
    return detail?.isVertical ?? false;
  }

  @override
  bool get layoutVertical => shapeVertical ?? false;

  @override
  bool? get shapeVertical => opening && videoShape == null ? _shapeVertical : isVertical;

  /// [isVertical] when a shape was last known.
  bool? _shapeVertical;

  @override
  ({int width, int height})? get videoShape {
    if (_controller.videoSize case final size?) return size;
    final detail = this.detail;
    if (detail == null || detail.width <= 0 || detail.height <= 0) return null;
    return (width: detail.width, height: detail.height);
  }

  @override
  bool get loopsAtEnd => _loopsAtEnd;
  bool _loopsAtEnd = false;

  /// Turned on over the end screen (entering 竖屏 after the end), it plays again from 0 at once. A covered page plays
  /// nothing.
  @override
  set loopsAtEnd(bool value) {
    _loopsAtEnd = value;
    final current = _current;
    if (!value || !_ended || _disposed || !_active || current == null) return;
    _logger.info(LogCategory.ui, 'vertical loop', {'cid': current.cid, 'ended': true});
    unawaited(replay());
  }

  @override
  List<Chapter> get chapters => _chapters;

  @override
  ValueListenable<DanmakuMaskInfo?> get danmakuMask => _danmakuMask;
  final _danmakuMask = ValueNotifier<DanmakuMaskInfo?>(null);

  @override
  List<VideoCard> get related => _related;

  @override
  bool get offline => _playlist != null;

  @override
  bool get episodesAreParts => !offline && _inParts;

  /// Titles: `P2 名字` for parts, the episode's own title for 合集. An offline page's are its cached videos.
  @override
  List<Episode> get episodes {
    final cid = part?.cid;
    if (_playlist case final playlist?) {
      return [
        for (final episode in playlist.episodes) episode.cid == cid ? _withCurrent(episode, current: true) : episode,
      ];
    }
    final video = this.video;
    if (video == null) return const [];
    if (_inParts) {
      return [for (final page in video.pages) _partEpisode(video, page, current: page.cid == cid)];
    }
    return [
      for (final episode in _section(video)?.episodes ?? const <SeasonEpisode>[])
        _seasonEpisode(episode, current: episode.bvid == video.bvid),
    ];
  }

  static String _partTitle(VideoPage page) => 'P${page.page} ${page.part}';

  Episode _partEpisode(VideoView video, VideoPage page, {required bool current}) => Episode(
    bvid: video.bvid,
    cid: page.cid,
    title: _inParts ? _partTitle(page) : video.title,
    current: current,
    duration: _known(page.duration),
  );

  static Episode _seasonEpisode(SeasonEpisode episode, {required bool current}) => Episode(
    bvid: episode.bvid,
    cid: episode.cid,
    title: episode.title,
    current: current,
    cover: episode.cover.isEmpty ? null : episode.cover,
    duration: _known(episode.duration),
    pubdate: _known(episode.pubdate),
    views: episode.views,
    danmaku: episode.danmaku,
  );

  /// The API models read a missing duration or date as 0.
  static int? _known(int value) => value > 0 ? value : null;

  static Episode _withCurrent(Episode episode, {required bool current}) => Episode(
    bvid: episode.bvid,
    cid: episode.cid,
    title: episode.title,
    current: current,
    cover: episode.cover,
    duration: episode.duration,
    pubdate: episode.pubdate,
    views: episode.views,
    danmaku: episode.danmaku,
  );

  /// The 合集 section holding [video], else the first.
  SeasonSection? _section(VideoView video) {
    final sections = _controller.season?.sections ?? const <SeasonSection>[];
    return sections.where((section) => section.episodes.any((episode) => episode.bvid == video.bvid)).firstOrNull ??
        sections.firstOrNull;
  }

  List<logic.PlayItem> get _partItems => offline
      ? const []
      : [for (final page in video?.pages ?? const <VideoPage>[]) logic.PlayItem(bvid: video!.bvid, cid: page.cid)];

  /// Every section's episodes in order; an offline page's cached videos.
  List<logic.PlayItem> get _episodeItems => switch (_playlist) {
    final playlist? => [for (final episode in playlist.episodes) logic.PlayItem(bvid: episode.bvid, cid: episode.cid)],
    null => [
      for (final section in _controller.season?.sections ?? const <SeasonSection>[])
        for (final episode in section.episodes) logic.PlayItem(bvid: episode.bvid, cid: episode.cid),
    ],
  };

  /// While the page's queue plays one of its videos: the part after, then the queue's next, never the 合集's.
  @override
  Episode? get next {
    final current = _current;
    if (current == null) return null;
    final queue = _queued;
    final step = logic.Autoplay.next(
      after: current,
      parts: _partItems,
      episodes: queue == null ? _episodeItems : const [],
      autoplay: true,
      loop: queue == null && loop == LoopMode.list ? logic.LoopMode.list : logic.LoopMode.none,
    );
    if (step is logic.NextPlay) return _episodeFor(step.item);
    if (queue?.next(loop: loop == LoopMode.list) case final item?) return _queueEpisode(item);
    return null;
  }

  Episode _episodeFor(logic.PlayItem item) {
    if (_playlist case final playlist?) {
      return playlist.episodes.where((episode) => episode.cid == item.cid).firstOrNull ??
          Episode(bvid: item.bvid, cid: item.cid, title: '', current: false);
    }
    final video = this.video;
    if (video != null && item.bvid == video.bvid) {
      final page = video.pages.where((page) => page.cid == item.cid).firstOrNull;
      if (page != null) return _partEpisode(video, page, current: false);
    }
    final episode = _controller.season?.sections
        .expand((section) => section.episodes)
        .where((episode) => episode.bvid == item.bvid && episode.cid == item.cid)
        .firstOrNull;
    if (episode != null) return _seasonEpisode(episode, current: false);
    return Episode(bvid: item.bvid, cid: item.cid, title: '', current: false);
  }

  @override
  Uri? get shareLink {
    final video = this.video;
    if (video == null) return null;
    final page = part?.page ?? 1;
    return Uri.parse('https://www.bilibili.com/video/${video.bvid}${page > 1 ? '?p=$page' : ''}');
  }

  void _controllerChanged() {
    // Kept while covered too: the page can be shown again mid-open.
    if (videoShape != null) _shapeVertical = isVertical;
    if (_disposed) return;
    _followQueue();
    _followPreferHdr();
    final offerChanged = _followHiRes();
    if (!_active) {
      if (offerChanged) notifyListeners();
      // Only the lock screen follows it now, so it is taken off once a closed page's player lets its video go.
      _updateNowPlaying();
      return;
    }
    _follow();
  }

  void _playlistChanged() {
    notifyListeners();
    _updateNowPlaying();
  }

  /// Follows the controller's video: 看点 and the 人像防挡 mask once per part, related videos once per video, from its
  /// open.
  void _follow() {
    final video = _controller.video;
    final page = _controller.page;
    final phase = _controller.phase;
    // Another open began: the end screen gives way to its spinner rather than waiting for the new part.
    if (phase == PlaybackPhase.loading && _phaseSeen != PlaybackPhase.loading) _ended = false;
    // A part change or reload under a held finger: the load put the chosen rate back, and the hold's end restores it.
    // A switch between the playlists and the file above 2× keeps the phase, so it shows as the player's rate moving.
    final playerRate = _controller.playerRate;
    final switched = playerRate != _playerRateSeen;
    _playerRateSeen = playerRate;
    if (_speedingUp && (switched || (phase == PlaybackPhase.playing && _phaseSeen == PlaybackPhase.loading))) {
      _quietly(() => player.setRate(speedUpRate), 'speed up');
    }
    _phaseSeen = phase;
    final item = video == null || page == null ? null : logic.PlayItem(bvid: video.bvid, cid: page.cid);
    if (offline) {
      if (item != null && item != _current) {
        _current = item;
        _ended = false;
      }
      _updateNowPlaying();
      notifyListeners();
      return;
    }
    _sponsor.follow(item);
    if (video != null) {
      _askRelated(video.bvid);
    } else if (_controller.requestedBvid case final requested?
        when requested != _relatedFor && requested != _relatedWaiting) {
      // A page asks as the open starts: the list needs only the video's id. A card's session is made active and set
      // inactive at once, so the ask waits a microtask: a card asks only once a page takes it over, and one released
      // first costs no call.
      _relatedWaiting = requested;
      scheduleMicrotask(() {
        if (_relatedWaiting != requested) return;
        _relatedWaiting = null;
        if (!_disposed && _active && _controller.requestedBvid == requested) _askRelated(requested);
      });
    }
    if (item != null && item != _current) {
      _current = item;
      _ended = false;
      if (item != _chaptersFor) {
        _chaptersFor = item;
        final known = _controller.playerInfoFor(item.cid);
        _chapters = known?.chapters ?? const [];
        _danmakuMask.value = known?.mask;
        if (known == null) {
          unawaited(_loadChapters(item));
        } else {
          _logMask(item.cid, known);
        }
      }
    }
    _updateNowPlaying();
    notifyListeners();
  }

  void _askRelated(String bvid) {
    if (bvid == _relatedFor) return;
    _relatedFor = bvid;
    _related = const [];
    unawaited(_loadRelated(bvid));
  }

  Future<void> _loadRelated(String bvid) async {
    try {
      final cards = await _client.related(bvid: bvid);
      if (_disposed || _relatedFor != bvid) return;
      _related = cards;
      _updateNowPlaying();
      notifyListeners();
    } catch (error) {
      // A transport error's text carries the URL.
      final code = switch (error) {
        BiliAPIError(:final code) => code,
        BiliHTTPError(:final status) => status,
        _ => null,
      };
      _logger.warn(LogCategory.api, 'related failed', {'bvid': bvid, 'error': '${error.runtimeType}', 'code': ?code});
    }
  }

  @override
  ValueListenable<VideoShot?> get seekFrames => _seekFrames;
  final _seekFrames = ValueNotifier<VideoShot?>(null);
  logic.PlayItem? _seekFramesFor;

  /// An offline page shows the time alone: the frames are Bilibili's.
  @override
  void wantSeekFrames() {
    final item = _current;
    if (offline || item == null || item == _seekFramesFor) return;
    _seekFramesFor = item;
    _seekFrames.value = null;
    unawaited(_loadSeekFrames(item));
  }

  Future<void> _loadSeekFrames(logic.PlayItem item) async {
    try {
      final shot = await _client.videoShot(bvid: item.bvid, cid: item.cid);
      if (_disposed || _seekFramesFor != item) return;
      _seekFrames.value = shot.usable ? shot : null;
    } catch (error) {
      _logger.warn(LogCategory.api, 'seek frames failed', {
        'bvid': item.bvid,
        'cid': item.cid,
        ...failureLogFields(error),
      });
    }
  }

  Future<void> _loadChapters(logic.PlayItem item) async {
    try {
      final info = await _client.playerInfo(bvid: item.bvid, cid: item.cid);
      if (_disposed || _chaptersFor != item) return;
      _chapters = info.chapters;
      _danmakuMask.value = info.mask;
      _logMask(item.cid, info);
      notifyListeners();
    } catch (error) {
      _logger.warn(LogCategory.api, 'player info failed', {
        'bvid': item.bvid,
        'cid': item.cid,
        ...failureLogFields(error),
      });
    }
  }

  /// A refused mask's host alone: its address is signed.
  void _logMask(int cid, PlayerInfo info) {
    final refused = info.refusedMaskHost;
    _logger.info(LogCategory.player, 'danmaku mask info', {
      'cid': cid,
      'mask': info.mask != null ? 'present' : (refused != null ? 'refused' : 'none'),
      'host': ?refused,
    });
  }

  @override
  void togglePlay() {
    if (readout.wantsPlay) {
      _pause();
      return;
    }
    if (_ended || readout.status.value == PlayerStatus.ended) {
      unawaited(replay());
      return;
    }
    _willPlay?.call();
    _controller.playAsked();
    _quietly(player.play, 'play');
  }

  @override
  double get position => scrubbing.value ?? readout.seconds.value;

  @override
  void scrub(double seconds) {
    if (duration.value <= 0) return;
    _seekCount += 1;
    scrubbing.value = seconds;
  }

  @override
  void hint(double seconds) {
    if (duration.value <= 0) return;
    _hinted = true;
    _controller.seekHint(seconds);
  }

  @override
  void cancelScrub() {
    scrubbing.value = null;
    if (_hinted) _controller.seekHint(null);
    _hinted = false;
  }

  @override
  Future<bool> commitSeek(double seconds, {bool precise = false}) async {
    // No duration yet, or it went with the video under the finger: the bar lets go rather than holding a target.
    if (duration.value <= 0) {
      cancelScrub();
      return false;
    }
    _hinted = false;
    final count = ++_seekCount;
    scrubbing.value = seconds;
    _setEnded(false);
    try {
      final seeked = player.seek(seconds, precise: precise);
      _controller.userSeeked(seconds, precise: precise);
      _onSeeked?.call(seconds);
      readout.refresh();
      await seeked;
      return true;
    } catch (error) {
      _logger.warn(LogCategory.player, 'seek failed', failureLogFields(error));
      return false;
    } finally {
      // The bar holds the target until the seek lands, so it doesn't jump back to the old position first.
      if (!_disposed && _seekCount == count) scrubbing.value = null;
    }
  }

  @override
  double get rate => _controller.rate;

  @override
  Future<String?> setRate(double rate) {
    _speedingUp = false;
    _controller.speedUp(null);
    return _attempt(() => _controller.setRate(rate), 'rate', '切换倍速失败');
  }

  @override
  void speedUp(bool on) {
    if (on == _speedingUp) return;
    _speedingUp = on;
    _controller.speedUp(on ? speedUpRate : null);
    // Let go, the item takes back its own rate: 2× on the playlists while the file for 3× is still being made.
    _quietly(() => player.setRate(on ? speedUpRate : _controller.playerRate), 'speed up');
    notifyListeners();
  }

  @override
  bool get speedingUp => _speedingUp;

  /// See [FastRate.readyFast]; the controller tells whether this part needs it.
  void readyFast() {
    if (!_disposed) _controller.readyFast();
  }

  /// See [FastRate.toasts].
  Stream<String> get toasts => _toasts.stream;

  /// The part [_fastRefused] last toasted.
  logic.PlayItem? _fastToldFor;

  /// The controller tells each file it couldn't make (a quality change makes another), the toast each part once. A
  /// rate already back under the line by then plays as chosen, with nothing to say.
  void _fastRefused() {
    final rate = _controller.rate;
    if (_disposed || !_active || rate <= PlaybackController.playlistMaxRate) return;
    final video = _controller.video;
    final page = _controller.page;
    final item = video == null || page == null ? null : logic.PlayItem(bvid: video.bvid, cid: page.cid);
    if (item != null && item == _fastToldFor) return;
    _fastToldFor = item;
    final fallback = PlaybackController.playlistMaxRate;
    _toasts.add('该视频暂不支持${rate.toStringAsFixed(1)}X，已按${fallback.toStringAsFixed(1)}X播放');
  }

  @override
  FitMode get fit => _controller.fit;

  @override
  Future<String?> setFit(FitMode fit) async {
    final failure = await _attempt(() => _controller.setFit(fit), 'fit', '切换画面尺寸失败');
    // The controller put the old fit back, and the next page shouldn't start with the refused one.
    if (failure == null) _prefs.fit = fit;
    return failure;
  }

  @override
  bool get mirrored => _controller.mirrored;

  @override
  Future<String?> setMirrored(bool on) => _attempt(() => _controller.setMirrored(on), 'mirror', '切换镜像失败');

  @override
  bool get backgroundListen => _prefs.backgroundListen;

  @override
  void setBackgroundListen(bool on) {
    _prefs.backgroundListen = on;
    _applyBackgroundListen();
    notifyListeners();
  }

  void _applyBackgroundListen() {
    final on = _prefs.backgroundListen;
    _quietly(() => _controller.setBackgroundPlayback(on), 'background playback');
  }

  @override
  LoopMode get loop => _prefs.loop;

  @override
  void setLoop(LoopMode mode) {
    _prefs.loop = mode;
    _updateNowPlaying();
    notifyListeners();
  }

  @override
  bool get autoplayNext => _prefs.autoplay;

  @override
  void setAutoplayNext(bool on) {
    _prefs.autoplay = on;
    notifyListeners();
  }

  @override
  Duration? get sleepTimer => _sleepTimer;

  @override
  void setSleepTimer(Duration? after) {
    _sleepTicker?.cancel();
    _sleepTicker = null;
    _sleepLeftMs = null;
    if (after == null || after <= Duration.zero) {
      _sleepTimer = null;
      sleepRemaining.value = null;
      notifyListeners();
      return;
    }
    _sleepTimer = after;
    sleepRemaining.value = after;
    _logger.info(LogCategory.ui, 'sleep timer', {'minutes': after.inMinutes});
    if (_active) {
      _sleepDeadlineMs = _monotonic.nowMs() + after.inMilliseconds;
      _sleepTicker = _periodic(const Duration(seconds: 1), _sleepTick);
    } else {
      _sleepLeftMs = after.inMilliseconds.toDouble();
    }
    notifyListeners();
  }

  /// A covered page's 定时关闭 waits for it to show again.
  void _pauseSleepTimer() {
    final ticker = _sleepTicker;
    if (ticker == null) return;
    ticker.cancel();
    _sleepTicker = null;
    _sleepLeftMs = max(0.0, _sleepDeadlineMs - _monotonic.nowMs());
  }

  void _resumeSleepTimer() {
    final left = _sleepLeftMs;
    _sleepLeftMs = null;
    if (left == null || _sleepTimer == null) return;
    _sleepDeadlineMs = _monotonic.nowMs() + left;
    _sleepTicker = _periodic(const Duration(seconds: 1), _sleepTick);
  }

  void _sleepTick() {
    if (_disposed || !_active) return;
    final left = _sleepDeadlineMs - _monotonic.nowMs();
    if (left > 0) {
      sleepRemaining.value = Duration(milliseconds: left.round());
      return;
    }
    _logger.info(LogCategory.ui, 'sleep timer fired');
    _pause();
    setSleepTimer(null);
  }

  @override
  bool get danmakuOn => _pageDanmaku;

  /// 记忆弹幕开关状态 is read at each toggle, not as the page starts: it can be turned on from this page's own ⋮.
  @override
  void setDanmakuOn(bool on) {
    _pageDanmaku = on;
    if (_prefs.rememberDanmaku) _prefs.danmakuOn = on;
    notifyListeners();
  }

  @override
  bool get showStats => _prefs.showStats;

  @override
  void setShowStats(bool on) {
    _prefs.showStats = on;
    notifyListeners();
  }

  @override
  bool get btr => _controller.mode == PlaybackMode.btr;

  /// An offline page's quality, codec and mode are its files': picking one changes nothing, the saved choice included.
  @override
  Future<String?> setBtr(bool on) {
    if (offline) return Future.value();
    _prefs.btr = on;
    final mode = on ? PlaybackMode.btr : PlaybackMode.direct;
    return _attempt(() => _controller.setMode(mode), 'btr switch', '切换 BTR 加速失败');
  }

  @override
  List<QualityOption> get qualities => _controller.qualities;

  @override
  Dash? get dash => _controller.dash;

  @override
  int get quality => _controller.selectedQuality;

  @override
  int get playingQuality {
    final playing = _controller.playing;
    if (playing != null) return playing.quality;
    final ceiling = _controller.choiceCeiling;
    // 自动 saves a ceiling (127, or 80 without 大会员), not what this part plays: until a stream is chosen, name the best
    // the part offers under it (or under 3×'s cap), so a 4K-only video doesn't read 8K while it loads.
    final offered = [
      for (final option in qualities)
        if (option.id == ceiling || (option.id < ceiling && (_prefs.preferHdr || !TrackSelector.isHdr(option.id))))
          option.id,
    ];
    return offered.isEmpty ? ceiling : offered.reduce(max);
  }

  @override
  String qualityName(int qn) => _controller.qualityName(qn);

  @override
  bool get isVip => _isVip();

  @override
  Future<String?> setQuality(int qn) {
    if (offline) return Future.value();
    _prefs.quality = qn;
    return _attempt(() => _controller.setQuality(qn, preferHdr: _prefs.preferHdr), 'quality', '切换清晰度失败');
  }

  /// Saves a ceiling rather than the quality it lands on: a saved 真彩 HDR or 杜比视界 counts as a hand pick, and a saved
  /// quality below them never reaches them, so neither would follow a later change of 优先播放HDR清晰度.
  @override
  Future<String?> setAutoQuality() => setQuality(logic.QualityRules.autoCeiling(isVip: _isVip()));

  @override
  VideoCodec get codec => _controller.codec;

  @override
  Future<String?> setCodec(VideoCodec codec) {
    if (offline) return Future.value();
    _prefs.codec = codec;
    return _attempt(() => _controller.setCodec(codec), 'codec', '切换编码失败');
  }

  /// Only 大会员 see it, whatever an answer carried.
  @override
  bool get hiResOffered => !offline && _isVip() && _controller.hiResOffered;

  @override
  bool get hiResOn => _prefs.hiRes;

  /// What this page's picks take: the pref, for an account with 大会员; never for a card's playback or a cached part.
  bool get _hiResWanted => !offline && !_hiResHeld && _prefs.hiRes && _isVip();

  @override
  Future<String?> setHiRes(bool on) async {
    _prefs.hiRes = on;
    final offered = hiResOffered;
    _hiResPending = offered && on;
    if (offered) notes.add(on ? 'Hi-Res无损音质开启中，请稍候' : 'Hi-Res无损音质已关闭');
    notifyListeners();
    final failure = await _attempt(() => _controller.setHiRes(_hiResWanted, reopen: offered), 'hi-res', '切换音质失败');
    // The stream may already have been the FLAC one, with nothing to reopen.
    if (!_disposed) _followHiRes();
    return failure;
  }

  /// Every open picks by the pref as it stands then (another page may have changed it), and 开启中 is answered once
  /// the FLAC stream plays. Says whether the offer changed.
  bool _followHiRes() {
    final controller = _controller;
    if (controller.opens != _hiResOpen) {
      _hiResOpen = controller.opens;
      _hiResPending = false;
      unawaited(controller.setHiRes(_hiResWanted, reopen: false));
    }
    if (controller.phase == PlaybackPhase.failed) _hiResPending = false;
    if (_hiResPending && controller.playingFlac && controller.hasPlayed && controller.phase == PlaybackPhase.playing) {
      _hiResPending = false;
      notes.add('Hi-Res无损音质已开启');
    }
    final offered = hiResOffered;
    final changed = offered != _hiResOfferSeen;
    _hiResOfferSeen = offered;
    return changed;
  }

  /// The wording is ours: no reference shows a refusal.
  void _flacRefused() {
    if (_disposed) return;
    _hiResPending = false;
    notes.add('Hi-Res无损音质开启失败');
  }

  void _accountChanged() {
    notifyListeners();
    _matchHiRes();
  }

  /// The part playing is put on the audio [_hiResWanted] says when the two differ, quietly: its open picked by an
  /// account not yet known, a pref another page changed while this one was covered, or a card's AAC. While covered or
  /// until the page is [settled] only the picks to come follow.
  void _matchHiRes() {
    if (_disposed) return;
    final wanted = _hiResWanted;
    if (!_active || _hiResSettle != null) {
      unawaited(_controller.setHiRes(wanted, reopen: false));
      return;
    }
    _quietly(() => _controller.matchHiRes(wanted), 'hi-res match');
  }

  void _settleHiRes() {
    _hiResSettle?.cancel();
    _hiResSettle = _startTimer(hiResSettle, settled);
  }

  @override
  void settled() {
    if (_disposed || _hiResSettle == null) return;
    _hiResSettle!.cancel();
    _hiResSettle = null;
    _matchHiRes();
  }

  @override
  void holdForCard() {
    if (_disposed || _hiResHeld) return;
    _hiResHeld = true;
    unawaited(_controller.setHiRes(false, reopen: false));
  }

  @override
  final notes = PlayerNotes();

  @override
  ValueListenable<List<BarMark>> get barMarks => _sponsor.marks;

  @override
  bool get chapterBar => _prefs.chapterBar;

  @override
  void setChapterBar(bool on) {
    _prefs.chapterBar = on;
    notifyListeners();
  }

  @override
  bool get ended => _ended;

  @override
  bool get opening => _controller.phase == PlaybackPhase.loading;

  void _setEnded(bool value) {
    if (_ended == value) return;
    _ended = value;
    notifyListeners();
  }

  Future<void> _handleEnd() async {
    final current = _current;
    if (_disposed || !_active || current == null) return;
    // The same video, so unlike autoplay it isn't held back in the background: 单集循环's replay does the same.
    if (_loopsAtEnd) {
      _logger.info(LogCategory.ui, 'vertical loop', {'cid': current.cid});
      await replay();
      return;
    }
    // 后台连播 goes on as 自动连播 would, whatever 自动连播 says, with the related video after the last.
    final listening = _background && !_controller.pictureInPicture;
    final backgroundNext = listening && _prefs.backgroundListen && _prefs.backgroundNext;
    if (_queued case final queue?) {
      await _queueEnd(queue, current, listening: listening, backgroundNext: backgroundNext);
      return;
    }
    final step = logic.Autoplay.next(
      after: current,
      parts: _partItems,
      episodes: _episodeItems,
      autoplay: autoplayNext || backgroundNext,
      loop: switch (loop) {
        LoopMode.single => logic.LoopMode.single,
        LoopMode.list => logic.LoopMode.list,
        LoopMode.off => logic.LoopMode.none,
      },
    );
    switch (step) {
      case logic.NextReplay():
        await replay();
      case logic.NextPlay(:final item):
        // Without 后台连播 the next part would play as audio only, unasked.
        if (listening && !backgroundNext) {
          _logger.info(LogCategory.ui, 'autoplay skipped in the background', {'cid': item.cid});
          _setEnded(true);
          return;
        }
        _logger.info(LogCategory.ui, backgroundNext ? 'background autoplay' : 'autoplay', {
          'bvid': item.bvid,
          'cid': item.cid,
        });
        _open(item.bvid, cid: item.cid, followed: true);
      case logic.NextStop():
        // In front the end screen offers the related videos; in the background nobody sees it, so the first one plays.
        if (_related.firstOrNull case final card? when backgroundNext) {
          _logger.info(LogCategory.ui, 'background autoplay', {'bvid': card.bvid, 'related': true});
          _setEnded(false);
          _open(card.bvid, followed: true);
          return;
        }
        _setEnded(true);
    }
  }

  /// A queue is a playlist: the video's parts, then the queue's next, play on whatever 自动连播 says, round the queue
  /// under 列表循环. Its end, and a next held back in the background, leave the last frame paused with no end screen,
  /// as the official app does.
  Future<void> _queueEnd(
    PlayQueue queue,
    logic.PlayItem current, {
    required bool listening,
    required bool backgroundNext,
  }) async {
    if (loop == LoopMode.single) {
      await replay();
      return;
    }
    // Without 后台连播 nothing new plays away from the screen, so the next page isn't asked for either.
    if (listening && !backgroundNext) {
      _logger.info(LogCategory.ui, 'autoplay skipped in the background', {'cid': current.cid, 'queue': true});
      return;
    }
    final part = logic.Autoplay.next(
      after: current,
      parts: _partItems,
      episodes: const [],
      autoplay: true,
      loop: logic.LoopMode.none,
    );
    if (part is logic.NextPlay) {
      _playOn(part.item.bvid, cid: part.item.cid, background: backgroundNext);
      return;
    }
    final playing = queue.playing;
    final looping = loop == LoopMode.list;
    final item = await queue.fetchNext(loop: looping);
    // Played again, or another video asked for, while the page holding the next was on its way.
    if (_disposed || !_active || queue.playing != playing || opening || readout.wantsPlay) return;
    if (item != null) {
      _playOn(item.bvid, cid: item.cid, background: backgroundNext, queued: true);
      return;
    }
    // Pages left (a failed one, or ones that added no row) mean the list isn't through: it stops there.
    if (looping && !queue.hasMore && !queue.failed) {
      // A queue of one video goes round its own parts.
      final first = logic.Autoplay.next(
        after: current,
        parts: _partItems,
        episodes: const [],
        autoplay: true,
        loop: logic.LoopMode.list,
      );
      if (first case logic.NextPlay(:final item)) {
        _playOn(item.bvid, cid: item.cid, background: backgroundNext);
      } else {
        await replay();
      }
      return;
    }
    _logger.info(LogCategory.ui, 'queue ended', {'cid': current.cid});
  }

  void _playOn(String bvid, {int? cid, required bool background, bool queued = false}) {
    _logger.info(LogCategory.ui, background ? 'background autoplay' : 'autoplay', {
      'bvid': bvid,
      'cid': ?cid,
      if (queued) 'queue': true,
    });
    _open(bvid, cid: cid, followed: true);
  }

  @override
  Future<void> replay() async {
    _willPlay?.call();
    _setEnded(false);
    unawaited(
      player.seek(0, precise: true).catchError((Object error) {
        _logger.warn(LogCategory.player, 'seek failed', failureLogFields(error));
      }),
    );
    _controller.userSeeked(0);
    _onSeeked?.call(0);
    readout.refresh();
    try {
      await player.play();
    } catch (error) {
      _logger.warn(LogCategory.player, 'play failed', failureLogFields(error));
    }
  }

  @override
  void playEpisode(Episode episode) {
    if (episode.current) return;
    // ⏭ hands back the queue's next as [next] made it, its cid 0 where the list names no part. Another part of the
    // video playing is the ordinary part change: playQueued leaves the queue's playing video as it is.
    if (_queueItemOf(episode) case final item? when episode.bvid != _queue?.playing) {
      playQueued(item);
      return;
    }
    _setEnded(false);
    _open(episode.bvid, cid: episode.cid);
  }

  @override
  PlayQueue? get queue => _queue;
  PlayQueue? _queue;

  /// The video the queue was last told is playing.
  String? _queueFollowed;

  /// Plays on through [queue], the 收藏夹 or 稍后再看 the page was opened from. PagePlayback hands its route's over as
  /// it makes the session, and disposes it.
  void followQueue(PlayQueue queue) {
    if (_disposed || offline || _queue != null) return;
    _queue = queue..addListener(_queueChanged);
    _followQueue();
    notifyListeners();
  }

  /// Each video the page opens is the queue's playing one from the moment it is asked for. The last one loaded asks
  /// for the page after it, so ⏭ has its next.
  void _followQueue() {
    final queue = _queue;
    final bvid = _controller.requestedBvid ?? _controller.video?.bvid;
    if (queue == null || bvid == null || bvid == _queueFollowed) return;
    _queueFollowed = bvid;
    queue.setPlaying(bvid);
    if (queue.nextOnLaterPage) unawaited(queue.loadMore());
  }

  /// Its order or a page changes ⏭ and the lock screen's ▶▶.
  void _queueChanged() {
    if (_disposed) return;
    _updateNowPlaying();
    notifyListeners();
  }

  /// The page's queue while the video playing is one of its own; one from elsewhere (a related video, 竖屏's feed)
  /// goes by the page's own rules.
  PlayQueue? get _queued {
    final queue = _queue;
    final playing = queue?.playing;
    return playing != null && queue!.itemOf(playing) != null ? queue : null;
  }

  static Episode _queueEpisode(QueueItem item) => Episode(
    bvid: item.bvid,
    cid: item.cid ?? 0,
    title: item.title,
    current: false,
    cover: item.cover.isEmpty ? null : item.cover,
    duration: item.duration,
    views: item.views,
    danmaku: item.danmaku,
  );

  QueueItem? _queueItemOf(Episode episode) => switch (_queue?.itemOf(episode.bvid)) {
    final item? when (item.cid ?? 0) == episode.cid => item,
    _ => null,
  };

  /// The row playing is left as it is, as 选集's is.
  @override
  void playQueued(QueueItem item) {
    if (item.bvid == _queue?.playing) return;
    _setEnded(false);
    _open(item.bvid, cid: item.cid);
  }

  @override
  bool get nextOnLaterPage => _queued?.nextOnLaterPage ?? false;

  @override
  void playNextQueued() {
    if (_queued case final queue?) unawaited(_skipInQueue(queue));
  }

  /// ⏭ and ▶▶ on the last video loaded: the queue's next once its page is in.
  Future<void> _skipInQueue(PlayQueue queue) async {
    final playing = queue.playing;
    final item = await queue.fetchNext(loop: loop == LoopMode.list);
    if (item == null || _disposed || !_active || queue.playing != playing) return;
    playQueued(item);
  }

  @override
  void playRelated(VideoCard card) {
    _setEnded(false);
    _open(card.bvid);
  }

  /// Empty when it asked for the login instead.
  @override
  Future<ActionResult> watchLater() async {
    if (!_isLoggedIn()) return _login();
    final aid = video?.aid ?? 0;
    if (aid == 0) return const ActionResult('视频还没有加载完', ok: false);
    try {
      await _pageApi.addToWatchLater(aid: aid);
      return const ActionResult('已添加至稍后再看', ok: true);
    } catch (error) {
      _logger.warn(LogCategory.ui, 'watch later failed', failureLogFields(error));
      if (error is BiliError && error.needsLogin) return _login();
      return ActionResult(requestFailureMessage(error), ok: false);
    }
  }

  ActionResult _login() {
    if (!_disposed) _requestLogin();
    return const ActionResult('', ok: false);
  }

  @override
  bool get pictureInPictureSupported => player.capabilities.pictureInPicture;

  @override
  Future<String?> startPictureInPicture() => _attempt(_controller.startPictureInPicture, 'pip start', '小窗播放启动失败');

  @override
  bool get canCaptureFrame => player.capabilities.frameCapture;

  @override
  Future<ActionResult> captureFrame() async {
    try {
      if (await player.captureFrame()) return const ActionResult('已保存到相册', ok: true);
      _logger.warn(LogCategory.ui, 'frame capture failed');
    } catch (error) {
      _logger.warn(LogCategory.ui, 'frame capture failed', failureLogFields(error));
    }
    return const ActionResult('保存失败', ok: false);
  }

  @override
  VideoDetail? get detail => _controller.detail;

  @override
  bool get detailFailed => _controller.detailFailed;

  @override
  void retryDetail() => _controller.retryDetail();

  @override
  set active(bool value) {
    if (_disposed || value == _active) return;
    _active = value;
    if (value) {
      // Only holdForCard sets _hiResHeld: this is 推荐's card becoming the page, whose danmaku switch starts here.
      if (_hiResHeld) _pageDanmaku = danmakuAtStart(_prefs);
      _hiResHeld = false;
      // 清晰度设置 over the page may have changed it.
      _followPreferHdr();
      // The picks to come take the pref at once; the part playing waits for the slide.
      _settleHiRes();
      _matchHiRes();
    }
    if (!value) {
      _hiResSettle?.cancel();
      _hiResSettle = null;
      _pauseSleepTimer();
      _stopBackgroundChecks();
      // A covered page doesn't come back by itself when a call ends: covering it decided that.
      _resumeAfterInterruption = false;
      _updateNowPlaying();
      return;
    }
    _resumeSleepTimer();
    if (_background) _startBackgroundCheck();
    _follow();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _logger.info(LogCategory.ui, 'lifecycle', {
      'state': state.name,
      'active': _active,
      'wantsPlay': readout.wantsPlay,
      'pictureInPicture': _controller.pictureInPicture,
      'backgroundListen': _prefs.backgroundListen,
    });
    // iOS reads the player's policy as the app leaves, and 设置's row may have changed it while the page was covered.
    if (state == AppLifecycleState.inactive) _applyBackgroundListen();
    final background = state == AppLifecycleState.hidden || state == AppLifecycleState.paused;
    if (background == _background) return;
    _background = background;
    _controller.inBackground = background;
    _stopBackgroundChecks();
    if (background && _active) _startBackgroundCheck();
    _updateNowPlaying();
  }

  /// 后台听视频 off, and the app away without the small window: iOS paused the video there, and nothing on the page
  /// may play it.
  bool get _heldAway => !_prefs.backgroundListen && _background && !_controller.pictureInPicture;

  /// Pauses a video left playing in the background, unless 后台听视频 or the small window plays it on, and takes the
  /// lock screen off.
  void _startBackgroundCheck() {
    _backgroundCheck?.cancel();
    _backgroundCheck = null;
    if (_prefs.backgroundListen) return;
    _backgroundCheck = _startTimer(backgroundGrace, () {
      _backgroundCheck = null;
      if (_disposed || !_active || !_background || _controller.pictureInPicture) return;
      if (readout.wantsPlay) {
        _pauseInBackground();
      } else if (_controller.phase == PlaybackPhase.loading || readout.status.value == PlayerStatus.loading) {
        // The load would start playing, with sound, after this check.
        _watchingLoad = true;
        readout.status.addListener(_loadStatusChanged);
      }
      _updateNowPlaying();
    });
  }

  void _loadStatusChanged() {
    if (!readout.wantsPlay) return;
    _stopBackgroundChecks();
    if (_disposed || !_active || !_background || _controller.pictureInPicture) return;
    _pauseInBackground();
  }

  void _stopBackgroundChecks() {
    _backgroundCheck?.cancel();
    _backgroundCheck = null;
    if (!_watchingLoad) return;
    _watchingLoad = false;
    readout.status.removeListener(_loadStatusChanged);
  }

  void _pauseInBackground() {
    _logger.info(LogCategory.ui, 'paused in the background');
    _pause();
  }

  /// Every pause the page asks for, so an interruption beginning about then doesn't take it for its own; one asked
  /// during an interruption isn't undone at its end either.
  void _pause() {
    _pauseAskedAtMs = _monotonic.nowMs();
    if (_resumeAfterInterruption) {
      _resumeAfterInterruption = false;
      _updateNowPlaying();
    }
    _controller.pauseAsked();
    _quietly(player.pause, 'pause');
  }

  /// [atMs] is at most [interruptionPause] ago.
  bool _justNow(double? atMs) => atMs != null && _monotonic.nowMs() - atMs <= interruptionPause.inMilliseconds;

  void _statusChanged() {
    final playing = readout.wantsPlay;
    if (_wasPlaying && readout.status.value == PlayerStatus.paused) {
      // The page's own pause lands well within [interruptionPause] of its ask.
      _pausedAtMs = _justNow(_pauseAskedAtMs) ? null : _monotonic.nowMs();
    }
    final started = playing && !_wasPlaying;
    _wasPlaying = playing;
    if (started) {
      _pauseAskedAtMs = null;
      _resumeAfterInterruption = false;
    }
    // Told again as it starts, the lock screen comes back from another page's player that had it meanwhile.
    _updateNowPlaying(again: started);
  }

  /// Whether the lock screen is this page's: not until its video plays on the page shown (a page shown again beside
  /// another's small window leaves that one the lock screen), then while the page shows, its video plays or a resume
  /// after an interruption is pending, so a covered page gives it up once paused.
  bool get _holdsNowPlaying {
    if (_active && readout.wantsPlay) return true;
    final held = _nowPlaying != null || _nowPlayingAway;
    return held && (_active || readout.wantsPlay || _resumeAfterInterruption);
  }

  /// [_heldAway] past [backgroundGrace] (the small window can report its start after the app is away), unless a resume
  /// after an interruption is pending: the interruption's end goes to the player holding the lock screen.
  bool get _offLockScreen => _heldAway && _backgroundCheck == null && !_resumeAfterInterruption;

  /// What the lock screen shows of the page's video while it [_holdsNowPlaying]; none while [_offLockScreen], when
  /// nothing on it may play the video.
  NowPlayingInfo? _nowPlayingInfo(VideoView video, VideoPage page) {
    if (!_holdsNowPlaying || _offLockScreen) return null;
    return NowPlayingInfo(
      title: video.title,
      artist: video.owner ?? _detailOf(video.bvid)?.owner.name ?? '',
      artworkPath: _playlist?.coverFileOf(page.cid) ?? _coverOf(video.bvid),
      // ◀◀ always has somewhere to go: the part or episode before, else the start.
      hasPrevious: true,
      hasNext: next != null || (_queued?.nextOnLaterPage ?? _related.isNotEmpty),
    );
  }

  VideoDetail? _detailOf(String bvid) => switch (_controller.detail) {
    final detail? when detail.bvid == bvid => detail,
    _ => null,
  };

  /// The cover's file once [_coverFile] has it; the first ask for a cover starts fetching it.
  String? _coverOf(String bvid) {
    if (offline) return null;
    final cover =
        _detailOf(bvid)?.cover ??
        _controller.season?.sections
            .expand((section) => section.episodes)
            .where((episode) => episode.bvid == bvid)
            .firstOrNull
            ?.cover;
    if (cover == null || cover.isEmpty) return null;
    final url = secureImageUrl(cover);
    if (url == _coverUrl) return _coverPath;
    _coverUrl = url;
    _coverPath = null;
    unawaited(_fetchCover(url));
    return null;
  }

  Future<void> _fetchCover(String url) async {
    String? path;
    try {
      path = await _coverFile(url);
    } on CoverMissing catch (missing) {
      _logger.info(LogCategory.ui, 'now playing cover missing', {'reason': missing.reason});
    } catch (error) {
      _logger.warn(LogCategory.ui, 'now playing cover failed', {'error': '${error.runtimeType}'});
    }
    if (_disposed || _coverUrl != url) return;
    if (path == null) {
      // The next update asks once more.
      if (_coverRetried != url) {
        _coverRetried = url;
        _coverUrl = null;
      }
      return;
    }
    _coverPath = path;
    _updateNowPlaying();
  }

  /// Sent when the info changes or another part plays, and [again] even when neither did; null once the player let its
  /// video go.
  void _updateNowPlaying({bool again = false}) {
    if (_disposed) return;
    final video = _controller.video;
    final page = _controller.page;
    if (video == null || page == null) {
      // While the next part or video loads on the shown page, the lock screen keeps the last one rather than going
      // blank.
      if (_active && _controller.phase == PlaybackPhase.loading) return;
      _nowPlayingAway = false;
      _sendNowPlaying(null, null);
      return;
    }
    final info = _nowPlayingInfo(video, page);
    _nowPlayingAway = info == null && _offLockScreen && _holdsNowPlaying;
    final item = info == null ? null : logic.PlayItem(bvid: video.bvid, cid: page.cid);
    if (info == _nowPlaying && item == _nowPlayingFor && !(again && info != null)) return;
    _sendNowPlaying(info, item);
  }

  void _sendNowPlaying(NowPlayingInfo? info, logic.PlayItem? item) {
    if (info == null && _nowPlaying == null) return;
    _nowPlaying = info;
    _nowPlayingFor = item;
    _quietly(() => _controller.setNowPlaying(info), 'now playing');
  }

  /// ◀◀'s part or 合集 episode: the one before the playing one, in the order [next] goes. A queue's video has only its
  /// parts here; the queue's video before comes after them.
  logic.PlayItem? get _previous {
    final current = _current;
    if (current == null) return null;
    final siblings = [
      for (final part in _partItems)
        if (part.bvid == current.bvid) part,
    ];
    final index = siblings.indexWhere((part) => part.cid == current.cid);
    if (index > 0) return siblings[index - 1];
    if (_queued != null) return null;
    final episodes = _episodeItems;
    var position = episodes.indexWhere((episode) => episode.cid == current.cid);
    if (position < 0) position = episodes.indexWhere((episode) => episode.bvid == current.bvid);
    return position > 0 ? episodes[position - 1] : null;
  }

  /// The lock screen's, headphones' and car's buttons, while the lock screen shows this page's video and the page isn't
  /// covered (one kept for the small window isn't).
  void _remoteCommand(RemoteCommand command) {
    if (_disposed || _nowPlaying == null) return;
    final plays = switch (command.kind) {
      RemoteCommandKind.play || RemoteCommandKind.next || RemoteCommandKind.previous => true,
      RemoteCommandKind.toggle => !readout.wantsPlay,
      RemoteCommandKind.pause || RemoteCommandKind.seek => false,
    };
    // A covered page's pause may not have landed yet, and a part opened under the page on top would play.
    final ignored = !_active ? 'covered' : (plays && _heldAway ? 'held in the background' : null);
    if (ignored != null) {
      _logger.info(LogCategory.ui, 'remote command ignored', {'kind': command.kind.name, 'reason': ignored});
      return;
    }
    switch (command.kind) {
      case RemoteCommandKind.play:
        if (!readout.wantsPlay) togglePlay();
      case RemoteCommandKind.pause:
        if (readout.wantsPlay) togglePlay();
      case RemoteCommandKind.toggle:
        togglePlay();
      case RemoteCommandKind.seek:
        if (command.seconds case final seconds?) unawaited(commitSeek(seconds));
      case RemoteCommandKind.next:
        // The page's ⏭, then the first related video after the last part, which the page's ⏭ doesn't offer. A queue's
        // video goes through the queue alone.
        if (next case final episode?) {
          playEpisode(episode);
        } else if (_queued case final queue?) {
          unawaited(_skipInQueue(queue));
        } else if (_related.firstOrNull case final card?) {
          playRelated(card);
        }
      case RemoteCommandKind.previous:
        if (_previous case final item?) {
          _setEnded(false);
          _open(item.bvid, cid: item.cid);
        } else if (_queued?.previous(loop: loop == LoopMode.list) case final item?) {
          playQueued(item);
        } else if (_ended) {
          unawaited(replay());
        } else {
          unawaited(commitSeek(0));
        }
    }
  }

  /// The player paused itself when the interruption began, and its pause can reach here before or after the
  /// interruption does.
  void _interrupted(AudioInterruption event) {
    if (_disposed) return;
    if (event.began) {
      // A pause the page asked for just before is no interruption's, landed or not.
      _resumeAfterInterruption = !_justNow(_pauseAskedAtMs) && (readout.wantsPlay || _justNow(_pausedAtMs));
      _updateNowPlaying();
      return;
    }
    final resume = _resumeAfterInterruption && event.shouldResume && !readout.wantsPlay;
    _resumeAfterInterruption = false;
    if (resume && !_heldAway) {
      _logger.info(LogCategory.player, 'resumed after the interruption');
      _willPlay?.call();
      _quietly(player.play, 'play');
      return;
    }
    if (resume) _logger.info(LogCategory.player, 'not resumed in the background');
    // No longer kept for the resume.
    _updateNowPlaying();
  }

  /// A setter's work: a failure is logged and answered with [toast].
  Future<String?> _attempt(Future<void> Function() action, String what, String toast) async {
    try {
      await action();
      return null;
    } catch (error) {
      _logger.warn(LogCategory.player, '$what failed', failureLogFields(error));
      return toast;
    }
  }

  void _quietly(Future<void> Function() action, String what) {
    unawaited(
      Future.sync(action).catchError((Object error) {
        _logger.warn(LogCategory.player, '$what failed', failureLogFields(error));
      }),
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_controllerChanged);
    _accountChanges?.removeListener(_accountChanged);
    _sponsor.dispose();
    _hiResSettle?.cancel();
    _playlist
      ?..removeListener(_playlistChanged)
      ..dispose();
    _queue?.removeListener(_queueChanged);
    unawaited(_endings.cancel());
    unawaited(_commands.cancel());
    unawaited(_interruptions.cancel());
    unawaited(_flacRefusals.cancel());
    unawaited(_fastFellBack.cancel());
    unawaited(_toasts.close());
    _sleepTicker?.cancel();
    _stopBackgroundChecks();
    if (_speedingUp) {
      _controller.speedUp(null);
      _quietly(() => player.setRate(_controller.playerRate), 'speed up');
    }
    if (_nowPlaying != null) {
      _nowPlaying = null;
      _quietly(() => _controller.setNowPlaying(null), 'now playing');
    }
    readout.status.removeListener(_statusChanged);
    readout.dispose();
    scrubbing.dispose();
    _seekFrames.dispose();
    _danmakuMask.dispose();
    sleepRemaining.dispose();
    notes.dispose();
    super.dispose();
  }
}

import 'dart:async';
import 'dart:io' show FileSystemException, IOException, ProcessInfo;
import 'dart:math';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/logic.dart';
import 'package:bili_core/shared.dart';
import 'package:flutter/foundation.dart';

import '../player/bili_player.dart';
import '../player/keep_awake.dart';
import '../player/playback_clock.dart';
import '../video/player_prefs.dart';
import 'codec_memory.dart';
import 'danmaku_feed.dart';
import 'overlay_stats.dart';
import 'playback_tuning.dart';
import 'playing_stream.dart';
import 'seek_timer.dart';

typedef StartTimer = Timer Function(Duration delay, void Function() callback);

enum PlaybackPhase { idle, loading, playing, failed }

enum PlaybackFailure implements Exception {
  /// Every codec left is one this phone's codec memory refuses.
  noPlayableCodec('本机无法播放这个视频的任何编码，可重启应用后重试'),

  /// Every codec failed in this playback, without a verdict worth remembering.
  unplayable('这个视频暂时无法在本机播放，请稍后重试'),
  network('网络连接中断，请检查网络后重试'),

  /// 番剧 and other PGC pages: the view redirects, and their playurl is another API.
  unsupported('暂不支持播放此类视频'),

  /// A cached part this phone's player can't decode: its files hold one codec, so there is nothing to fall back to.
  localUnplayable('本机无法播放这个缓存视频的编码'),

  /// A cached part whose files are gone or can't be read.
  localMissing('缓存文件已损坏或丢失，请删除后重新缓存');

  const PlaybackFailure(this.userMessage);

  final String userMessage;
}

/// Moments the speed test measures, emitted where the controller logs them.
sealed class PlaybackMark {
  const PlaybackMark();
}

final class FirstFrame extends PlaybackMark {
  const FirstFrame(this.ms, {required this.timed});

  final double ms;

  /// False when the load waited on the user (loaded paused), or a switch between the playlists and the file for a rate
  /// above 2×, or across its quality cap, came first, so [ms] means nothing.
  final bool timed;
}

final class SeekResumed extends PlaybackMark {
  const SeekResumed(this.ms);

  final double ms;
}

final class Stall extends PlaybackMark {
  const Stall(this.atSeconds);

  final double atSeconds;
}

final class MemoryWarning extends PlaybackMark {
  const MemoryWarning(this.rssBytes);

  final int rssBytes;
}

/// Business codes that say the video itself is gone or hidden; the unsigned view would only say it again.
const _videoUnavailable = {-404, 62002, 62004, 62012};

/// The video and part number a link names. The unsigned view endpoint answers 412 to dart:io (every open on Windows)
/// while its WBI-signed twin works, so a BV link asks the signed one first. Only the signed view
/// says when a video redirects (番剧); the unsigned one has no such field. [onDetail] hears the signed view's answer
/// when it is the one that resolved the link.
Future<(VideoView, int?)> resolveVideoLink(
  BiliClient client,
  VideoLink link, {
  Logger? logger,
  void Function(VideoDetail detail)? onDetail,
}) async {
  final log = logger ?? Logger.shared;
  Future<VideoView> signedView({String? bvid, int? aid}) async {
    final detail = await client.videoDetail(bvid: bvid, aid: aid);
    onDetail?.call(detail);
    if (detail.redirectURL != null) {
      log.info(LogCategory.player, 'view redirects, not playable here', {'bvid': detail.bvid});
      throw PlaybackFailure.unsupported;
    }
    return _viewOf(detail);
  }

  await client.ensureRiskCookies();
  if (link is BvidLink) {
    try {
      return (await signedView(bvid: link.id), link.page);
    } on BiliError catch (error) {
      // Only a refusal is worth asking the unsigned view; a timeout or a lost connection would cost as long a wait.
      final refused = error is BiliHTTPError || (error is BiliAPIError && !_videoUnavailable.contains(error.code));
      if (!refused) rethrow;
      log.warn(LogCategory.player, 'signed view failed, trying the unsigned view', {'error': '$error'});
    }
    return (await client.view(bvid: link.id), link.page);
  }
  try {
    final resolved = await client.resolve(link);
    return (resolved.view, resolved.page);
  } on BiliHTTPError catch (error) {
    if (error.status != 412 || link is! AidLink) rethrow;
    log.warn(LogCategory.player, 'view refused, trying the signed view', {'status': error.status});
    return (await signedView(aid: link.id), link.page);
  }
}

VideoView _viewOf(VideoDetail detail) =>
    VideoView(bvid: detail.bvid, aid: detail.aid, title: detail.title, owner: detail.owner.name, pages: detail.pages);

/// A finished 离线缓存 part as the controller plays it: what the page shows of it, its two files, and its saved
/// danmaku (none when [danmakuFolder] is null).
@immutable
final class LocalVideo {
  const LocalVideo({
    required this.view,
    required this.page,
    required this.files,
    this.qualityName = '',
    this.danmakuFolder,
    this.danmakuSegments = 0,
  });

  final VideoView view;
  final VideoPage page;
  final LocalPlaybackRequest files;
  final String qualityName;
  final String? danmakuFolder;
  final int danmakuSegments;
}

enum ItemFailure { format, network, unknown }

/// When only AVPlayer's error log saw the failure (an expired URL's 403), the code is the HTTP status and the
/// domain CoreMedia's; those count as network failures too.
ItemFailure classifyFailure(PlayerFailed event) {
  if (event.formatRejected) return ItemFailure.format;
  final code = event.code;
  if (event.domain == 'NSURLErrorDomain' || (code != null && code >= 400 && code <= 599)) return ItemFailure.network;
  return ItemFailure.unknown;
}

enum ItemFailureReaction {
  fallBackToDirect,
  nextCodec,
  nextCodecRemembered,

  /// Fresh URLs, unless a restart happened recently.
  restart,

  /// Fresh URLs once per codec, then the next codec.
  restartOnceThenNextCodec,
}

/// Plays one video at a time on one player: link → view → playurl → track choice → engine.prepare → player.load,
/// with BTR and 直连, codec fallback, signed URL refresh, the local server check, stall and seek timing, and the stats
/// overlay. [openLocal] plays a 离线缓存 part from the phone instead: engine.prepareLocal → player.load, with no call
/// to Bilibili at all.
class PlaybackController extends ChangeNotifier {
  PlaybackController({
    required BiliClient client,
    required PlaybackEngine engine,
    required this.player,
    this._startEngine,
    CodecMemory? codecMemory,
    int quality = defaultQuality,
    this._codec = VideoCodec.hevc,
    PlaybackMode mode = PlaybackMode.btr,
    String transportName = '',
    MonotonicClock? clock,
    DateTime Function()? now,
    StartTimer? startTimer,
    Logger? logger,
    bool Function()? autoPipAllowed,
    this._tuning = const PlaybackTuning(),
    KeepAwake? keepAwake,
  }) : _client = client,
       _engine = engine,
       _autoPipAllowed = autoPipAllowed ?? _autoPipSetting,
       _memory = codecMemory ?? CodecMemory(),
       _selectedQuality = quality,
       _mode = mode,
       _transportName = transportName,
       _monotonic = clock ?? MonotonicClock.system,
       _now = now ?? DateTime.now,
       _startTimer = startTimer ?? Timer.new,
       _logger = logger ?? Logger.shared,
       _keepAwake = keepAwake ?? KeepAwake.shared,
       clock = PlaybackClock(clock: clock),
       stats = ValueNotifier(OverlayStats(mode: mode, transport: transportName.isEmpty ? null : transportName)),
       duration = ValueNotifier(0),
       danmaku = DanmakuFeed(client: client, logger: logger) {
    _playerEvents = player.events.listen(_onPlayerEvent);
    _engineStats = _listenToStats(engine);
    _engineFatals = _listenToFatals(engine);
  }

  /// 4K; HDR and 杜比视界 are picked from [qualities].
  static const defaultQuality = 120;

  /// Signed URLs are refreshed this long before their deadline, and count as stale within it.
  static const urlMarginSeconds = 300.0;
  static const refreshRetrySeconds = 30.0;
  static const minRefreshWaitSeconds = 30.0;

  /// A network failure in direct mode restarts with fresh URLs at most this often.
  static const networkRestartSeconds = 60.0;

  /// The waits before asking again for a detail that failed; after the last ask fails, [detailFailed] is set.
  static const detailRetryGaps = [Duration(seconds: 2), Duration(seconds: 6)];

  /// The engine hears the playhead at most this often; the players report about ten times a second.
  static const engineFeedMs = 250.0;

  /// Buffered this far ahead of the playhead, a playing load is [comfortable].
  static const comfortableSeconds = 8.0;

  /// A [warm]'s playurl answer stands in for the open's own call this long at most, within its URLs' deadline.
  static const warmMaxAge = Duration(minutes: 30);

  final BiliPlayer player;

  /// Fed from the player's events; the player UI only reads it.
  final PlaybackClock clock;
  final ValueNotifier<OverlayStats> stats;

  /// Seconds; 0 until the player reports it.
  final ValueNotifier<double> duration;
  final DanmakuFeed danmaku;

  final _marks = StreamController<PlaybackMark>.broadcast();

  /// 应用外自动小窗播放, asked at every change of auto picture in picture, so a change made while the page was covered
  /// holds once it shows.
  final bool Function() _autoPipAllowed;

  static bool _autoPipSetting() => PlayerPrefs.shared.autoPip;

  final BiliClient _client;
  PlaybackEngine _engine;

  /// Starts a replacement once the engine isolate has exited; without it a dead engine stays dead.
  final Future<PlaybackEngine> Function()? _startEngine;
  bool _engineClosed = false;
  Future<void>? _swapping;
  NodeMode? _nodeMode;
  final CodecMemory _memory;
  final String _transportName;
  final MonotonicClock _monotonic;
  final DateTime Function() _now;
  final StartTimer _startTimer;
  final Logger _logger;
  final PlaybackTuning _tuning;
  final KeepAwake _keepAwake;
  late final StreamSubscription<PlayerEvent> _playerEvents;
  late StreamSubscription<EngineSnapshot> _engineStats;
  late StreamSubscription<FatalReport> _engineFatals;

  PlaybackPhase _phase = PlaybackPhase.idle;
  String? _error;
  String? _playerFailure;
  PlaybackMode _mode;
  bool _fellBack = false;
  VideoView? _video;
  VideoPage? _page;
  List<QualityOption> _qualities = const [];
  int _selectedQuality;
  VideoCodec _codec;
  bool _hiRes = false;

  /// This open's answer carries a FLAC track; kept through a restart of the same part, so the offer doesn't blink.
  bool _flacOffered = false;

  /// The engine or the player refused this part's FLAC track: it plays AAC until another open or a new ask.
  bool _flacRefused = false;

  /// A URL refresh's answer had no FLAC track: this part's FLAC addresses can't be renewed, so it plays AAC with no
  /// offer until another open, whatever a later answer carries.
  bool _flacGone = false;

  /// How the FLAC track failed (`format`, `unknown` or `noSidx`), until an AAC load plays: one that fails the same way
  /// first shows the failure was never the FLAC track's, so the page only hears of a refusal once AAC plays.
  String? _refusedAs;
  final _hiResRefusals = StreamController<void>.broadcast();
  PlayingStream? _playing;
  bool _pictureInPicture = false;
  ({int width, int height})? _videoSize;

  /// Bumped by every stop, restart, switch and failure; async work of an older epoch does nothing.
  int _epoch = 0;
  TrackChoice? _choice;

  /// [_choice] took its answer's FLAC track, kept from the pick: a refreshed answer without one would otherwise make
  /// the FLAC playing read as AAC.
  bool _choseFlac = false;

  /// The last playurl answer's streams, so another codec can be chosen without asking again.
  Dash? _dash;

  /// The cached part playing from the phone; null for everything Bilibili serves.
  LocalVideo? _local;
  PreparedSource? _source;
  String? _token;
  Timer? _refreshTimer;
  final Set<Timer> _stallChecks = {};
  final SeekTimer _seekTimer = SeekTimer();
  final StallFilter _stallFilter = StallFilter();

  /// Codec kinds that failed in this playback only: not the player's verdict on the phone.
  final Set<String> _rejectedHere = {};

  /// Codec kinds whose unexplained failure already got one retry with fresh URLs.
  final Set<String> _unknownRetried = {};
  DateTime? _lastNetworkRestart;

  /// A BTR request failed for good once in this start: the URLs were refreshed, and the next failure goes direct.
  bool _refreshedAfterFatal = false;
  bool _refreshingAfterFatal = false;
  double? _lastFeedMs;
  List<({double start, double end})> _buffered = const [];

  /// The position to report while nothing is loaded, so a retry resumes where playback stopped.
  double _heldPosition = 0;

  /// Whether a load starts playback; reloading a player the user paused leaves it paused.
  bool _playWhenLoaded = true;

  /// The page is covered: every load starts paused, and [_playWhenLoaded] keeps whether it would have played.
  bool _autoplayHeld = false;

  /// Set by an [openVideo] without a start until the playurl answer's saved progress has placed it.
  bool _resumeFromHistory = false;

  /// The current load reached playing; a format failure after that is not a codec refusal.
  bool _itemPlayed = false;
  bool _sawFirstFrame = false;

  /// False when this playback's first frame waited on the user (loaded paused), or came after a switch between the
  /// playlists and the file, so its time means nothing.
  bool _firstFrameTimed = true;
  bool _loggedPlayUrl = false;
  bool _autoPipSet = false;

  /// Off while the page is covered: auto picture in picture belongs to the page on top.
  bool _autoPipWanted = true;
  bool _autoPipRefusalLogged = false;
  bool _seekPrecise = true;
  double _startedAtMs = 0;

  /// Set when a playback is torn down and from just before `player.load`, until the player reports loading:
  /// anything earlier belongs to an item that was dropped or replaced.
  bool _awaitingLoad = false;
  PlayerStatus _status = PlayerStatus.idle;
  double _rate = 1;
  double _wantedRate = 1;

  /// The rate this controller last put on the player. AVPlayer keeps it from item to item, so a load at 1× after a
  /// switch from the file at 3× must put 1× back.
  double _putRate = 1;

  /// The item in the player is the current token's file, not its playlists. Set as its load is sent: the player swaps
  /// its item there and then, before the call returns.
  bool _onFile = false;

  /// The epoch of the item in the player, from the moment its load is sent; older than [_epoch] while a reload, a
  /// restart or a fallback is still on its way to a load of its own.
  int _loadEpoch = 0;

  /// A switch ([_switchItem]) away from an item that played, until the new item plays: a pause meanwhile is the user's.
  bool _switchLoad = false;

  /// The file asked for the current token; any new token forgets it.
  _FastFile? _fast;
  FitMode _fit = FitMode.fit;
  bool _mirrored = false;
  VideoDetail? _detail;

  /// The video whose signed view was refused on its last resolve: another part or a reopen doesn't ask it again.
  String? _signedRefused;
  ({String bvid, Future<VideoDetail> answer})? _detailFetch;

  /// The open whose detail is being asked for, and its video; any open, close or engine change forgets it. Kept after
  /// the asks run out, so [retryDetail] knows what to ask for.
  ({int open, String bvid})? _detailFor;
  Timer? _detailRetry;
  bool _detailFailed = false;
  ({int cid, PlayerInfo info})? _playerInfo;
  final _endings = StreamController<void>.broadcast();
  final _fastFellBack = StreamController<String>.broadcast();
  bool _disposed = false;
  bool _comfortable = false;

  /// The next video loaded ahead ([warm]); an [openVideo] of it takes it out.
  _Warm? _warm;

  /// The last warm let go before its video opened, so that open's load line says why it missed.
  ({String bvid, String reason})? _warmLost;

  /// Whether the open under way played from a warm, for its load line: `hit`, or `miss` and why.
  String? _warmOutcome;

  /// The same for the open's own warm run beside its view ([openVideo]'s part known up front): `kept`, or `dropped`
  /// and why.
  String? _parallelOutcome;

  /// The video the latest open asked for, known before its view lands; null after a close, a cached part, or a link
  /// that names no BV id.
  String? get requestedBvid => _requestedBvid;
  String? _requestedBvid;

  PlaybackEngine get engine => _engine;

  /// A playurl answer is in hand, so [replay] needs no call to Bilibili (unless its URLs are about to expire).
  bool get canReplay => _dash != null && _choice != null && _page != null;

  Stream<PlaybackMark> get marks => _marks.stream;

  PlaybackPhase get phase => _phase;

  /// What to tell the user when [phase] is failed.
  String? get error => _error;

  /// The player's own words for its last failure, shown under [error].
  String? get playerFailure => _playerFailure;

  /// The mode the user picked.
  PlaybackMode get mode => _mode;

  /// BTR failed in this playback and it went on direct.
  bool get fellBack => _fellBack;
  PlaybackMode get activeMode => _local != null ? PlaybackMode.local : (_fellBack ? PlaybackMode.direct : _mode);
  String get modeLabel => _local != null ? PlaybackMode.local.label : (_fellBack ? '直连（回退）' : _mode.label);

  /// Playing a 离线缓存 part from the phone ([openLocal]).
  bool get isLocal => _local != null;
  VideoView? get video => _video;
  VideoPage? get page => _page;
  List<QualityOption> get qualities => _qualities;

  /// The current part's playurl answer: its streams, for 缓存's size estimates.
  Dash? get dash => _dash;

  /// The ceiling asked for; [playing] is the stream actually chosen. A cached part has only the quality it was cached
  /// at.
  int get selectedQuality => _local?.files.video.id ?? _selectedQuality;
  VideoCodec get codec => _codec;

  /// Hi-Res 无损 for this controller's picks ([setHiRes]); off unless a page's session turns it on.
  bool get hiRes => _hiRes;

  /// 优先播放HDR清晰度 for the picks to come ([TrackSelector.choose]'s `preferHdr`); on unless a page's session says
  /// otherwise, which it does as each open starts and with a [setQuality], so a part's refreshes keep its choice.
  bool preferHdr = true;

  /// 优先播放HDR清晰度 as the next open will take it, which [warm] chooses by; null, [preferHdr]. It can differ from
  /// [preferHdr] once the pref changes over a page whose part keeps what it opened with.
  bool? nextPreferHdr;

  bool get _preferHdrAhead => nextPreferHdr ?? preferHdr;

  /// The part's answer carries a Hi-Res 无损 track ([Dash.flac]); never for a cached part.
  bool get hiResOffered => _local == null && _flacOffered;

  bool get playingFlac => _choseFlac;

  /// Fires when this part's FLAC track was refused and AAC went on to play.
  Stream<void> get hiResRefusals => _hiResRefusals.stream;
  PlayingStream? get playing => _playing;
  bool get pictureInPicture => _pictureInPicture;
  ({int width, int height})? get videoSize => _videoSize;

  /// The player has played since the last open or replay; one loaded paused hasn't until the user plays it.
  bool get hasPlayed => _sawFirstFrame;

  /// The load playing now holds [comfortableSeconds] ahead of the playhead, or everything to its end: another video
  /// can load beside it without starving it. Notifies once as it turns true; every load starts without it.
  bool get comfortable => _comfortable;

  double get currentSeconds => _token != null ? clock.seconds : _heldPosition;

  /// The speed chosen; every load plays at it.
  double get rate => _wantedRate;

  /// Above this, a player with [PlayerCapabilities.fastNeedsFile] plays from `PlaybackEngine.prepareFast`'s file.
  static const playlistMaxRate = 2.0;

  /// The rate the item in the player runs at for [rate]: [playlistMaxRate] while a file-needing player still holds
  /// the playlists (until the file is ready, for good when it can't be made, or while a stream over [fileDecodeMax]
  /// plays until its step to the cap switches), [rate] otherwise; the rate it already plays at while a pick's step is
  /// queued to hand over ([_rateHold]). Holding to 2× and letting go come back to this.
  double get playerRate => _rateHold?.rate ?? (_fileWanted && !_onFile ? playlistMaxRate : _wantedRate);

  bool get _fileWanted => _wantsFile(_wantedRate);

  bool _wantsFile(double rate) => player.capabilities.fastNeedsFile && rate > playlistMaxRate;

  /// Pixels a second the iPhone's decoder keeps up with from the file: 4K60 at 2× plays, 4K60 at 3× broke into single
  /// frames while the sound went on. Above [playlistMaxRate] a file-needing player picks the best stream under it; the
  /// user's [selectedQuality] stays as it is.
  static const fileDecodeMax = 3840 * 2160 * 120;

  /// Frames a second taken for a stream whose answer gives no readable frame rate.
  static const assumedFrameRate = 60.0;

  /// The one rate above [playlistMaxRate] the 倍速 panel offers, which [readyFast] readies for.
  static const readyRate = 3.0;

  /// The frame rate a playurl answer gives [stream], as `29.412` or `30000/1001`; [assumedFrameRate] without one.
  static double frameRateOf(DashStream stream) {
    final text = stream.frameRate?.trim() ?? '';
    final parts = text.split('/');
    final value = switch (parts) {
      [final whole] => double.tryParse(whole),
      [final over, final under] => switch ((double.tryParse(over), double.tryParse(under))) {
        (final a?, final b?) when b > 0 => a / b,
        _ => null,
      },
      _ => null,
    };
    return value != null && value.isFinite && value > 0 ? value : assumedFrameRate;
  }

  /// Width and height of [stream]; an answer without them gets its quality's usual size.
  static (int, int) sizeOf(DashStream stream) {
    if (stream.width > 0 && stream.height > 0) return (stream.width, stream.height);
    return _usualSize(stream.id);
  }

  static (int, int) _usualSize(int id) => id >= 127 ? (7680, 4320) : (id > 116 ? (3840, 2160) : (1920, 1080));

  /// Pixels a second the decoder is asked for to play [stream] at [rate].
  static double decodeLoad(DashStream stream, double rate) {
    final (width, height) = sizeOf(stream);
    return width * height * frameRateOf(stream) * rate;
  }

  /// The qualities a pick may take before the answer is in, heaviest first.
  static const _usualIds = [127, 126, 125, 120, 116, 112, 80, 64, 32, 16];

  /// The ceiling a pick takes at [rate]: [quality], or where that rate wants the file, the best quality [dash] offers
  /// under [quality] whose stream, as a pick takes it (codec order, refusals), [fileDecodeMax] allows; the lowest
  /// offered when none is. Without [dash], each quality's usual size at [assumedFrameRate].
  int _ceilingAt(int quality, Dash? dash, double rate) {
    if (!_wantsFile(rate)) return quality;
    bool fits(int id) {
      if (dash == null) {
        final (width, height) = _usualSize(id);
        return width * height * assumedFrameRate * rate <= fileDecodeMax;
      }
      final stream = _pick(dash, quality: id, skipHEV1: _skipHEV1)?.video;
      return stream != null && stream.id == id && decodeLoad(stream, rate) <= fileDecodeMax;
    }

    final ids = dash == null
        ? _usualIds
        : ({for (final stream in dash.video) stream.id}.toList()..sort((a, b) => b - a));
    final under = ids.where((id) => id <= quality).toList();
    if (under.isEmpty) return quality;
    return under.where(fits).firstOrNull ?? under.last;
  }

  int _ceilingFor(int quality, Dash? dash) => _ceilingAt(quality, dash, _wantedRate);

  /// The ceiling the next pick takes, for the label while nothing is chosen yet; a cached part's own quality.
  int get choiceCeiling => _local?.files.video.id ?? _ceilingFor(_selectedQuality, _dash);

  /// A step across the cap prepares its stream to start this many seconds of the playhead moving ahead of it, never
  /// under 2 s of video; twice that going down, where nothing waits on the switch and a 4K start is the slow one.
  /// Phone logs: a 1080P prepare and its index in about 1 s, a 4K reload ready in about 4 s.
  static const capStepLeadSeconds = 4.0;

  /// [capStepLeadSeconds] where the player hands over, for a step onto its file: the least wall time between its queue
  /// and its hand-over, at the rate the playhead then moves and with no floor in video seconds. A step ready too late
  /// for its own second is queued this far from the playhead rather than readied again: the player reads its start
  /// itself, and the file's index is kept (made again, it cost a 53 min video 13 s). Phone logs: a file prerolled in
  /// 0.33–0.80 s.
  static const fileStepLeadSeconds = 1.1;

  /// [fileStepLeadSeconds] for a step onto its playlists: the player reads the stream's segment 0 before its seek
  /// lands, 3 MB of a 4K one. Phone logs: both 4K steps queued 1.1 s ahead were dropped as not ready; one queued 1.6 s
  /// ahead prerolled in 0.55 s.
  static const playlistsStepLeadSeconds = 2.0;

  /// A step is planned this much wall time further ahead than its lead, for its prepare and the read of its start: one
  /// ready within it is queued at the second its start was read for, not past it in a segment nothing has read. Phone
  /// logs: a 4K step ready 0.41 s after the pick. [readyFast]'s step, ready long before its pick, gets none.
  static const stepReadySeconds = 0.5;

  /// [readyFast]'s step, never picked, is kept this much of the playhead past its second where the player hands over:
  /// a pick then queues from it at once.
  static const readiedKeepSeconds = 60.0;

  /// A switch through [BiliPlayer.queue] is asked for this much wall time ahead of the playhead, so the player can
  /// ready the other item before it goes over to it.
  static const handOverLeadSeconds = 1.0;

  /// The player refuses to hand over at a second this close to the end of either item, which would end there by itself
  /// (`handOverEndMargin` in PlayerRegistry.swift).
  static const handOverEndMarginSeconds = 1.0;

  /// A rate held for a step's hand-over ([_rateHold]) is let go this much wall time after the hand-over was due, and
  /// the pick's rate put in place. Phone logs: hand-overs 0.4 s after their lead.
  static const rateHoldSpareSeconds = 1.0;

  /// A paused report holds off a pending step's or queued switch's held load this long. AVPlayer stalled right after a
  /// hand-over read as paused for an instant before its stall recovery played it again, and the held load that cut the
  /// hand-over froze the picture for 1.6 s. A pause that lasts, the user's or the system's, still switches.
  static const pauseSettleMs = 300;

  /// The stream a pick would now take is on the other side of the cap from the one chosen: [_CapWay.up] when the rate
  /// wants the file over a stream heavier than [fileDecodeMax] allows, [_CapWay.down] when it no longer does over one
  /// the cap held down. Never on a player that plays every rate from the playlists, nor for a cached part.
  _CapWay? get _capWay {
    final dash = _dash;
    final choice = _choice;
    if (dash == null || choice == null || _local != null || !player.capabilities.fastNeedsFile) return null;
    final wanted = _pick(dash, quality: _ceilingFor(_selectedQuality, dash), skipHEV1: _skipHEV1)?.video.id;
    final chosen = choice.video.id;
    if (wanted == null || wanted == chosen) return null;
    if (_fileWanted && wanted < chosen) return _CapWay.up;
    if (!_fileWanted && _cap != null && wanted > chosen) return _CapWay.down;
    return null;
  }

  /// The part whose `fast cap rule` line is out: the rule is logged once a part.
  int? _ruleCid;

  String? _readied;

  String? _fellBackFor;

  /// The switch [BiliPlayer.queue] readied behind the item playing, until [HandedOver] or [QueueDropped].
  _Queued? _queued;
  int _queueIds = 0;

  /// Queues cancelled by id until [BiliPlayer.cancelQueue] answers: the player may have gone over to one just before
  /// the cancel, and then it is adopted ([_adopt]).
  final _cancelled = <int, _Queued>{};

  /// The token in the player was loaded while the rate already wanted the file, and no rate was picked since: its
  /// switch to the file is an open's (`open`), not a rate's (`rate`).
  bool _loadedWanting = false;

  /// Loads sent to the player that haven't returned; a file landing meanwhile waits for the last one.
  int _loadsOut = 0;

  /// The epoch a step was last found too near the end for, so [_followFast] logs that once.
  int? _stepEndNoted;

  /// The step across the cap under way in the background ([_startStep]); null when none is.
  _CapStep? _step;

  /// A step was given up after the player was twice not ready for it ([_requeueStep]): the next reading with the item
  /// playing [comfortableSeconds] ahead starts it again, once ([_checkComfort]). A pick or a seek starts one anyway.
  bool _stepParked = false;

  /// The page's held finger: this rate plays over [playerRate] until let go ([speedUp]).
  double? _speedUp;

  /// A pick up across the cap whose readied step was queued at once: the item playing keeps its rate until the
  /// hand-over starts the step's item at the pick. On the phone, 4K changed in place to 2.0 stopped its picture for
  /// 1.3 s while the step's player prerolled; held, only the hand-over's change shows.
  _RateHold? _rateHold;

  /// The quality the cap holds the current choice down from, and the one it took; null while it holds nothing down.
  ({int from, int to})? _cap;

  /// The streams [PlaybackEngine.warmFast] was last asked for in this part; asked once each, never again after a
  /// failure. One stopped before its end (cancelled here, or ended by the engine) is forgotten, so the next due check
  /// asks again for what the engine lacks.
  _FastKey? _fastWarmed;

  /// The [PlaybackEngine.warmFast] still out.
  _FastWarm? _fastWarming;

  /// The user's last pick of a rate, until the player plays at it ([_checkReached]).
  ({double rate, double atMs})? _ratePick;

  /// The app is away (hidden or paused): a switch waits until it is back, as under the small window.
  bool _inBackground = false;

  /// A paused report with a switch pending, until it lasts [pauseSettleMs] ([_settlePause]), and what
  /// [_playWhenLoaded] was before it.
  Timer? _pauseSettle;
  bool _playWhenLoadedBeforePause = true;

  /// The current token's file, once `prepareFast` has answered for it.
  Uri? get _fastUri {
    final fast = _fast;
    return fast != null && fast.token == _token ? fast.uri : null;
  }

  /// Why the current token has no file for good; null while it may still come.
  String? get _fastUnavailable {
    final fast = _fast;
    return fast != null && fast.token == _token ? fast.unavailable : null;
  }

  /// The item in the player isn't the one [rate] wants: the file is known for a rate above [playlistMaxRate], or the
  /// file plays at a rate the playlists can take. Never while a newer load is on its way: it replaces the source, and
  /// follows the rate once sent. Never while a step across the cap is due: the item stays until its switch.
  bool get _switchDue {
    if (!_inPlayer || _capWay != null) return false;
    return _onFile ? !_fileWanted : _fileWanted && _fastUri != null;
  }

  /// An item of the current playback is in the player, or its load has been sent.
  bool get _inPlayer => _token != null && _source != null && _loadEpoch == _epoch;

  /// A load now starts playing: the user hasn't paused, and no covered page holds it.
  bool get _playsOn => _playWhenLoaded && !_autoplayHeld;

  FitMode get fit => _fit;

  bool get mirrored => _mirrored;

  /// The signed view's detail: resolved here, handed to [openVideo] with the view, or asked for after a view came
  /// without one; null until then, and when the signed view was refused or the follow-up ask failed.
  VideoDetail? get detail => _detail;

  /// The follow-up ask for [detail] failed, its retries too; [retryDetail] asks once more.
  bool get detailFailed => _detailFailed;

  /// The 合集 holding the video, from [detail].
  UgcSeason? get season => _detail?.season;

  /// Fires when the playing item reaches its end.
  Stream<void> get endings => _endings.stream;

  /// A rate above [playlistMaxRate] that can't have its file plays at [playlistMaxRate] instead: fires once per token
  /// with the reason, for the page's toast.
  Stream<String> get fastFellBack => _fastFellBack.stream;

  /// The player info [openVideo] asked for to choose the part, when it was asked with [cid] for this video.
  PlayerInfo? playerInfoFor(int cid) {
    final asked = _playerInfo;
    return asked != null && asked.cid == cid ? asked.info : null;
  }

  /// The 倍速 panel opened: what a pick of [readyRate] needs is readied now, so the switch it makes waits on nothing:
  /// the file of the token playing, asked once per token, or where that rate takes a lighter stream, that stream's step
  /// prepared and primed (and its file made) without switching until the pick. Never for a cached part, nor while the
  /// rate already wants the file.
  void readyFast() {
    final token = _token;
    final dash = _dash;
    final choice = _choice;
    if (!player.capabilities.fastNeedsFile || _local != null || _fileWanted || !_inPlayer || _onFile) return;
    if (token == null || dash == null || choice == null) return;
    final wanted = _pick(dash, quality: _ceilingAt(_selectedQuality, dash, readyRate), skipHEV1: _skipHEV1);
    if (wanted == null) return;
    if (wanted.video.id < choice.video.id) {
      if (_step == null) _startStep(_CapWay.up, armed: false);
      return;
    }
    if (_readied == token) return;
    _readied = token;
    _askFast(token);
  }

  /// The streams a pick of [readyRate] plays from the file: where the cap holds the current stream down at that rate,
  /// the stream its step takes ([_startStep]'s pick), else the current one. Null where the player needs no file, and
  /// for a cached part.
  TrackChoice? get _fastTarget {
    final dash = _dash;
    final choice = _choice;
    if (!player.capabilities.fastNeedsFile || _local != null || dash == null || choice == null) return null;
    final wanted = _pick(dash, quality: _ceilingAt(_selectedQuality, dash, readyRate), skipHEV1: _skipHEV1);
    if (wanted == null) return null;
    return wanted.video.id < choice.video.id ? wanted : choice;
  }

  _FastKey? _keyOf(TrackChoice? target) {
    final cid = _page?.cid;
    if (cid == null || target == null) return null;
    return (cid: cid, video: target.video.id, codecs: target.video.codecs, audio: target.audio.id);
  }

  /// Once the load playing is [comfortable], the file's index for [_fastTarget] is made ahead, so a 3.0X pick a few
  /// seconds into the video doesn't wait seconds for it: the file's own ask then finds it kept. Once a part for each
  /// target, never again after a failure. Not while the rate already wants the file, which asks for it itself.
  void _warmFastIfDue(String reason) {
    if (!_comfortable || _fileWanted || _engineClosed) return;
    final target = _fastTarget;
    final key = _keyOf(target);
    if (key == null || target == null || key == _fastWarmed) return;
    _cancelWarmFast('target');
    _fastWarmed = key;
    final warming = _FastWarm(key, _engine);
    _fastWarming = warming;
    final began = _nowMs();
    final request = PlaybackRequest(
      choice: target,
      mode: activeMode,
      mediaHeaders: BiliClient.mediaHeaders,
      startSeconds: currentSeconds,
    );
    _logger.info(LogCategory.player, 'fast warm', {'to': key.video, 'reason': reason});
    unawaited(
      warming.engine
          .warmFast(request)
          .then(
            (_) {
              if (!identical(_fastWarming, warming)) return;
              _fastWarming = null;
              _logger.info(LogCategory.player, 'fast warmed', {'to': key.video, 'ms': (_nowMs() - began).round()});
            },
            onError: (Object error) {
              final ours = identical(_fastWarming, warming);
              if (ours) _fastWarming = null;
              if (_disposed) return;
              if (_isClosed(error)) {
                // Not a cancel from here: a prepareFast of the same streams took it over (readyFast's step), another
                // page's warm replaced it, or the engine is gone, which the playback hears itself.
                if (ours && _fastWarmed == key) _fastWarmed = null;
                return;
              }
              _logger.warn(LogCategory.player, 'fast warm failed', {'to': key.video, 'error': loggableError(error)});
            },
          ),
    );
  }

  /// A warm whose streams a 3.0X pick no longer takes is stopped. The new target's starts as the playback can take it:
  /// at a hand-over at once ([_commitQueued]), after a reload once its load is [comfortable].
  void _keepFastWarm() {
    final warming = _fastWarming;
    if (warming != null && warming.key != _keyOf(_fastTarget)) _cancelWarmFast('target');
  }

  void _cancelWarmFast(String why) {
    final warming = _fastWarming;
    if (warming == null) return;
    _fastWarming = null;
    if (_fastWarmed == warming.key) _fastWarmed = null;
    _logger.info(LogCategory.player, 'fast warm cancelled', {'to': warming.key.video, 'why': why});
    warming.engine.cancelWarmFast();
  }

  /// The look setters below show the new value at once and put the old one back when the player refuses it, unless a
  /// newer value was set meanwhile; the failure is rethrown for the toast.
  ///
  /// Where the player needs the file above [playlistMaxRate], a rate across that line moves to the other item at the
  /// same second once the file is known: queued behind the item playing ([_switchItem]), or, paused or on a player
  /// that can't hand over, reloaded with the frame held. Over a stream heavier than [fileDecodeMax] allows at the new
  /// rate, what plays is kept while the stream on the other side of the cap is made ready, then switched to once
  /// ([_startStep]); a rate back across the line before then drops that step and any queued switch.
  Future<void> setRate(double rate) async {
    final old = _wantedRate;
    final picked = rate != old;
    _wantedRate = rate;
    // This setRate puts the new rate itself, or holds it again below. A pick that still wants the held step keeps its
    // hold, since that armed step isn't held again and 2× would go on the stream the hold keeps it off; the hand-over
    // puts the newest pick's rate.
    final keptHold = picked && _holdsFor(_rateHold);
    if (picked && !keptHold) _endRateHold('rate', apply: false);
    _loadedWanting = false;
    if (picked) _picked(rate, from: old);
    _notify();
    _keepStep();
    _keepQueue();
    final queuedBefore = _queued;
    final stepBefore = _step;
    final fastBefore = _fast;
    String? armed = keptHold ? 'hold' : null;
    if (_step case final step? when !step.armed) {
      // Set before the arm queues the step, whose second is planned at the rate the playhead then moves at.
      if (_tuning.hold && step.ready && step.way == _CapWay.up && _speedUp == null && _putRate != playerRate) {
        _rateHold = _RateHold(_putRate);
      }
      _armStep(step);
      _keepRateHold(step);
      if (_rateHold != null) {
        armed = 'hold';
      } else if (identical(_queued?.step, step)) {
        armed = 'ready';
      } else if (identical(_step, step) && step.armed) {
        armed = 'armed';
      }
    }
    if (_dash case final dash? when _fileWanted) _noteRule(dash);
    if (_capWay != null && _step == null && (!_inPlayer || urlsNearExpiry(_choice!, _now()))) {
      if (picked) _trace('pick', {'rate': rate, 'how': 'reload'});
      return _recap();
    }
    if (_fastUnavailable case final why? when _fileWanted) {
      _logger.info(LogCategory.player, 'fast file unavailable', {'why': why});
      _fellBackFast(why);
    }
    if (_switchDue && !_canQueue && _switchHold == null) {
      if (picked) _trace('pick', {'rate': rate, 'how': 'load'});
      return _switchItem();
    }
    final put = playerRate;
    final held = _rateHold != null;
    if (!held) {
      await _orRestore(() => player.setRate(put), () {
        if (_wantedRate == rate) _wantedRate = old;
        _keepStep();
        _keepQueue();
      });
    }
    _putRate = put;
    _followFast();
    if (picked && _tuning.trace) {
      final queued = _queued;
      final how =
          armed ??
          switch (_step) {
            final step? when !identical(step, stepBefore) => 'step',
            _ when queued != null && !identical(queued, queuedBefore) => queued.toFile ? 'queueFile' : 'queuePlaylist',
            _ when _fast != null && !identical(_fast, fastBefore) => 'askFile',
            _ => 'inPlace',
          };
      _trace('pick', {'rate': rate, 'how': how, 'put': ?(held ? null : put), 'wait': ?_switchHold});
    }
    _warmFastIfDue('rate');
    // Its wait for the playhead follows the new rate.
    if (_step case final step? when step.wait != null) _waitFor(step);
  }

  /// The page's held finger plays [rate] over [playerRate] until null; the page puts it on the player. A switch the
  /// player hands over starts its item at it and keeps it; one queued before the finger takes it at its commit, since
  /// queued again it would lose the player already readied.
  void speedUp(double? rate) {
    if (rate == _speedUp) return;
    final from = _speedUp ?? _wantedRate;
    if (_rateHold != null) {
      // The page puts the finger's rate now and playerRate at its let-go, which is then the pick's.
      _endRateHold('finger', apply: false);
      _putRate = playerRate;
    }
    _speedUp = rate;
    _picked(rate ?? _wantedRate, from: from);
    _trace('pick', {'rate': rate ?? playerRate, 'how': rate == null ? 'letGo' : 'finger'});
  }

  /// A pick that changes the rate: logged, and timed until the player plays at it ([_checkReached]); a newer pick
  /// takes over the wait.
  void _picked(double rate, {required double from}) {
    if (rate == from) {
      _ratePick = null;
      return;
    }
    _ratePick = (rate: rate, atMs: _nowMs());
    _logger.info(LogCategory.player, 'rate picked', _traced({'rate': rate, 'from': from}));
  }

  /// The pick waiting in [_ratePick] is reached once the item it wants plays at its rate: a switch of item the rate
  /// still waits on (the file, the playlists, a step up across the cap) plays the old item at another rate meanwhile,
  /// and a held finger plays its rate on whatever item is in.
  void _checkReached() {
    final pick = _ratePick;
    if (pick == null || _status != PlayerStatus.playing || _awaitingLoad || (_rate - pick.rate).abs() > 0.01) return;
    if (_speedUp == null && (_loadEpoch != _epoch || _switchDue || _capWay == _CapWay.up)) return;
    _ratePick = null;
    _logger.info(LogCategory.player, 'rate reached', {'rate': pick.rate, 'ms': (_nowMs() - pick.atMs).round()});
  }

  /// A step the rate no longer wants is dropped: the rate crossed back before its switch.
  void _keepStep() {
    final step = _step;
    if (step != null && step.way != _capWay) _dropStep('rate');
  }

  /// A step the part needs and has none under way (the last one was dropped) starts again: called from a user's pick,
  /// or once after a step given up ([_stepParked]), so a step that keeps failing is tried once per action, never in a
  /// loop.
  void _resumeStep({bool fromComfort = false}) {
    if (_step != null || !_inPlayer) return;
    if (_capWay case final way?) _startStep(way, fromComfort: fromComfort);
  }

  /// A switch on the token playing that the rate no longer wants is cancelled: the rate crossed back before it.
  void _keepQueue() {
    final queued = _queued;
    if (queued != null && queued.step == null && queued.toFile != _fileWanted) _cancelQueue('rate');
  }

  /// [readyFast]'s step, taken by the pick that wants it; one the playhead has passed is readied again from here,
  /// unless the player hands over, where [_stepGo] queues it from the playhead.
  void _armStep(_CapStep step) {
    if (step.way != _capWay) return;
    if (_playsOn && currentSeconds > step.at && !player.capabilities.handOver) {
      _dropStep('passed');
      _startStep(step.way);
      return;
    }
    step.armed = true;
    if (step.ready) _stepGo(step, by: 'picked');
  }

  /// The hold [setRate] began stays only where the arm queued [step]; it is let go in place if the hand-over is not
  /// in by [rateHoldSpareSeconds] after its second.
  void _keepRateHold(_CapStep step) {
    final hold = _rateHold;
    if (hold == null) return;
    final queued = _queued;
    if (queued == null || !identical(queued.step, step)) {
      _rateHold = null;
      return;
    }
    hold.queued = queued;
    final wait = max(0.0, queued.at - currentSeconds) / hold.rate + rateHoldSpareSeconds;
    hold.timer = _startTimer(Duration(microseconds: (wait * Duration.microsecondsPerSecond).round()), () {
      if (identical(_rateHold, hold)) _endRateHold('late');
    });
    _logger.info(
      LogCategory.player,
      'rate held',
      _traced(
        {'rate': hold.rate, 'to': step.choice.video.id},
        {'why': 'ready', 'at': _s(queued.at), 'dueMs': (wait * 1000).round()},
      ),
    );
  }

  /// [hold]'s queue is still the step's queued switch, and the rate still wants that step.
  bool _holdsFor(_RateHold? hold) {
    final queued = hold?.queued;
    final step = _step;
    return queued != null &&
        step != null &&
        identical(_queued, queued) &&
        identical(queued.step, step) &&
        step.way == _capWay;
  }

  /// The hold ends ([why]); without its hand-over the pick's rate goes on the item playing in place, as it would have
  /// without a hold. Not under a held finger, whose let-go puts it, nor where a load or a commit puts it next (not
  /// [apply]).
  void _endRateHold(String why, {bool apply = true}) {
    final hold = _rateHold;
    if (hold == null) return;
    _rateHold = null;
    hold.timer?.cancel();
    final put = apply && _speedUp == null ? playerRate : null;
    _logger.info(LogCategory.player, 'rate hold ended', _traced({'why': why}, {'put': ?put}));
    if (put == null) return;
    _putRate = put;
    _quietly(() => player.setRate(put), 'rate');
  }

  /// One `fast cap rule` line a part, as a rate above [playlistMaxRate] first judges it: the stream the user's quality
  /// takes, and whether [fileDecodeMax] holds the pick below it.
  void _noteRule(Dash dash) {
    final cid = _page?.cid;
    if (cid == null || cid == _ruleCid || _local != null || !_fileWanted) return;
    final free = _pick(dash, quality: _selectedQuality, skipHEV1: _skipHEV1)?.video;
    if (free == null) return;
    _ruleCid = cid;
    final (width, height) = sizeOf(free);
    _logger.info(LogCategory.player, 'fast cap rule', {
      'w': width,
      'h': height,
      'fps': frameRateOf(free),
      'rate': _wantedRate,
      'capped': _ceilingFor(_selectedQuality, dash) < free.id,
    });
  }

  /// A rate above [playlistMaxRate] can't have its file on this token ([why]) and plays at [playlistMaxRate]: the page
  /// hears it once a token.
  void _fellBackFast(String why) {
    final token = _token;
    if (!_fileWanted || token == null || _fellBackFor == token || _fastFellBack.isClosed) return;
    _fellBackFor = token;
    _fastFellBack.add(why);
  }

  /// The same second again, chosen from the answer in hand under the ceiling [rate] now wants: a reload like
  /// [_reload]'s, so the phase and play state stay and the load puts the rate. Its load at a rate above
  /// [playlistMaxRate] is the playlists at 2×, then its own file; a newer pick meanwhile makes this one stale. For a
  /// rate across the cap with nothing in the player yet to keep, or whose URLs are about to expire.
  Future<void> _recap() async {
    final time = currentSeconds;
    final previous = _choice;
    if (!_sawFirstFrame) _firstFrameTimed = false;
    if (previous == null || urlsNearExpiry(previous, _now())) return _begin(time);
    final current = _advance();
    _cancelRefresh();
    _heldPosition = time;
    try {
      final choice = _choose(_dash!);
      await _prepareAndLoad(choice, time, current);
      _scheduleRefresh(choice, current);
    } catch (error, stack) {
      await _handle(error, stack, time, current);
    }
  }

  Future<void> setFit(FitMode fit) async {
    final old = _fit;
    _fit = fit;
    _notify();
    await _orRestore(() => player.setFit(fit), () {
      if (_fit == fit) _fit = old;
    });
  }

  Future<void> setMirrored(bool on) async {
    final old = _mirrored;
    _mirrored = on;
    _notify();
    await _orRestore(() => player.setMirrored(on), () {
      if (_mirrored == on) _mirrored = old;
    });
  }

  Future<void> _orRestore(Future<void> Function() call, void Function() restore) async {
    try {
      await call();
    } catch (_) {
      restore();
      _notify();
      rethrow;
    }
  }

  String qualityName(int qn) =>
      QualityNames.full(qn: qn, serverText: _qualities.where((option) => option.id == qn).firstOrNull?.name);

  /// Counts [open] and [openVideo] calls, so a watch reporter can tell a newer open moved the controller on.
  int get opens => _opens;
  int _opens = 0;

  Future<void> open(String text) async {
    _opens += 1;
    final link = LinkParser.parse(text);
    _clearVideo();
    if (link is BvidLink) _requestedBvid = link.id;
    _dropWarm('other');
    if (link == null) {
      _failWith(BiliError.invalidLink, 'no link');
      return;
    }
    await _openWith((current) async {
      VideoDetail? resolved;
      final (view, pageNumber) = await _resolve(link, onDetail: (detail) => resolved = detail);
      if (current != _epoch) return null;
      _detail = resolved;
      // A BV link without a detail had its signed view refused just now; asking again would only be refused again.
      if (resolved == null && link is BvidLink) _signedRefused = view.bvid;
      if (resolved == null && link is! BvidLink) _fetchDetail(view.bvid);
      final pages = view.pages;
      if (pages.isEmpty) throw const BiliError.decoding('view has no pages');
      return (view, pages.where((page) => page.page == pageNumber).firstOrNull ?? pages.first);
    }, start: 0);
  }

  /// The video page's open: part [cid], or without one the part Bilibili saw this account watch last, or the first;
  /// from [start] seconds, or without one from where Bilibili saw it last (`ResumePoint`), which only arrives with
  /// the playurl answer. A [view] already resolved (a pasted link, another part) saves asking for it again, and the
  /// signed [detail] that came with it keeps the 合集; a [detail] alone gives the view as well. A [view] without its
  /// detail plays at once and the detail is asked for alongside. Without [autoplay] it loads paused. The video
  /// [warm]ed plays from what its warm holds, its detail included. [cidHint] is the part a card names. Unlike [cid] it
  /// chooses nothing; it only lets the playurl call and the prepare run beside the view call, kept once the view makes
  /// that part the one played.
  Future<void> openVideo(
    String bvid, {
    int? cid,
    int? cidHint,
    double? start,
    VideoView? view,
    VideoDetail? detail,
    bool autoplay = true,
  }) async {
    _opens += 1;
    // Another part keeps the video's shape until its stream gives its own, so the layout doesn't flip meanwhile.
    _clearVideo(keepSize: _video?.bvid == bvid);
    _requestedBvid = bvid;
    final warm = _takeWarm(bvid);
    final given = detail ?? warm?.detail;
    final knownDetail = given != null && given.bvid == bvid && given.redirectURL == null ? given : null;
    final known = view?.bvid == bvid ? view : (knownDetail == null ? null : _viewOf(knownDetail));
    final parallel = known == null && warm == null ? _warmBeside(bvid, cid: cid ?? cidHint, start: start) : null;
    await _openWith(
      (current) async {
        var resolved = knownDetail;
        // One ask for the fingerprint cookies, shared with the warm, so a fresh install doesn't make two.
        if (parallel?.cookies case final cookies?) await cookies;
        final view = known ?? (await _resolve(BvidLink(bvid), onDetail: (detail) => resolved = detail)).$1;
        if (current != _epoch) return null;
        _detail = resolved;
        if (known == null && resolved == null) _signedRefused = view.bvid;
        if (known != null && resolved == null && view.bvid != _signedRefused) _fetchDetail(view.bvid);
        final pages = view.pages;
        if (pages.isEmpty) throw const BiliError.decoding('view has no pages');
        if (cid != null) {
          final match = pages.where((page) => page.cid == cid).firstOrNull;
          if (match == null) {
            _logger.warn(LogCategory.player, 'part not in the video, playing P1', {'bvid': view.bvid, 'cid': cid});
          }
          return (view, match ?? pages.first);
        }
        if (pages.length == 1) return (view, pages.first);
        PlayerInfo? info;
        // last_play_cid is per video, so any part's cid asks for it; the playurl answer has it too, but only after a
        // part is chosen.
        try {
          info = await _client.playerInfo(bvid: view.bvid, cid: pages.first.cid);
        } catch (error) {
          _logger.warn(LogCategory.player, 'player info failed, playing P1', {
            'bvid': view.bvid,
            'cid': pages.first.cid,
            'error': '$error',
          });
        }
        if (current != _epoch) return null;
        // P1's chapters come with it, so the page needn't ask again when P1 is the one chosen.
        if (info != null) _playerInfo = (cid: pages.first.cid, info: info);
        final saved = info?.lastPlayCid;
        return (view, pages.where((page) => page.cid == saved).firstOrNull ?? pages.first);
      },
      start: start,
      autoplay: autoplay,
      warm: warm ?? parallel,
    );
  }

  /// The open's own warm, started beside its view when the part is known: the playurl call, the choice, the
  /// preconnect and an ordinary prepare (the video is about to play, so nothing holds it back as a warm one is). BTR
  /// only. The open keeps it when the view plays part [cid]; a failed or redirected view, or another part, lets it go.
  _Warm? _warmBeside(String bvid, {required int? cid, required double? start}) {
    if (cid == null || _disposed || _mode != PlaybackMode.btr || _engineClosed) return null;
    final warm = _Warm(
      bvid: bvid,
      // Its duration comes with the playurl answer.
      page: VideoPage(cid: cid, page: 0, part: '', duration: 0),
      detail: null,
      quality: _selectedQuality,
      codec: _codec,
      engine: _engine,
      parallel: true,
      startAt: start,
    )..cookies = _client.ensureRiskCookies();
    warm.done = _runWarm(warm);
    return warm;
  }

  /// A 离线缓存 part from the phone, from [start] seconds: [find] hands over its files, or null when they are gone. A
  /// [start] still to come (the account's history, asked alongside [find]) is waited for before the load.
  /// Nothing here asks Bilibili: no view, no playurl, no URL refresh, no direct fallback. The quality, codec and mode
  /// can't change, and a codec the player refuses fails the playback, as the files hold no other. Without [autoplay] it
  /// loads paused.
  Future<void> openLocal(
    Future<LocalVideo?> Function() find, {
    FutureOr<double> start = 0,
    bool autoplay = true,
  }) async {
    _opens += 1;
    _clearVideo();
    _dropWarm('local');
    final current = _advance();
    _phase = PlaybackPhase.loading;
    _playWhenLoaded = autoplay;
    _error = null;
    _playerFailure = null;
    _notify();
    try {
      if (_engineClosed) {
        await _replaceEngine();
        if (current != _epoch) return;
      }
      final local = await find();
      if (current != _epoch) return;
      if (local == null) throw PlaybackFailure.localMissing;
      final from = start is Future<double> ? await start : start;
      if (current != _epoch) return;
      _local = local;
      _video = local.view;
      _page = local.page;
      final video = local.files.video;
      _qualities = [QualityOption(id: video.id, name: local.qualityName)];
      danmaku.loadLocal(
        cid: local.page.cid,
        durationMs: local.page.duration * 1000,
        folder: local.danmakuFolder,
        segments: local.danmakuSegments,
      );
      if (from > 0) danmaku.seeked((from * 1000).round());
      _logger.info(LogCategory.player, 'open local', {
        'cid': local.page.cid,
        'quality': video.id,
        'codecs': video.codecs,
        'danmaku': local.danmakuFolder == null ? 0 : local.danmakuSegments,
      });
      _resetStart(autoplay: _playWhenLoaded);
      await _beginLocal(from);
    } catch (error, stack) {
      if (current == _epoch) _fail(error, stack);
    }
  }

  Future<void> _beginLocal(double time) async {
    final local = _local!;
    final current = _advance();
    _phase = PlaybackPhase.loading;
    _heldPosition = time;
    _playing = null;
    _notify();
    try {
      final choice = TrackChoice(video: local.files.video, audio: local.files.audio);
      _choice = choice;
      _choseFlac = false;
      final playing = PlayingStream(choice.video);
      _playing = playing;
      if (choice.video.width > 0 && choice.video.height > 0) {
        _videoSize = (width: choice.video.width, height: choice.video.height);
      }
      stats.value = stats.value.copyWith(stream: playing.line(qualityName: qualityName(choice.video.id)));
      _notify();
      await _prepareAndLoad(choice, time, current);
    } catch (error, stack) {
      await _handle(error, stack, time, current);
    }
  }

  /// Its playback closed: playback stops and nothing of it stays.
  void close() {
    _clearVideo();
    _dropWarm('closed');
    _error = null;
    _playerFailure = null;
    // Paused, AVPlayer would keep its item and go on filling the forward buffer while home shows.
    _quietly(player.unload, 'unload');
    _notify();
  }

  /// The player UI reads the clock and the duration as soon as the next video is set, before its load resets them.
  void _clearVideo({bool keepSize = false}) {
    _endRateHold('video', apply: false);
    _dropStep('video');
    _cancelWarmFast('video');
    _fastWarmed = null;
    _ratePick = null;
    _stopPlayback();
    _local = null;
    _video = null;
    _page = null;
    _detail = null;
    _detailFor = null;
    _detailFailed = false;
    _detailRetry?.cancel();
    _detailRetry = null;
    if (!keepSize) _videoSize = null;
    _playerInfo = null;
    _qualities = const [];
    _cap = null;
    _ruleCid = null;
    _flacOffered = false;
    _flacRefused = false;
    _flacGone = false;
    _refusedAs = null;
    _resumeFromHistory = false;
    _warmOutcome = null;
    _parallelOutcome = null;
    _requestedBvid = null;
    danmaku.clear();
    duration.value = 0;
    _heldPosition = 0;
    _buffered = const [];
    clock.clear();
  }

  /// [pick] resolves the video and its part, or answers null once a newer open has taken over. A [warm] of another
  /// part, or one the open didn't hand to the player, is let go when the open ends.
  Future<void> _openWith(
    Future<(VideoView, VideoPage)?> Function(int current) pick, {
    required double? start,
    bool autoplay = true,
    _Warm? warm,
  }) async {
    final current = _advance();
    // The first frame is timed from here, so the view call counts.
    final openedAt = _nowMs();
    _phase = PlaybackPhase.loading;
    // Until its load, a covered page reads this as whether it is about to play.
    _playWhenLoaded = autoplay;
    _error = null;
    _playerFailure = null;
    _notify();
    var taken = warm;
    var picked = false;
    try {
      if (_engineClosed) {
        await _replaceEngine();
        if (current != _epoch) return;
      }
      final chosen = await pick(current);
      if (chosen == null || current != _epoch) return;
      picked = true;
      final (view, page) = chosen;
      if (taken != null && taken.page.cid != page.cid) {
        _missed(taken, 'part');
        _letGo(taken);
        taken = null;
      }
      _video = view;
      _page = page;
      danmaku.load(cid: page.cid, durationMs: page.duration * 1000);
      _logger.info(LogCategory.player, 'open', {'bvid': view.bvid, 'page': page.page, 'parts': view.pages.length});
      _resumeFromHistory = start == null;
      // A hold lifted with play: false while the video resolved has already said no.
      await _startPlayback(start ?? 0, autoplay: _playWhenLoaded, warm: taken, startedAt: openedAt);
    } catch (error, stack) {
      if (current != _epoch) return;
      if (!picked && taken != null && taken.parallel) {
        _logger.info(LogCategory.player, 'open warm dropped', {
          'why': error == PlaybackFailure.unsupported ? 'redirect' : 'view',
        });
      }
      _fail(error, stack);
    } finally {
      if (taken != null && !taken.promoted) _letGo(taken);
    }
  }

  Future<void> setMode(PlaybackMode mode) async {
    if (mode == _mode && !_fellBack) return;
    _logger.info(LogCategory.ui, 'btr switch', {'on': mode == PlaybackMode.btr});
    if (mode != _mode) _dropWarm('mode');
    _mode = mode;
    _fellBack = false;
    _unknownRetried.clear();
    _lastNetworkRestart = null;
    _updateModeStats();
    _notify();
    await _restart(sameChoice: true);
  }

  /// A [preferHdr] given is the part's from here on, as a choice made now takes the pref as it stands; a change of it
  /// alone chooses again too.
  Future<void> setQuality(int quality, {bool? preferHdr}) async {
    final hdr = preferHdr ?? this.preferHdr;
    if (quality == _selectedQuality && hdr == this.preferHdr) {
      // A step that was dropped (it failed) left the part on the other side of the cap; the same pick asks again.
      _resumeStep();
      return;
    }
    _logger.info(LogCategory.ui, 'quality', {'id': quality});
    if (quality != _selectedQuality) _dropWarm('quality');
    _selectedQuality = quality;
    this.preferHdr = hdr;
    _notify();
    await _restart(sameChoice: false);
  }

  /// Closes the video and puts [start]'s engine in place of the current one; the next [open] plays on it.
  Future<void> useEngine(Future<PlaybackEngine> Function() start) async {
    _clearVideo();
    _error = null;
    _playerFailure = null;
    _notify();
    await _replaceEngine(start);
  }

  /// The same video again from 0 s, cold: the playing source is released first so it stops downloading, then the
  /// engine is replaced if [engine] is given, and the streams are chosen again from the playurl answer in hand. A
  /// [mode] is taken as [setMode] would, without its reload.
  Future<void> replay({Future<PlaybackEngine> Function()? engine, int? quality, PlaybackMode? mode}) async {
    if (_page == null) return;
    _heldPosition = 0;
    final current = _advance();
    _teardownPlayback();
    _phase = PlaybackPhase.loading;
    _playWhenLoaded = true;
    _error = null;
    _playerFailure = null;
    _notify();
    if (engine != null) {
      try {
        await _replaceEngine(engine);
      } catch (error, stack) {
        if (error is! _Stale) _fail(error, stack);
        return;
      }
      // An open while the engine started has taken over.
      if (current != _epoch) return;
    }
    if (quality != null) _selectedQuality = quality;
    if (mode != null && (mode != _mode || _fellBack)) {
      _mode = mode;
      _fellBack = false;
      _unknownRetried.clear();
      _lastNetworkRestart = null;
      _updateModeStats();
    }
    _logger.info(LogCategory.player, 'replay', {
      'quality': _selectedQuality,
      'engineReplaced': engine != null,
      'mode': _mode.label,
    });
    danmaku.seeked(0);
    _resetStart(autoplay: true);
    await _chooseAgain(0);
  }

  Future<void> setCodec(VideoCodec codec) async {
    if (codec == _codec) return;
    _logger.info(LogCategory.ui, 'codec', {'codec': codec.name});
    _dropWarm('codec');
    _codec = codec;
    _notify();
    await _restart(sameChoice: false);
  }

  /// Hi-Res 无损 for the picks to come: [Dash.flac] in place of AAC where the part offers it. Off until a page's session
  /// turns it on, so a card, and anything else that never sets it, plays AAC. With [reopen] (the user's switch) a part
  /// whose audio changes with it opens again at the same second and play state, as [setQuality] does, but from the
  /// answer in hand; an ask for FLAC tries a refused track again.
  Future<void> setHiRes(bool on, {bool reopen = true}) async {
    _takeHiRes(on, retry: reopen);
    if (!reopen) return;
    _logger.info(LogCategory.ui, 'hi-res', {'on': on});
    _notify();
    await _reopenForAudio();
  }

  /// A page catching up with Hi-Res without the user's switch (changed on another page, the account known late, a
  /// card's stream taken over): [on] for the picks to come, and the part opened again at the same second only when its
  /// audio isn't what a pick would now take. A refused FLAC track stays refused.
  Future<void> matchHiRes(bool on) async {
    _takeHiRes(on, retry: false);
    final dash = _dash;
    if (dash == null || _choice == null || _choseFlac == _picksFlac(dash)) return;
    _logger.info(LogCategory.player, 'hi-res matched', {'on': on});
    await _reopenForAudio();
  }

  void _takeHiRes(bool on, {required bool retry}) {
    final changed = on != _hiRes;
    if (changed) {
      _dropWarm('hiRes');
      _hiRes = on;
    }
    if (changed || retry) {
      _flacRefused = false;
      _refusedAs = null;
    }
  }

  Future<void> _reopenForAudio() async {
    final dash = _dash;
    if (_local != null || _page == null || _choice == null || dash == null) return;
    if (_choseFlac == _picksFlac(dash)) return;
    final time = currentSeconds;
    final autoplay = _playWhenLoaded;
    _heldPosition = time;
    _advance();
    _teardownPlayback();
    _playing = null;
    _resetStart(autoplay: autoplay);
    await _chooseAgain(time);
  }

  /// A seek the user made, after the player was told. One that is not [precise] lands on a keyframe near [seconds].
  void userSeeked(double seconds, {bool precise = true}) {
    final now = _nowMs();
    _stallFilter.jumped(now);
    clock.jump(seconds, precise: precise);
    _jumpedTo(seconds);
    danmaku.seeked((seconds * 1000).round());
    // The step's stream was readied where the playhead was heading, and a queued item's second is the old spot's: both
    // start again from the new second (the player holds the new queue until the seek lands), as does a step dropped
    // earlier (it failed).
    _dropStep('seek');
    _cancelQueue('seek');
    _followFast();
    if (!_sawFirstFrame) return;
    final timed = _seekTimer.jumped(position: seconds, atMs: now, rate: _reportedRate, exact: precise);
    _seekPrecise = precise;
    _logger.info(LogCategory.player, 'seek', {
      'to': seconds.round(),
      'mode': modeLabel,
      'timed': timed,
      'precise': precise,
    });
  }

  /// The finger rests on the seek bar at [seconds] while dragging: the engine starts loading there. Null when the
  /// drag ended without a seek.
  void seekHint(double? seconds) {
    final token = _btrToken;
    if (token == null) return;
    _engine.hint(token, seconds);
    _logger.info(LogCategory.player, 'seek hint', {'at': seconds?.round() ?? -1});
  }

  /// 设置's CDN 节点: the next video's sessions use [mode], on this engine and on any that replaces it. The video
  /// playing now keeps its nodes.
  void setNodeMode(NodeMode mode) {
    _nodeMode = mode;
    _engine.setNodeMode(mode);
  }

  /// 开发者's 重置编码记忆: codecs the player refused are tried again.
  void resetCodecMemory() => _memory.reset();

  /// The system is short of memory: the engine drops its prefetched segments and playback goes on; the next video
  /// loaded ahead goes. On the shared engine AppPlayback drops them once for every page, and the lease leaves the drop
  /// to it.
  void memoryPressure() {
    _dropWarm('memory');
    _engine.dropCache();
    final rss = ProcessInfo.currentRss;
    _logger.warn(LogCategory.player, 'memory warning, prefetch cache dropped', {'rssMB': rss ~/ (1024 * 1024)});
    _mark(MemoryWarning(rss));
  }

  Future<void> startPictureInPicture() async {
    if (!player.capabilities.pictureInPicture) return;
    _logger.info(LogCategory.ui, 'pip start');
    await player.startPictureInPicture();
  }

  Future<void> stopPictureInPicture() async {
    if (!player.capabilities.pictureInPicture || !_pictureInPicture) return;
    _logger.info(LogCategory.ui, 'pip stop');
    await player.stopPictureInPicture();
  }

  /// Whether the small window's restore button waits for a page to come back for this player (PipKeeper).
  Future<void> setRestorable(bool restorable) async {
    if (!player.capabilities.pictureInPicture) return;
    await player.setRestorable(restorable);
  }

  /// Whether the small window starts by itself when the app leaves while this plays. It is first turned on at the
  /// first play, so a page covered before then never gets it. [now] turns it on at once, for a page taking 推荐's big
  /// card over while it plays, which has no first play to come. With 应用外自动小窗播放 off it stays off.
  void setAutoPictureInPicture(bool on, {bool now = false}) {
    _autoPipWanted = on;
    if (!player.capabilities.pictureInPicture) return;
    final allowed = on && _autoPipAllowed();
    if (!allowed || _autoPipSet || now) {
      _autoPipSet = allowed || _autoPipSet;
      _quietly(() => player.setAutoPictureInPicture(allowed), 'auto pip');
    }
  }

  /// 后台听视频 for this controller's player ([BiliPlayer.setBackgroundPlayback]). The policy is the player's own and
  /// outlasts every load, so one call holds until the next.
  Future<void> setBackgroundPlayback(bool enabled) async {
    if (_disposed) return;
    _quietly(() => player.setBackgroundPlayback(enabled), 'background playback');
  }

  /// What the lock screen and Control Center show while this controller's video plays; null takes it off them. The
  /// same info is sent again, since that is how a page takes the lock screen back from another page's player.
  Future<void> setNowPlaying(NowPlayingInfo? info) async {
    if (_disposed || (info == null && _nowPlaying == null)) return;
    _nowPlaying = info;
    _quietly(() => player.setNowPlaying(info), 'now playing');
  }

  NowPlayingInfo? _nowPlaying;

  /// The lock screen's, headphones' and car's buttons for this player.
  Stream<RemoteCommand> get remoteCommands => _remoteCommands.stream;
  final _remoteCommands = StreamController<RemoteCommand>.broadcast();

  /// A call, Siri or an alarm taking the sound from this player.
  Stream<AudioInterruption> get interruptions => _interruptions.stream;
  final _interruptions = StreamController<AudioInterruption>.broadcast();

  /// The app is in the background: no danmaku segment is fetched until it is back, and no switch between items runs
  /// until [appResumed].
  set inBackground(bool value) {
    danmaku.holdFetches(value);
    _inBackground = value;
    if (value) _endRateHold('background');
  }

  /// The small window's restore button was tapped.
  Stream<void> get restoreRequests => _restores.stream;
  final _restores = StreamController<void>.broadcast(sync: true);

  /// While [hold] (its page covered), every load starts paused: an open, a reload, a URL refresh, a codec fallback,
  /// a server restart. [loadWillPlay] still says whether it would have played. Lifted, a load still to come plays
  /// only if [play].
  void holdAutoplay(bool hold, {bool play = true}) {
    _autoplayHeld = hold;
    if (!hold) _playWhenLoaded = play;
    _holdScreen();
  }

  /// Held by [holdAutoplay]: a covered page's, or a card its rule paused.
  bool get autoplayHeld => _autoplayHeld;

  /// The page asked for a pause: a load under way stays paused when it lands. Before the first frame the player's
  /// paused report can't tell the page's pause from AVPlayer's own during the start's seek, so the page says so.
  void pauseAsked() {
    _playWhenLoaded = false;
    _holdScreen();
  }

  /// The page asked to play: a load under way plays when it lands, and a pause read meanwhile isn't kept.
  void playAsked() {
    _playWhenLoaded = true;
    _playWhenLoadedBeforePause = true;
    _holdScreen();
  }

  /// Whether this player keeps the screen on while it plays. Off for a feed card's: a muted card left looping on 首页
  /// lets the phone sleep, and the page that takes it over turns it on.
  bool get holdsScreen => _screenHeld;
  bool _screenHeld = true;

  set holdsScreen(bool on) {
    _screenHeld = on;
    _holdScreen();
  }

  /// A load is under way that starts playing when it lands, or would were it not held.
  bool get loadWillPlay => _phase == PlaybackPhase.loading && _playWhenLoaded;

  /// The page was covered: this playback's prefetched segments go, and the player keeps what it has. The next video
  /// loaded ahead goes too.
  void dropPrefetch() {
    _dropWarm('covered');
    final token = _btrToken;
    if (token != null) _engine.dropPrefetch(token);
  }

  /// A card paused or a page covered ([PlaybackEngine.setIdle]): its engine session keeps little and prefetches no
  /// more than a few seconds ahead until played or shown again.
  bool get idle => _idle;
  bool _idle = false;

  void setIdle(bool idle) {
    _idle = idle;
    final token = _btrToken;
    if (token != null) _engine.setIdle(token, idle);
  }

  /// iOS can take a suspended app's listening socket: once back in the foreground the local server is probed,
  /// and a playback prepared before a restart is prepared again where it was; a video loaded ahead is let go, its
  /// addresses naming the old listener. A detail whose asks ran out (likely while the network was away) is asked for
  /// once more.
  Future<void> appResumed() async {
    retryDetail();
    final prepared = _choice != null && _token != null;
    if (!prepared && _warm == null) return;
    final current = _epoch;
    final bool restarted;
    try {
      restarted = await _ensureServing();
    } catch (error, stack) {
      _dropWarm('restarted');
      if (prepared && current == _epoch) _fail(error, stack);
      return;
    }
    final held = _warm;
    if (restarted || (held != null && _servedBefore(held))) _dropWarm('restarted');
    if (prepared && !restarted && current == _epoch) _resumeSwitch();
    if (!prepared || !restarted || current != _epoch) return;
    _logger.warn(LogCategory.player, 'local server restarted, preparing again', {'at': currentSeconds});
    await _reload(current);
  }

  /// 竖屏's next video, loaded while this one plays so its [openVideo] starts at once: its playurl asked (the call
  /// that open would make, which it then skips), its tracks chosen, and the engine holding its headers and first
  /// segments (`PlaybackRequest.warm`). [detail] is the video's, asked ahead; it names the part when [cid] doesn't (a
  /// video in one part) and saves the open its view. One at a time, BTR only. It goes on [dropWarm], another warm,
  /// [close], a change of quality, codec, Hi-Res or mode, memory pressure, a cover ([dropPrefetch]), a new engine or
  /// local server, and dispose; an open of another video or part lets it go, as does one where its answer has grown
  /// old, its addresses near their deadline or its streams no longer the choice. Throws the playurl call's error, so
  /// the feed can stop on risk control; anything else only loses the head start. One `story warm` line each, no ids.
  Future<void> warm(String bvid, {int? cid, VideoDetail? detail}) async {
    if (_disposed) return;
    final known = detail != null && detail.bvid == bvid && detail.redirectURL == null ? detail : null;
    final pages = known?.pages ?? const <VideoPage>[];
    final page = cid != null
        ? pages.where((page) => page.cid == cid).firstOrNull
        : (pages.length == 1 ? pages.single : null);
    final held = _warm;
    final same =
        held != null &&
        held.bvid == bvid &&
        held.page.cid == page?.cid &&
        held.quality == _selectedQuality &&
        held.codec == _codec &&
        (held.hiRes ?? _hiRes) == _hiRes &&
        (held.preferHdr ?? _preferHdrAhead) == _preferHdrAhead;
    // A rate across 2.0 since its answer moves the ceiling its streams were picked under: picked again from the same
    // answer, with no second call.
    final heldDash = held?.info?.dash;
    final ceilingMoved = heldDash != null && held!.ceiling != _ceilingFor(_selectedQuality, heldDash);
    if (same && !ceilingMoved) return;
    final answer = same ? held.info : null;
    final answeredAt = same ? held.answeredAt : null;
    _dropWarm('replaced');
    String? why() {
      if (_mode != PlaybackMode.btr) return 'mode';
      if (_local != null) return 'local';
      if (_engineClosed) return 'engine';
      if (known == null) return 'detail';
      return page == null ? 'part' : null;
    }

    final skipped = why();
    if (skipped != null || page == null) {
      _logger.info(LogCategory.player, 'story warm', {'skipped': ?skipped});
      return;
    }
    final warm = _Warm(bvid: bvid, page: page, detail: known, quality: _selectedQuality, codec: _codec, engine: _engine)
      ..info = answer
      ..answeredAt = answeredAt;
    _warm = warm;
    final done = _runWarm(warm);
    warm.done = done;
    await done;
    if (warm.error case final error?) throw error;
  }

  /// [warm]'s source names a listener bound before the server's last restart, which another controller's probe may
  /// have made while this one's found it answering.
  static bool _servedBefore(_Warm warm) => warm.serverGeneration != warm.engine.serverGeneration;

  /// [warm]'s let go; the open of its video then says why it missed.
  void dropWarm() => _dropWarm('dropped');

  Future<void> _runWarm(_Warm warm) async {
    final began = _nowMs();
    final fields = <String, Object>{};
    try {
      var info = warm.info;
      if (info == null) {
        await (warm.cookies ?? _client.ensureRiskCookies());
        info = await _client.playURL(bvid: warm.bvid, cid: warm.page.cid, quality: warm.quality);
        warm.info = info;
        warm.answeredAt = _now();
      }
      if (warm.dropped) return;
      final dash = info.dash;
      // Read as the answer lands, not when the warm began: a page's session sets it just after the open starts.
      final hiRes = warm.hiRes = _hiRes;
      final hdr = warm.preferHdr = warm.parallel ? preferHdr : _preferHdrAhead;
      final ceiling = warm.ceiling = _ceilingFor(warm.quality, dash);
      final choice = dash == null
          ? null
          : choose(
              dash,
              quality: ceiling,
              codecOrder: _memory.order(preferred: warm.codec),
              excluded: _memory.failedKinds,
              hiRes: hiRes,
              preferHdr: hdr,
            );
      if (choice == null) {
        warm.failure = dash == null ? 'dash' : 'track';
        return;
      }
      warm.choice = choice;
      warm.tookFlac = choice.audio == dash!.flac;
      final duration = warm.page.duration > 0 ? warm.page.duration : dash.duration;
      warm.start =
          warm.startAt ??
          ResumePoint.start(
            lastPlayTimeMs: info.lastPlayTimeMs,
            lastPlayCid: info.lastPlayCid,
            cid: warm.page.cid,
            duration: duration.toDouble(),
          );
      final engine = warm.engine;
      engine.preconnect([
        choice.video.baseURL,
        ...choice.video.backupURLs,
        choice.audio.baseURL,
        ...choice.audio.backupURLs,
      ]);
      // Read before the prepare: a restart while it is out leaves the source suspect.
      warm.serverGeneration = engine.serverGeneration;
      final source = await engine.prepare(
        PlaybackRequest(
          choice: choice,
          mode: PlaybackMode.btr,
          mediaHeaders: BiliClient.mediaHeaders,
          startSeconds: warm.start,
          warm: !warm.parallel,
        ),
      );
      if (warm.dropped) {
        _quietly(() => engine.release(source.token), 'release');
        return;
      }
      warm.source = source;
      if (source.warm case final prime?) {
        fields['segmentBytes'] = prime.segmentBytes;
        if (!prime.primed) {
          fields['skipped'] = prime.segmentBytes > PlaybackRequest.warmPrimeMaxBytes ? 'large' : 'unprimed';
        }
      }
    } catch (error) {
      warm.failure = 'failed';
      if (warm.info == null) warm.error = error;
      fields['error'] = '${error.runtimeType}';
      if (_codeOf(error) case final code?) fields['code'] = code;
    } finally {
      if (warm.dropped && warm.source == null) {
        fields['skipped'] = 'dropped';
      } else if (warm.failure case final failure?) {
        fields['skipped'] = failure;
      }
      _logger.info(LogCategory.player, warm.parallel ? 'open warm' : 'story warm', {
        'ms': (_nowMs() - began).round(),
        ...fields,
      });
    }
  }

  static int? _codeOf(Object error) => switch (error) {
    BiliAPIError(:final code) => code,
    BiliHTTPError(:final status) => status,
    _ => null,
  };

  /// The warm [openVideo] of [bvid] takes out of the slot; another video's goes.
  _Warm? _takeWarm(String bvid) {
    final warm = _warm;
    final lost = _warmLost;
    _warm = null;
    _warmLost = null;
    if (warm != null && warm.bvid == bvid) return warm;
    if (warm != null) _letGo(warm);
    if (lost != null && lost.bvid == bvid) {
      _warmOutcome = 'miss ${lost.reason}';
    } else if (warm != null) {
      _warmOutcome = 'miss other';
    }
    return null;
  }

  void _dropWarm(String reason) {
    final warm = _warm;
    if (warm == null) return;
    _warm = null;
    _warmLost = (bvid: warm.bvid, reason: reason);
    _letGo(warm);
  }

  /// Its source, when it has one and the player didn't take it, is released; one still on its way is released as it
  /// lands.
  void _letGo(_Warm warm) {
    warm.dropped = true;
    final source = warm.source;
    if (source == null || warm.promoted) return;
    warm.source = null;
    final engine = warm.engine;
    _quietly(() => engine.release(source.token), 'release');
  }

  /// The playurl answer [warm] holds, once it has gone as far as it will, when it can stand in for the open's own call:
  /// the same quality, codec and mode, answered under [warmMaxAge] ago, its addresses clear of their deadline. Hi-Res
  /// asks the same call, so only [_warmFits] minds it.
  Future<PlayURLInfo?> _warmAnswer(_Warm warm, int current) async {
    await warm.done;
    _ensureCurrent(current);
    final info = warm.info;
    final answered = warm.answeredAt;
    String? why() {
      if (info == null || answered == null) return warm.failure ?? 'failed';
      if (warm.quality != _selectedQuality) return 'quality';
      if (warm.codec != _codec) return 'codec';
      if (_mode != PlaybackMode.btr) return 'mode';
      // Asked moments ago for this very open: the open's own call would answer the same addresses.
      if (warm.parallel) return null;
      final now = _now();
      if (now.difference(answered) > warmMaxAge) return 'old';
      final stream = warm.choice?.video ?? info.dash?.video.firstOrNull;
      final deadline = stream == null ? null : urlDeadline(stream);
      if (deadline != null && deadline - now.millisecondsSinceEpoch / 1000 < urlMarginSeconds) return 'expiring';
      return null;
    }

    final miss = why();
    if (miss == null) return info;
    _missed(warm, miss);
    // The open's own warm asked exactly what the open would: asking again would only double the call.
    final error = warm.error;
    if (warm.parallel && error != null && warm.quality == _selectedQuality && warm.codec == _codec) throw error;
    return null;
  }

  /// Whether [warm]'s source holds the streams the open chose from its answer: after a codec refused since, or another
  /// choice, the open prepares as any does. The open's own warm is never handed to `_engine.promote`, which would move
  /// its start, so it must already start at [at].
  bool _warmFits(_Warm warm, TrackChoice choice, double at) {
    final warmed = warm.choice;
    String? why() {
      if (warm.source == null || warmed == null) return warm.failure ?? 'failed';
      if (_memory.failedKinds.contains(TrackSelector.codecKind(warmed.video))) return 'refused';
      if (warm.tookFlac != _choseFlac) return 'hiRes';
      final same =
          warmed.video.baseURL == choice.video.baseURL &&
          warmed.video.codecid == choice.video.codecid &&
          warmed.audio.baseURL == choice.audio.baseURL;
      if (!same) return 'streams';
      return warm.parallel && (warm.start - at).abs() > 1 ? 'start' : null;
    }

    final miss = why();
    if (miss != null) _missed(warm, miss);
    return miss == null;
  }

  void _missed(_Warm warm, String why) {
    if (warm.parallel) {
      _parallelOutcome = 'dropped $why';
      // Its prepare is an ordinary one: held until the open ends, it would download beside the open's own.
      _letGo(warm);
    } else {
      _warmOutcome = 'miss $why';
    }
  }

  Future<(VideoView, int?)> _resolve(VideoLink link, {void Function(VideoDetail detail)? onDetail}) =>
      resolveVideoLink(_client, link, logger: _logger, onDetail: onDetail);

  /// A video that opened with only a view (a b23.tv or av link, a view handed in alone) plays at once, and its signed
  /// detail (简介, the 合集, the actions) follows when it lands, if the same open is still showing it. A failed ask is
  /// tried again after each of [detailRetryGaps] while the open stands, then [detailFailed] is set. Another part
  /// opened while the call is out waits on the same call.
  void _fetchDetail(String bvid, {int attempt = 0}) {
    final open = _opens;
    _detailFor = (open: open, bvid: bvid);
    var pending = _detailFetch;
    if (pending == null || pending.bvid != bvid) {
      Future<VideoDetail> ask() async {
        await _client.ensureRiskCookies();
        return _client.videoDetail(bvid: bvid);
      }

      final fetch = (bvid: bvid, answer: ask());
      pending = fetch;
      _detailFetch = fetch;
      unawaited(
        fetch.answer
            .then(
              (_) {},
              onError: (Object error) {
                _logger.warn(LogCategory.player, 'detail failed, playing without it', {
                  'bvid': bvid,
                  'attempt': attempt,
                  'error': '$error',
                });
              },
            )
            .whenComplete(() {
              if (identical(_detailFetch, fetch)) _detailFetch = null;
            }),
      );
    }
    unawaited(
      pending.answer.then(
        (detail) {
          if (_disposed || _detailFor?.open != open) return;
          _detailFor = null;
          if (detail.bvid != bvid || detail.redirectURL != null) {
            _logger.info(LogCategory.player, 'detail dropped', {
              'bvid': bvid,
              'answered': detail.bvid,
              'redirects': detail.redirectURL != null,
            });
            return;
          }
          _detail = detail;
          _notify();
        },
        onError: (Object _) {
          if (_disposed || _detailFor?.open != open) return;
          if (attempt >= detailRetryGaps.length) {
            _detailFailed = true;
            _notify();
            return;
          }
          _detailRetry = _startTimer(detailRetryGaps[attempt], () {
            _detailRetry = null;
            if (_disposed || _detailFor?.open != open) return;
            _fetchDetail(bvid, attempt: attempt + 1);
          });
        },
      ),
    );
  }

  /// 简介's 点击重试: one more ask for a detail whose asks ran out, with no retries of its own.
  void retryDetail() {
    final wanted = _detailFor;
    if (_disposed || !_detailFailed || wanted == null) return;
    _detailFailed = false;
    _notify();
    _fetchDetail(wanted.bvid, attempt: detailRetryGaps.length);
  }

  Future<PlayURLInfo> _playUrl() => _client.runInSession(_client.sessionGeneration, () async {
    final page = _page;
    final video = _video;
    if (page == null || video == null) throw BiliError.invalidLink;
    await _client.ensureRiskCookies();
    return _client.playURL(bvid: video.bvid, cid: page.cid, quality: _selectedQuality);
  });

  Future<void> _startPlayback(double time, {required bool autoplay, _Warm? warm, double? startedAt}) async {
    _resetStart(autoplay: autoplay, startedAt: startedAt);
    await _begin(time, warm: warm);
  }

  void _resetStart({required bool autoplay, double? startedAt}) {
    _rejectedHere.clear();
    _unknownRetried.clear();
    _lastNetworkRestart = null;
    _fellBack = false;
    _loggedPlayUrl = false;
    _playWhenLoaded = autoplay;
    _seekTimer.cancel();
    _sawFirstFrame = false;
    _firstFrameTimed = true;
    _startedAtMs = startedAt ?? _nowMs();
    stats.value = OverlayStats(mode: activeMode, transport: _transportName.isEmpty ? null : _transportName);
  }

  /// An open's [warm] stands in for the playurl call and, holding the streams chosen, for the prepare.
  Future<void> _begin(double time, {_Warm? warm}) async {
    // Every way back to a playurl call passes here; a cached part has none to make.
    if (_local != null) return _beginLocal(time);
    final current = _advance();
    _cancelRefresh();
    _phase = PlaybackPhase.loading;
    _heldPosition = time;
    _refreshedAfterFatal = false;
    _refreshingAfterFatal = false;
    _playing = null;
    _notify();
    var at = time;
    try {
      final warmed = warm == null ? null : await _warmAnswer(warm, current);
      final info = warmed ?? await _playUrl();
      _ensureCurrent(current);
      _qualities = info.qualityOptions;
      if (!_loggedPlayUrl) {
        _loggedPlayUrl = true;
        _logger.info(LogCategory.player, 'playurl', playURLSummary(info));
      }
      at = _resumePoint(info) ?? time;
      final dash = info.dash;
      if (dash == null) throw BiliError.notDash;
      _dash = dash;
      _flacOffered = dash.flac != null && !_flacGone;
      final choice = _choose(dash);
      final ready = warm != null && warmed != null && _warmFits(warm, choice, at) ? warm : null;
      if (ready == null) _preconnect(choice);
      await _prepareAndLoad(choice, at, current, warm: ready);
      _scheduleRefresh(choice, current);
    } catch (error, stack) {
      await _handle(error, stack, at, current);
    }
  }

  /// Where an [openVideo] without a start begins, from the first playurl answer's saved progress; null after that,
  /// so a restart or a URL refresh keeps the playhead.
  double? _resumePoint(PlayURLInfo info) {
    final page = _page;
    if (!_resumeFromHistory || page == null) return null;
    _resumeFromHistory = false;
    final at = ResumePoint.start(
      lastPlayTimeMs: info.lastPlayTimeMs,
      lastPlayCid: info.lastPlayCid,
      cid: page.cid,
      duration: page.duration.toDouble(),
    );
    _logger.info(LogCategory.player, 'resume', {'at': at.round(), 'saved': info.lastPlayTimeMs ~/ 1000});
    if (at > 0) {
      _heldPosition = at;
      danmaku.seeked((at * 1000).round());
    }
    return at;
  }

  /// The engine opens its connections to the nodes while the local server check and the prepare call make their
  /// round trips; direct mode's media requests are the player's own.
  void _preconnect(TrackChoice choice) {
    if (activeMode != PlaybackMode.btr) return;
    _engine.preconnect([
      choice.video.baseURL,
      ...choice.video.backupURLs,
      choice.audio.baseURL,
      ...choice.audio.backupURLs,
    ]);
  }

  /// Another codec from the playurl answer already in hand, while its URLs are fresh, so the account sees no second
  /// call. [fresh] when that answer has only just come, so the choice it replaces says nothing about its URLs.
  Future<void> _chooseAgain(double time, {bool fresh = false}) async {
    final dash = _dash;
    final previous = _choice;
    if (dash == null || previous == null || (!fresh && urlsNearExpiry(previous, _now()))) {
      await _begin(time);
      return;
    }
    final current = _advance();
    _cancelRefresh();
    _phase = PlaybackPhase.loading;
    _heldPosition = time;
    try {
      final choice = _choose(dash);
      await _prepareAndLoad(choice, time, current);
      _scheduleRefresh(choice, current);
    } catch (error, stack) {
      await _handle(error, stack, time, current);
    }
  }

  TrackChoice _choose(Dash dash) {
    final choice = _pickTracks(dash, skipHEV1: _skipHEV1);
    _take(choice, dash);
    return choice;
  }

  /// [choice], picked from [dash], is the one playing from here: the label, the stats line, the `choice` line and the
  /// cap's.
  void _take(TrackChoice choice, Dash dash) {
    _noteRule(dash);
    final ceiling = _ceilingFor(_selectedQuality, dash);
    final free = ceiling == _selectedQuality ? null : _pick(dash, quality: _selectedQuality, skipHEV1: _skipHEV1);
    _noteCap(free != null && free.video.id > choice.video.id ? free.video.id : null, choice.video.id);
    _choice = choice;
    _choseFlac = choice.audio == dash.flac;
    _keepFastWarm();
    final playing = PlayingStream(choice.video);
    _playing = playing;
    if (choice.video.width > 0 && choice.video.height > 0) {
      _videoSize = (width: choice.video.width, height: choice.video.height);
    }
    stats.value = stats.value.copyWith(stream: playing.line(qualityName: qualityName(choice.video.id)));
    _logger.info(LogCategory.player, 'choice', {
      'quality': choice.video.id,
      'codecs': choice.video.codecs,
      'kbps': choice.video.bandwidth ~/ 1000,
      'audio': choice.audio.id,
      'audioKind': _audioKind,
      'host': Uri.tryParse(choice.video.baseURL)?.host ?? '',
      'btr': activeMode == PlaybackMode.btr,
    });
    if (!preferHdr && !TrackSelector.isHdr(ceiling)) {
      final passed = {
        for (final stream in dash.video)
          if (TrackSelector.isHdr(stream.id) && stream.id > choice.video.id && stream.id <= ceiling) stream.id,
      }.toList()..sort();
      if (passed.isNotEmpty) {
        _logger.info(LogCategory.player, 'hdr passed over', {'hdr': passed.join(','), 'quality': choice.video.id});
      }
    }
    _notify();
  }

  /// One `fast cap` line as the cap starts holding a part's choice down ([from] the quality it would take) and as it
  /// stops.
  void _noteCap(int? from, int to) {
    final was = _cap;
    _cap = from == null ? null : (from: from, to: to);
    if ((was == null) == (from == null)) return;
    _logger.info(LogCategory.player, 'fast cap', {'on': from != null, 'from': from ?? was!.to, 'to': to});
  }

  bool get _skipHEV1 => activeMode == PlaybackMode.direct && _memory.hev1LabelsHoldHEV1;

  TrackChoice? _pick(Dash dash, {required int quality, required bool skipHEV1}) => choose(
    dash,
    quality: quality,
    codecOrder: _memory.order(preferred: _codec),
    excluded: {..._memory.failedKinds, ..._rejectedHere},
    skipHEV1: skipHEV1,
    hiRes: _hiRes && !_flacRefused && !_flacGone,
    preferHdr: preferHdr,
  );

  TrackChoice _pickTracks(Dash dash, {required bool skipHEV1}) {
    final quality = _ceilingFor(_selectedQuality, dash);
    final excluded = {..._memory.failedKinds, ..._rejectedHere};
    final choice = _pick(dash, quality: quality, skipHEV1: skipHEV1);
    if (choice != null) return choice;
    final offered = TrackSelector.choose(dash, quality: quality, codecOrder: const []) != null;
    final withoutMemory =
        choose(dash, quality: quality, codecOrder: VideoCodec.values, excluded: _rejectedHere, skipHEV1: skipHEV1) !=
        null;
    _logger.warn(LogCategory.player, 'no track', {
      'excluded': (excluded.toList()..sort()).join(','),
      'offered': offered,
      'skipHEV1': skipHEV1,
      'memoryDecided': withoutMemory,
    });
    if (!offered) throw const PlaybackError(PlaybackErrorKind.noTrack);
    throw withoutMemory ? PlaybackFailure.noPlayableCodec : PlaybackFailure.unplayable;
  }

  /// TrackSelector falls back to any codec the quality has, so rejected kinds are removed from the streams
  /// first. Once anything was rejected, codecs of unknown kind are left out too. [hiRes] takes the FLAC track; without
  /// [preferHdr] HDR is passed over as [TrackSelector.choose] says.
  static TrackChoice? choose(
    Dash dash, {
    required int quality,
    required List<VideoCodec> codecOrder,
    required Set<String> excluded,
    bool skipHEV1 = false,
    bool hiRes = false,
    bool preferHdr = true,
  }) {
    final banned = {...excluded};
    if (banned.isNotEmpty) banned.add('other');
    final videos = dash.video
        .where((stream) => !banned.contains(TrackSelector.codecKind(stream)) && !(skipHEV1 && _isHEV1(stream)))
        .toList();
    if (videos.isEmpty) return null;
    return TrackSelector.choose(
      Dash(duration: dash.duration, video: videos, audio: dash.audio, flac: dash.flac),
      quality: quality,
      codecOrder: codecOrder.where((codec) => !banned.contains(codec.name)).toList(),
      hiRes: hiRes,
      preferHdr: preferHdr,
    );
  }

  bool _picksFlac(Dash dash) => _hiRes && !_flacRefused && !_flacGone && dash.flac != null;

  String get _audioKind => _choseFlac ? 'flac' : 'aac';

  /// The engine couldn't index a track, which with FLAC chosen is likely the FLAC one; its codecUnplayable is only ever
  /// the video's.
  static bool _flacRefusal(Object error) => error is PlaybackError && error.kind == PlaybackErrorKind.noSidx;

  static bool _isHEV1(DashStream stream) => stream.codecs.startsWith('hev1');

  /// Direct mode serves Bilibili's bytes unchanged and AVPlayer refuses hev1: a hev1 label plays only when the
  /// bytes hold hvc1.
  static bool directCanPlay(DashStream stream, {required String? sourceEntry}) =>
      !_isHEV1(stream) || sourceEntry == 'hvc1';

  /// Unix seconds from the signed URL's `deadline` parameter.
  static double? urlDeadline(DashStream stream) {
    final value = Uri.tryParse(stream.baseURL)?.queryParameters['deadline'];
    return value == null ? null : double.tryParse(value);
  }

  static bool urlsNearExpiry(TrackChoice choice, DateTime now) {
    final deadline = urlDeadline(choice.video);
    if (deadline == null) return false;
    return deadline - now.millisecondsSinceEpoch / 1000 < urlMarginSeconds;
  }

  /// What the playurl answer offered, for the log: qualities, codecs and hosts, never a URL.
  static Map<String, Object> playURLSummary(PlayURLInfo info) {
    String hosts(List<DashStream> streams) {
      final all = {
        for (final stream in streams)
          for (final url in [stream.baseURL, ...stream.backupURLs]) ?Uri.tryParse(url)?.host,
      }.toList()..sort();
      return all.join(',');
    }

    final dash = info.dash;
    final video = dash?.video ?? const <DashStream>[];
    return {
      'accept': info.acceptQuality.join(','),
      'streams': video.map((stream) => '${stream.id}:${stream.codecs}').join(','),
      'videoHosts': hosts(video),
      'audioHosts': hosts(dash?.audio ?? const []),
      'flac': dash?.flac != null ? 'ok' : (dash?.flacMalformed ?? false ? 'malformed' : 'none'),
      'durl': '${info.hasDurl}',
    };
  }

  /// The local server serves an init AVPlayer can read (hev1 renamed to hvc1), so a format failure in BTR mode
  /// is the player's verdict on the codec, and the same quality is tried in the next codec, still in BTR mode.
  /// A format failure after the load played only moves this playback to the next codec.
  static ItemFailureReaction reaction(
    ItemFailure failure, {
    required bool btr,
    required bool servedUnpatchedHEV1,
    required bool played,
  }) {
    if (failure == ItemFailure.format && played) return ItemFailureReaction.nextCodec;
    if (failure == ItemFailure.format && btr) return ItemFailureReaction.nextCodecRemembered;
    if (btr) return ItemFailureReaction.fallBackToDirect;
    return switch (failure) {
      ItemFailure.network => ItemFailureReaction.restart,
      ItemFailure.unknown => ItemFailureReaction.restartOnceThenNextCodec,
      // A hev1 entry served unpatched says nothing about what this phone can decode.
      ItemFailure.format =>
        servedUnpatchedHEV1 ? ItemFailureReaction.nextCodec : ItemFailureReaction.nextCodecRemembered,
    };
  }

  /// A [warm] holding [choice] gives its source instead of a prepare, unless the local server restarted or the engine
  /// changed since it was made; the engine then promotes it.
  Future<void> _prepareAndLoad(TrackChoice choice, double time, int current, {_Warm? warm}) async {
    // Prepared on an engine that is about to be replaced, the source would go with it.
    final swapping = _swapping;
    if (swapping != null) {
      await swapping.then((_) {}, onError: (Object _) {});
      _ensureCurrent(current);
    }
    final requested = activeMode;
    final restarted = await _ensureServing();
    _ensureCurrent(current);
    final PreparedSource source;
    final local = _local;
    var warmSource = warm?.source;
    if (warm != null) {
      final stale = restarted || _servedBefore(warm);
      if (stale || !identical(warm.engine, _engine)) {
        _missed(warm, stale ? 'restarted' : 'engine');
        warmSource = null;
      }
    }
    try {
      source = local != null
          ? await _engine.prepareLocal(local.files)
          : warmSource ??
                await _engine.prepare(
                  PlaybackRequest(
                    choice: choice,
                    mode: requested,
                    mediaHeaders: BiliClient.mediaHeaders,
                    startSeconds: time,
                  ),
                );
    } catch (error) {
      if (_isClosed(error)) throw _engineGone();
      final codec = error is PlaybackError && error.kind == PlaybackErrorKind.codecUnplayable;
      // AAC is tried before BTR is given up on.
      final flac = _choseFlac && _flacRefusal(error);
      if (current != _epoch || requested != PlaybackMode.btr || codec || flac) rethrow;
      // The AAC retry failed as the FLAC load did: BTR takes the blame, and direct mode picks FLAC again.
      final withdrawn = _refusedAs == 'noSidx' && _flacRefusal(error);
      if (withdrawn) _withdrawRefusal('engine');
      _logger.warn(LogCategory.player, 'btr start failed, going direct', {'error': '$error'});
      _fellBack = true;
      _updateModeStats();
      _notify();
      return _prepareAndLoad(withdrawn ? _choose(_dash!) : choice, time, current);
    }
    final fromWarm = warm != null && identical(source, warmSource) ? warm : null;
    if (current != _epoch) {
      // A warm source left unplayed is the open's to let go.
      if (fromWarm == null) _release(source.token);
      throw const _Stale();
    }
    _noteSourceEntry(source, choice);
    if (source.mode == PlaybackMode.direct && !directCanPlay(choice.video, sourceEntry: source.sourceEntry)) {
      _release(source.token);
      _logger.info(LogCategory.player, 'hev1 label holds hev1, choosing again for direct mode');
      throw const _Reroute();
    }
    final previous = _token;
    _token = source.token;
    _source = source;
    if (_fast?.token != source.token) _fast = null;
    if (fromWarm != null) {
      fromWarm.promoted = true;
      if (fromWarm.parallel) {
        _parallelOutcome = 'kept';
      } else {
        _warmOutcome = 'hit';
        _engine.promote(source.token, startSeconds: time);
      }
    }
    // A new token starts in use on the engine, so a card or page still idle marks the reload's token idle again.
    if (_idle && source.mode == PlaybackMode.btr) _engine.setIdle(source.token, true);
    if (previous != null && previous != source.token) _release(previous);
    // At a rate that already wants the file, it is asked beside the playlists' load rather than after it.
    if (_fileWanted && _capWay == null) _askFast(source.token);
    await _load(source, time, current);
  }

  void _noteSourceEntry(PreparedSource source, TrackChoice choice) {
    if (!_isHEV1(choice.video)) return;
    if (source.sourceEntry == 'hev1') _memory.noteHEV1Entry();
    _logger.info(LogCategory.player, 'hev1 label', {
      'entry': source.sourceEntry ?? 'none',
      'rewritten': source.rewroteHEV1,
      'mode': source.mode.label,
    });
  }

  Future<void> _load(PreparedSource source, double time, int current, {bool holdFrame = false}) async {
    _endRateHold('load', apply: false);
    // The load drops a queued item in the player: a step's is readied again from here.
    if (_queued?.step != null) _dropStep('load');
    _cancelQueue('load');
    _forgetCancelled();
    _seekTimer.reloadBegan();
    _itemPlayed = false;
    _comfortable = false;
    final autoplay = _playsOn;
    // Loaded paused, the first frame waits on the user: that wait is not startup time.
    if (!autoplay && !_sawFirstFrame) _firstFrameTimed = false;
    final file = _fileWanted && _fast?.token == source.token ? _fast?.uri : null;
    clock.reset(time);
    _buffered = const [];
    _onFile = file != null;
    _loadedWanting = _fileWanted && file == null;
    _loadEpoch = current;
    _jumpedTo(time);
    _awaitingLoad = true;
    _loadsOut += 1;
    try {
      await player.load(
        _sourceFor(source, file ?? source.master, startSeconds: time, autoplay: autoplay, holdFrame: holdFrame),
      );
    } finally {
      _loadsOut -= 1;
    }
    _ensureCurrent(current);
    _applyLook();
    if (!autoplay) _phase = PlaybackPhase.playing;
    _updateModeStats();
    _notify();
    final warm = _warmOutcome;
    final parallel = _parallelOutcome;
    _warmOutcome = null;
    _parallelOutcome = null;
    _logger.info(LogCategory.player, 'load', {
      'mode': modeLabel,
      'at': time,
      'play': autoplay,
      'warm': ?warm,
      'parallel': ?parallel,
      'file': ?(player.capabilities.fastNeedsFile ? file != null : null),
    });
    _followFast();
  }

  /// The rate, fit and mirroring chosen outlive the item; the defaults need no call, but 1× does after another rate.
  void _applyLook() {
    final rate = playerRate;
    if (rate != 1 || _putRate != 1) {
      _putRate = rate;
      _quietly(() => player.setRate(rate), 'rate');
    }
    if (_fit != FitMode.fit) _quietly(() => player.setFit(_fit), 'fit');
    if (_mirrored) _quietly(() => player.setMirrored(true), 'mirror');
  }

  PlayerSource _sourceFor(
    PreparedSource source,
    Uri master, {
    required double startSeconds,
    bool autoplay = true,
    bool holdFrame = false,
  }) => PlayerSource(
    master: master,
    video: source.video,
    audio: source.audio,
    headers: source.mode == PlaybackMode.direct ? source.mediaHeaders : const {},
    startSeconds: startSeconds,
    autoplay: autoplay,
    holdFrame: holdFrame,
  );

  /// Moves the player to the item [rate] wants: the file once its address is known, asked for the first time here,
  /// else the playlists; across the cap, a step to the stream on the other side, whose token alone is asked for a
  /// file. A newer load on its way does this itself once sent.
  void _followFast() {
    if (_loadEpoch != _epoch) return;
    if (_switchDue) {
      unawaited(_switchItem());
      return;
    }
    final token = _token;
    if (token == null) return;
    if (_capWay case final way?) {
      if (_step == null) _startStep(way);
      return;
    }
    if (_fileWanted && !_onFile) _askFast(token);
  }

  /// Once per token; a failed read ([PlaybackErrorKind.noSource]) is forgotten, so the user's next pick above
  /// [playlistMaxRate] (or a seek at one) asks again. Nothing else asks again for the same token, so it can't loop.
  void _askFast(String token) {
    if (_fast?.token == token) return;
    final asked = _FastFile(token);
    _fast = asked;
    final askedAt = _nowMs();
    unawaited(
      _engine
          .prepareFast(token)
          .then(
            (uri) {
              if (_disposed || !identical(_fast, asked)) return;
              asked.uri = uri;
              // The rate may have dropped to 2× or below meanwhile: the address waits for this token's next 3×.
              final switching = _switchDue;
              _logger.info(LogCategory.player, 'fast file', {'ms': (_nowMs() - askedAt).round(), 'switch': switching});
              // A load still on its way switches once it returns.
              if (switching && _loadsOut == 0) unawaited(_switchItem());
            },
            onError: (Object error) {
              if (_disposed || !identical(_fast, asked)) return;
              final retry = error is PlaybackError && error.kind == PlaybackErrorKind.noSource;
              final why = error is PlaybackError ? error.kind.name : 'engine';
              if (retry) {
                _fast = null;
              } else {
                asked.unavailable = why;
              }
              _logger.warn(LogCategory.player, 'fast file failed, staying at 2x', {
                'error': _logged(error),
                'retry': retry,
              });
              if (token == _token) _fellBackFast(why);
            },
          ),
    );
  }

  /// A switch now goes through [BiliPlayer.queue]: the player can hand over, the item in it has played, and nothing
  /// holds it paused.
  bool get _canQueue => player.capabilities.handOver && _playsOn && _itemPlayed;

  /// Why no switch between items may run now, `pip` or `background`: the small window draws only the item's layer,
  /// so the player won't hand over there, and a held load would blink. The rate changes at once regardless; the
  /// switch waits for [_resumeSwitch].
  String? get _switchHold => _pictureInPicture ? 'pip' : (_inBackground ? 'background' : null);

  static bool _holdsSwitch(String why) => why == 'pip' || why == 'background';

  /// The small window closed or the app came back: a switch the rate still wants, held meanwhile, runs now. A step
  /// readied before then goes from where the playhead is, unless its addresses are about to expire.
  void _resumeSwitch() {
    if (_disposed || _switchHold != null || !_inPlayer || _loadEpoch != _epoch) return;
    if (_step case final step? when step.armed && step.ready && !identical(_queued?.step, step)) {
      if (!urlsNearExpiry(step.choice, _now())) {
        _stepGo(step, by: 'resumed');
        return;
      }
      _dropStep('expired');
    }
    _followFast();
  }

  /// The same source again at the same second, on its file or its playlists as [rate] wants. Where [_canQueue] (and
  /// not [held]), the other item is queued [handOverLeadSeconds] ahead and taken over at [HandedOver]. Otherwise a
  /// reload, not a new start, so nothing is prepared, the play state is kept, the frame on screen is held until the
  /// new item draws, and the first frame isn't timed again (nor at all when the switch comes before it: that time would
  /// cover two loads and the file's index).
  Future<void> _switchItem({bool held = false, bool failed = false}) async {
    final source = _source;
    // A failed item has no picture to blink, and nothing would load it again once the hold ends.
    if (source == null || _token == null || _loadEpoch != _epoch || (_switchHold != null && !failed)) return;
    if (!held) {
      if (_queued != null) return;
      if (_canQueue) return _queueSwitch(source);
    }
    final current = _epoch;
    final time = currentSeconds;
    if (!_sawFirstFrame) _firstFrameTimed = false;
    // With nothing played yet, AVPlayer reports paused while the start seek runs; an item that played left its rate on
    // the player, so a pause after it is the user's.
    if (_itemPlayed) _switchLoad = true;
    try {
      await _load(source, time, current, holdFrame: true);
    } catch (error, stack) {
      await _handle(error, stack, time, current);
    }
  }

  /// [_switchItem]'s queue: the token's other item, behind the one playing, which plays on at [playerRate] until the
  /// player goes over at [handOverLeadSeconds] of it from here.
  void _queueSwitch(PreparedSource source) {
    final toFile = !_onFile;
    final master = toFile ? _fastUri : source.master;
    if (master == null) return;
    final at = currentSeconds + handOverLeadSeconds * _movingRate;
    _queueOn(
      _sourceFor(source, master, startSeconds: at),
      kind: toFile && _loadedWanting ? 'open' : 'rate',
      at: at,
      toFile: toFile,
    );
  }

  /// The rate the playhead moves at: a held finger's, over [playerRate].
  double get _movingRate => _speedUp ?? playerRate;

  void _queueOn(PlayerSource source, {required String kind, required double at, required bool toFile, _CapStep? step}) {
    _cancelQueue('replaced');
    final queued = _Queued(
      id: ++_queueIds,
      epoch: _epoch,
      kind: kind,
      at: at,
      toFile: toFile,
      source: source,
      step: step,
    );
    _queued = queued;
    final rate = _queueRate(toFile: toFile);
    _trace('queue', {
      'kind': kind,
      'item': toFile ? 'file' : 'playlist',
      'at': _s(at),
      'rate': rate,
      'pos': _s(currentSeconds),
      'ahead': _s((at - currentSeconds) / _movingRate),
    });
    unawaited(
      player.queue(source, at: at, rate: rate, id: queued.id).catchError((Object error) {
        if (identical(_queued, queued)) _queueDropped(queued.id, '$error');
      }),
    );
  }

  double _queueRate({required bool toFile}) => _speedUp ?? (toFile ? _wantedRate : min(_wantedRate, playlistMaxRate));

  /// Forgets the queued switch, if any, and tells the player to drop it; it is kept in [_cancelled] until the player
  /// answers whether it had already gone over to it. A step's is dropped by [_dropStep], and its token released once
  /// that answer says it never played.
  void _cancelQueue(String why) {
    final queued = _queued;
    if (queued == null) return;
    _queued = null;
    queued.cancelledFor = why;
    if (identical(_rateHold?.queued, queued)) _endRateHold(why);
    _cancelled[queued.id] = queued;
    _logger.info(LogCategory.player, 'hand over cancelled', _traced({'why': why, 'kind': queued.kind}));
    unawaited(
      Future.sync(player.cancelQueue).then(
        (tookOver) {
          if (_cancelled.remove(queued.id) == null) return;
          tookOver ? _adopt(queued, 'cancel') : _letQueueGo(queued);
        },
        onError: (Object error) {
          _logger.warn(LogCategory.player, 'cancel queue failed', {'error': '$error'});
          if (_cancelled.remove(queued.id) != null) _letQueueGo(queued);
        },
      ),
    );
  }

  /// A cancelled queue's item never played: a dropped step's token goes now.
  void _letQueueGo(_Queued queued) {
    final step = queued.step;
    final token = step?.source?.token;
    if (step == null || !step.dropped || token == null || token == _token) return;
    _quietly(() => step.engine.release(token), 'release');
  }

  /// A load replaces whatever the player went over to, so no cancel's answer is waited for.
  void _forgetCancelled() {
    final cancelled = [..._cancelled.values];
    _cancelled.clear();
    cancelled.forEach(_letQueueGo);
  }

  /// The live queue's item took over: committed with the playhead the player sent. A cancelled queue's [HandedOver],
  /// come before its cancel's answer, adopts it. Any other is an older queue's, and ignored.
  void _handedOver(HandedOver event) {
    final queued = _queued;
    if (queued == null || queued.id != event.id) {
      if (_cancelled.remove(event.id) case final cancelled?) _adopt(cancelled, 'event');
      return;
    }
    _queued = null;
    if (queued.step case final step? when !identical(_step, step)) return;
    // The player's playhead as the event left it; the clock may already be past it, and must not step back.
    final seconds = max(event.seconds, currentSeconds);
    _commitQueued(queued, seconds: seconds);
    _logger.info(LogCategory.player, 'hand over', {
      'kind': queued.kind,
      'gapMs': event.gapMs.round(),
      'at': (queued.at * 10).round() / 10,
      'seconds': (event.seconds * 100).round() / 100,
      'late': ((event.seconds - queued.at) * 1000).round(),
    });
    _notify();
    _followFast();
  }

  /// A queue cancelled just as the player went over to it: it is what plays, so it is committed as a hand-over would
  /// be, and the action that cancelled it (a seek, a rate) is followed from it. A queue of an older playback, or one
  /// a load has since replaced, is only let go.
  void _adopt(_Queued queued, String by) {
    if (_disposed || queued.epoch != _epoch || _loadEpoch != _epoch) return _letQueueGo(queued);
    if (queued.step != null) {
      // Started or queued from the item the controller took to be playing; they follow the adopted one again below.
      _dropStep('adopted');
      _cancelQueue('adopted');
    } else if (_queued?.step == null) {
      _cancelQueue('adopted');
    }
    // The seconds a HandedOver carries may predate a seek since, so the clock only takes the rate.
    _commitQueued(queued);
    // A step up committed at a rate that no longer caps clears the cap, yet its stream is the capped one: the cap
    // stands, so the step back down follows.
    if (queued.step case final step? when step.way == _CapWay.up && _cap == null && step.from > step.choice.video.id) {
      _noteCap(step.from, step.choice.video.id);
    }
    _logger.info(LogCategory.player, 'hand over adopted', {'kind': queued.kind, 'by': by, 'why': ?queued.cancelledFor});
    _notify();
    _followFast();
  }

  /// What a held load would have committed, with no reload, no new first frame and the play state as it is.
  void _commitQueued(_Queued queued, {double? seconds}) {
    _endRateHold('handOver', apply: false);
    if (queued.step case final step?) {
      final current = _commitStep(step);
      _loadEpoch = current;
      _scheduleRefresh(step.choice, current);
    }
    _onFile = queued.toFile;
    _buffered = const [];
    final rate = playerRate;
    final put = _speedUp ?? rate;
    if (seconds == null || !clock.handle(PositionChanged(seconds: seconds, hostMs: _nowMs(), rate: put))) {
      clock.handle(RateChanged(put));
    }
    _putRate = rate;
    _quietly(() => player.setRate(put), 'rate');
    _jumpedTo(currentSeconds);
    _warmFastIfDue('handOver');
  }

  /// The player won't hand over queue [id] ([why]): the held load instead, at once for the token's other item, at
  /// its second for a step. A step the player wasn't ready for in time is queued again while the item playing goes on
  /// ([_requeueStep]); one too near the end is dropped, since its second has passed and the held load would freeze the
  /// frame for the last second the item playing reaches by itself. An older queue's answer changes nothing.
  void _queueDropped(int id, String why) {
    final queued = _queued;
    if (queued == null || queued.id != id) return;
    _queued = null;
    _logger.info(LogCategory.player, 'hand over dropped', _traced({'why': why, 'kind': queued.kind}));
    if (identical(_rateHold?.queued, queued)) _endRateHold(why);
    // The step, or the rate's switch, stays due for [_resumeSwitch].
    if (_holdsSwitch(why)) return;
    // Out of the event's own delivery: a player that reports synchronously would fire the load's inside it.
    scheduleMicrotask(() {
      if (queued.step case final step?) {
        if (!identical(_step, step) || _queued != null) return;
        if (why == 'notReady' && _itemGoesOn) {
          _requeueStep(step);
        } else if (why == 'end' && _itemGoesOn) {
          _dropStep('end');
        } else {
          _waitFor(step);
        }
      } else if (_switchDue && _queued == null) {
        unawaited(_switchItem(held: true));
      }
    });
  }

  /// The item in the player plays on by itself: nothing holds it paused, and it hasn't ended or failed.
  bool get _itemGoesOn => _playsOn && _status != PlayerStatus.ended && _phase != PlaybackPhase.failed;

  /// A step whose item the player had not readied by its second, queued once more from the playhead with twice its
  /// lead; dropped again, it is given up until [_stepParked]'s check, a pick or a seek. Either way the item playing goes
  /// on: the held load would freeze the frame for as long as the new item takes to start, 1.8 s for 4K on the phone.
  /// The comfort check's step up, dropped again, takes that held load once all the same: the rate picked waits on it,
  /// and nothing else would start it before a pick or a seek. A second within the player's end margin, or a held load
  /// that would draw only within it, is given up.
  void _requeueStep(_CapStep step) {
    if (step.requeued) {
      if (step.fromComfort && step.armed && step.way == _CapWay.up) {
        final end = duration.value;
        // The load takes about the step's lead to draw: nearer the end, it would only freeze the last frame.
        if (end > 0 && currentSeconds >= end - handOverEndMarginSeconds - _stepLead(step) * _movingRate) {
          _trace('giveUp', {'how': 'end'});
          _dropStep('end');
          return;
        }
        _trace('giveUp', {'how': 'load'});
        unawaited(_switchStep(step, why: 'comfort'));
        return;
      }
      _trace('giveUp', {'how': step.fromComfort ? 'drop' : 'park'});
      _dropStep('notReady');
      _stepParked = !step.fromComfort;
      return;
    }
    final at = currentSeconds + 2 * _stepLead(step) * _movingRate;
    final end = duration.value;
    if (end > 0 && at >= end - handOverEndMarginSeconds) {
      _trace('giveUp', {'how': 'end'});
      _dropStep('end');
      return;
    }
    step.requeued = true;
    _queueStep(step, at, why: 'requeue');
  }

  /// The background half of a switch across the cap, while what plays goes on: the stream a pick now takes, prepared
  /// to start [capStepLeadSeconds] of playing ahead of the playhead (twice that on a [retry]; where the player hands
  /// over, its item's lead and [stepReadySeconds]), or where it stands while paused; then its start downloaded and,
  /// going up, its file made ([_runStep]). Nothing shows of it until [_switchStep] or a hand-over. Not [armed]
  /// ([readyFast]'s), it is readied for [readyRate] and waits for the pick.
  void _startStep(_CapWay way, {int retry = 0, bool armed = true, bool fromComfort = false}) {
    _stepParked = false;
    if (_switchHold != null) return;
    final dash = _dash;
    final rate = armed ? _wantedRate : readyRate;
    final choice = dash == null
        ? null
        : _pick(dash, quality: _ceilingAt(_selectedQuality, dash, rate), skipHEV1: _skipHEV1);
    final from = _choice;
    if (dash == null || choice == null || from == null) return;
    final now = currentSeconds;
    // Until the pick, the playlists run at no more than 2×, which is what they run at after it; where the player hands
    // over, the pick keeps the rate playing now until the step's hand-over ([_rateHold]), unless the tuning turns the
    // hold off.
    final moving = armed || (player.capabilities.handOver && _tuning.hold) ? _movingRate : playlistMaxRate;
    final lead = player.capabilities.handOver
        ? moving * (_itemLead(toFile: way == _CapWay.up) + (armed ? _tuning.stepReadySeconds : 0))
        : max(2.0, moving * capStepLeadSeconds) * (way == _CapWay.down ? 2 : 1) * (retry + 1);
    final at = _playsOn ? now + lead : now;
    final end = duration.value;
    if (end > 0 && at >= end) {
      if (_stepEndNoted != _epoch) {
        _stepEndNoted = _epoch;
        _logger.info(
          LogCategory.player,
          'fast cap step dropped',
          _traced({'why': 'end', 'to': choice.video.id, 'retry': retry}),
        );
      }
      return;
    }
    final step = _CapStep(
      way: way,
      choice: choice,
      dash: dash,
      at: at,
      retry: retry,
      from: from.video.id,
      engine: _engine,
      serverGeneration: _engine.serverGeneration,
      armed: armed,
      fromComfort: fromComfort,
    );
    _step = step;
    _trace('step', {
      'way': way.name,
      'kind': way == _CapWay.up ? 'file' : 'playlist',
      'lead': _s(lead / moving),
      'at': _s(at),
      'pos': _s(now),
      'rate': moving,
      'armed': armed,
      'retry': ?(retry == 0 ? null : retry),
      'comfort': ?(fromComfort ? true : null),
    });
    unawaited(_runStep(step));
  }

  /// The least wall time between a step's queue and its hand-over, by the item it queues, as [_tuning] sets it.
  double _itemLead({required bool toFile}) => toFile ? _tuning.fileStepLeadSeconds : _tuning.playlistsStepLeadSeconds;

  double _stepLead(_CapStep step) => _itemLead(toFile: _stepFile(step) != null);

  /// The item a step queues: its file going up (made only then, [_runStep]), else its playlists.
  Uri? _stepFile(_CapStep step) => _fileWanted ? step.fastUri : null;

  Future<void> _runStep(_CapStep step) async {
    final engine = step.engine;
    final began = _nowMs();
    try {
      final source = await engine.prepare(
        PlaybackRequest(
          choice: step.choice,
          mode: activeMode,
          mediaHeaders: BiliClient.mediaHeaders,
          startSeconds: step.at,
        ),
      );
      if (step.dropped) {
        _quietly(() => engine.release(source.token), 'release');
        return;
      }
      step.source = source;
      final prepared = _nowMs();
      step.prepareMs = prepared - began;
      _noteSourceEntry(source, step.choice);
      if (source.mode == PlaybackMode.direct && !directCanPlay(step.choice.video, sourceEntry: source.sourceEntry)) {
        _dropStep('hev1');
        return;
      }
      Future<void> fast() async {
        try {
          step.fastUri = await engine.prepareFast(source.token);
        } catch (_) {
          step.failedIn ??= 'fast';
          rethrow;
        }
        step.fastMs = _nowMs() - prepared;
      }

      Future<void> primed() async {
        try {
          await engine.primed(source.token);
        } catch (_) {
          step.failedIn ??= 'primed';
          rethrow;
        }
        step.primedMs = _nowMs() - prepared;
      }

      await Future.wait([primed(), if (step.way == _CapWay.up) fast()], eagerError: true);
      if (step.dropped) return;
      _stepReady(step);
    } catch (error, stack) {
      // Released by its drop, its token answers closed: that is no one's failure.
      if (step.dropped || !identical(_step, step)) return;
      if (_isClosed(error)) {
        _dropStep('engine');
        _fail(_engineGone(), stack);
        return;
      }
      _dropStep('failed', error: error, stage: step.failedIn ?? 'prepare');
    }
  }

  /// Everything the step's switch needs is in hand; one [readyFast] readied waits here for the pick.
  void _stepReady(_CapStep step) {
    step.readyMs = _nowMs();
    if (step.armed) _stepGo(step, by: 'ready');
  }

  /// Paused, the step switches at once; playing, at its second: queued there where the player hands over (or its
  /// item's lead from the playhead when that second is nearer or passed), else loaded once the playhead reaches it. A
  /// held load's step that passed its second meanwhile runs once more with twice the lead, then switches wherever it
  /// is. [by] says what let it go (`picked`, `ready` or `resumed`), which is why a queue past its second is late.
  void _stepGo(_CapStep step, {required String by}) {
    if (_switchHold != null) return;
    if (!_playsOn) {
      unawaited(_switchStep(step, why: 'paused'));
    } else if (player.capabilities.handOver) {
      final fromHere = currentSeconds + _stepLead(step) * _movingRate;
      _queueStep(step, max(step.at, fromHere), why: step.at >= fromHere ? 'ahead' : by);
    } else if (currentSeconds <= step.at) {
      _waitFor(step);
    } else if (step.retry == 0) {
      _dropStep('overshot');
      if (_capWay == step.way) _startStep(step.way, retry: 1);
    } else {
      unawaited(_switchStep(step, why: 'overshot'));
    }
  }

  /// The step's stream queued behind what plays, to take over at [at]: its file going up, its playlists going down.
  /// [why] it is queued there: its own second still a lead ahead (`ahead`), or what made it late.
  void _queueStep(_CapStep step, double at, {required String why}) {
    if (!identical(step.engine, _engine) || step.serverGeneration != _engine.serverGeneration) {
      _dropStep('restarted');
      if (_capWay == step.way) _startStep(step.way);
      return;
    }
    final source = step.source!;
    final file = _stepFile(step);
    if (_tuning.trace) {
      _trace('lead', {
        'kind': file != null ? 'file' : 'playlist',
        'lead': _stepLead(step),
        'ahead': _s((at - currentSeconds) / _movingRate),
        'at': _s(at),
        'plan': _s(step.at),
        'pos': _s(currentSeconds),
        'rate': _movingRate,
        'why': why,
        'prepMs': (step.prepareMs + max(step.primedMs, step.fastMs ?? 0)).round(),
        if (step.readyMs case final ready?) 'waitedMs': (_nowMs() - ready).round(),
      });
    }
    // Without a playhead of its own, the step's token reads its start as a lowest-priority aside to what plays.
    if (source.mode == PlaybackMode.btr || file != null) {
      step.engine.updatePlayhead(
        source.token,
        seconds: at,
        rate: _queueRate(toFile: file != null),
      );
      step.engine.hint(source.token, at);
    }
    _queueOn(
      _sourceFor(source, file ?? source.master, startSeconds: at),
      kind: 'step',
      at: at,
      toFile: file != null,
      step: step,
    );
  }

  /// A timer for the gap to the step's second at the rate the playhead moves, checked against the playhead when it
  /// fires and on every position reading (a held 2× moves it faster than [playerRate]); paused meanwhile, the step
  /// switches at once.
  void _waitFor(_CapStep step) {
    step.wait?.cancel();
    step.wait = null;
    final gap = step.at - currentSeconds;
    if (gap <= 0 || !_playsOn) {
      unawaited(_switchStep(step, why: _playsOn ? 'second' : 'paused'));
      return;
    }
    // A clock held just short of the second would otherwise re-arm at once.
    final micros = max(100000, (gap / playerRate * Duration.microsecondsPerSecond).ceil());
    step.wait = _startTimer(Duration(microseconds: micros), () {
      step.wait = null;
      if (identical(_step, step)) _waitFor(step);
    });
  }

  /// The step's one load, at the second the playhead stands at, as [_switchItem] loads: the play state kept, the frame
  /// held until the new item draws, the first frame not timed again. Its stream is the choice from here, and the one
  /// it replaces is released. [why] the held load rather than a hand-over: `paused`, `second` (reached without one),
  /// `overshot` or `comfort`.
  Future<void> _switchStep(_CapStep step, {required String why}) async {
    if (!identical(_step, step) || _switchHold != null) return;
    // A server restarted since the prepare left the step's addresses naming the old listener.
    if (!identical(step.engine, _engine) || step.serverGeneration != _engine.serverGeneration) {
      _dropStep('restarted');
      if (_capWay == step.way) _startStep(step.way);
      return;
    }
    _trace('stepLoad', {'why': why, 'pos': _s(currentSeconds), 'plan': _s(step.at)});
    // The load puts the pick's rate.
    _endRateHold('held', apply: false);
    if (identical(_queued?.step, step)) _cancelQueue('held');
    final time = currentSeconds;
    if (!_sawFirstFrame) _firstFrameTimed = false;
    if (_itemPlayed) _switchLoad = true;
    final current = _commitStep(step);
    try {
      await _load(step.source!, time, current, holdFrame: true);
      _scheduleRefresh(step.choice, current);
    } catch (error, stack) {
      await _handle(error, stack, time, current);
    }
  }

  /// The step's stream is the choice from here, under a new epoch, and the one it replaces is released; the item
  /// itself is the caller's to put in the player.
  int _commitStep(_CapStep step) {
    _step = null;
    step.wait?.cancel();
    final source = step.source!;
    final previous = _token;
    final current = _advance();
    _cancelRefresh();
    _logger.info(LogCategory.player, 'fast cap step', {
      'from': step.from,
      'to': step.choice.video.id,
      'at': (step.at * 10).round() / 10,
      'prepareMs': step.prepareMs.round(),
      'fastMs': ?step.fastMs?.round(),
      'primedMs': step.primedMs.round(),
      'waitedMs': (_nowMs() - step.readyMs!).round(),
      'retry': step.retry,
      'requeued': ?(step.requeued ? true : null),
      'paused': ?(_playsOn ? null : true),
    });
    _take(step.choice, step.dash);
    _token = source.token;
    _source = source;
    _fast = step.fastUri == null ? null : (_FastFile(source.token)..uri = step.fastUri);
    if (_idle && source.mode == PlaybackMode.btr) _engine.setIdle(source.token, true);
    if (previous != null && previous != source.token) _release(previous);
    return current;
  }

  /// Drops the step under way, if any, saying [why]: its queued item is cancelled, and its source released, now or as
  /// it lands, or once the cancel answers that its item never played. A step up that failed leaves the rate at 2×,
  /// which the page hears.
  void _dropStep(String why, {Object? error, String? stage}) {
    final step = _step;
    if (step == null) return;
    _step = null;
    step.dropped = true;
    step.wait?.cancel();
    if (identical(_queued?.step, step)) _cancelQueue(why);
    final awaitingCancel = _cancelled.values.any((queued) => identical(queued.step, step));
    if (step.source case final source? when !awaitingCancel) {
      _quietly(() => step.engine.release(source.token), 'release');
    }
    if (step.armed && step.way == _CapWay.up && (why == 'failed' || why == 'hev1')) _fellBackFast(why);
    final fields = _traced({
      'why': why,
      'to': step.choice.video.id,
      'retry': step.retry,
      'stage': ?stage,
      'error': ?(error == null ? null : _logged(error)),
    });
    if (error == null) {
      _logger.info(LogCategory.player, 'fast cap step dropped', fields);
    } else {
      _logger.warn(LogCategory.player, 'fast cap step dropped', fields);
    }
  }

  /// A server that could not be bound again, or an engine isolate that is gone, fails the playback; the user
  /// retries from there.
  Future<bool> _ensureServing() async {
    try {
      final restarted = await _engine.ensureServing();
      if (restarted) _logger.warn(LogCategory.server, 'restarted');
      return restarted;
    } on PlaybackError catch (error) {
      _logger.error(LogCategory.server, 'probe failed', {'error': '$error'});
      rethrow;
    } catch (error) {
      _logger.error(LogCategory.server, 'probe failed', {'error': '$error'});
      if (_isClosed(error)) throw _engineGone();
      return false;
    }
  }

  static bool _isClosed(Object error) => error is RipperError && error.kind == RipperErrorKind.closed;

  /// The next [open] starts a new engine.
  PlaybackError _engineGone() {
    if (!_engineClosed) _logger.error(LogCategory.engine, 'engine closed, a new one starts on the next open');
    _engineClosed = true;
    return const PlaybackError(PlaybackErrorKind.serverDown);
  }

  /// Swaps run one after another, so the engine asked for last is the one left, whatever each takes to start.
  Future<void> _replaceEngine([Future<PlaybackEngine> Function()? starter]) {
    final swap = _swapEngine(_swapping, starter);
    _swapping = swap;
    return swap.whenComplete(() {
      if (identical(_swapping, swap)) _swapping = null;
    });
  }

  Future<void> _swapEngine(Future<void>? previous, Future<PlaybackEngine> Function()? starter) async {
    if (previous != null) await previous.then((_) {}, onError: (Object _) {});
    final start = starter ?? _startEngine;
    if (start == null) throw const PlaybackError(PlaybackErrorKind.serverDown);
    final old = _engine;
    final next = await start();
    if (_disposed) {
      _quietly(next.dispose, 'engine dispose');
      throw const _Stale();
    }
    _dropWarm('engine');
    _cancelWarmFast('engine');
    _fastWarmed = null;
    unawaited(_engineStats.cancel());
    unawaited(_engineFatals.cancel());
    _engine = next;
    _engineStats = _listenToStats(next);
    _engineFatals = _listenToFatals(next);
    _engineClosed = false;
    if (_nodeMode case final mode?) next.setNodeMode(mode);
    _quietly(old.dispose, 'old engine dispose');
    _logger.info(LogCategory.engine, 'engine replaced');
  }

  StreamSubscription<EngineSnapshot> _listenToStats(PlaybackEngine engine) => engine.stats.listen(
    _onEngineStats,
    onError: (Object error) {
      _logger.warn(LogCategory.engine, 'stats failed', {'error': '$error'});
    },
  );

  StreamSubscription<FatalReport> _listenToFatals(PlaybackEngine engine) => engine.fatals.listen(_onEngineFatal);

  /// Prepares the current choice again at the current position, or starts over with fresh URLs when they
  /// are about to expire.
  Future<void> _reload(int current) async {
    final choice = _choice;
    if (choice == null || current != _epoch) return;
    final time = currentSeconds;
    if (urlsNearExpiry(choice, _now())) {
      await _begin(time);
      return;
    }
    if (activeMode == PlaybackMode.direct && !directCanPlay(choice.video, sourceEntry: _source?.sourceEntry)) {
      await _chooseAgain(time);
      return;
    }
    final next = _advance();
    _cancelRefresh();
    try {
      await _prepareAndLoad(choice, time, next);
      _scheduleRefresh(choice, next);
    } catch (error, stack) {
      await _handle(error, stack, time, next);
    }
  }

  /// A user's pause survives a mode, quality or codec change. A cached part has one stream in one mode.
  Future<void> _restart({required bool sameChoice}) async {
    if (_page == null || _local != null) return;
    if (sameChoice && _choice != null && _token != null) {
      await _reload(_epoch);
      return;
    }
    final time = currentSeconds;
    // While a load is out, _playWhenLoaded is the open's own answer (a paused open stays paused); a failed one plays.
    final autoplay = _phase == PlaybackPhase.failed ? true : _playWhenLoaded;
    _stopPlayback();
    await _startPlayback(time, autoplay: autoplay);
  }

  Future<void> _handle(Object error, StackTrace stack, double time, int current) async {
    if (current != _epoch || error is _Stale) return;
    if (_local != null) {
      _logger.warn(LogCategory.player, 'local prepare failed', {'error': _logged(error)});
      _fail(_localFailure(error), stack);
      return;
    }
    if (error is _Reroute) {
      await _chooseAgain(time);
      return;
    }
    final choice = _choice;
    if (_choseFlac && _flacRefusal(error)) {
      await _refuseFlac('engine', 'noSidx', '$error', time);
      return;
    }
    if (error is PlaybackError && error.kind == PlaybackErrorKind.codecUnplayable && choice != null) {
      _logger.warn(LogCategory.player, 'codec unplayable', {'reason': error.detail ?? ''});
      await _nextCodec(TrackSelector.codecKind(choice.video), remember: false, time: time);
      return;
    }
    _fail(error, stack);
  }

  Future<void> _nextCodec(String kind, {required bool remember, required double time}) async {
    if (remember) {
      _memory.markFailed(kind);
    } else {
      _rejectedHere.add(kind);
    }
    _logger.warn(LogCategory.player, 'codec failed', {'kind': kind, 'remembered': remember, 'mode': modeLabel});
    await _chooseAgain(time);
  }

  /// The FLAC track failed where AAC would not have: the part goes on with AAC from [time], once, and the page hears
  /// of it once AAC plays. Nothing is remembered against the video's codec, and Hi-Res stays asked for, so the next
  /// part tries FLAC.
  Future<void> _refuseFlac(String by, String how, String reason, double time) async {
    _flacRefused = true;
    _refusedAs = how;
    _logger.warn(LogCategory.player, 'flac refused, playing aac', {
      'by': by,
      'how': how,
      'reason': reason,
      'mode': modeLabel,
    });
    await _chooseAgain(time);
  }

  /// The AAC load failed as the FLAC one had, before it played: the failure was the video's or BTR's all along, and
  /// they take the blame as they would without Hi-Res, with FLAC picked again and nothing said.
  void _withdrawRefusal(String by) {
    _flacRefused = false;
    _refusedAs = null;
    _logger.info(LogCategory.player, 'flac refusal withdrawn', {'by': by, 'mode': modeLabel});
  }

  Future<void> _itemFailed(PlayerFailed event) async {
    final choice = _choice;
    if (choice == null) return;
    final current = _epoch;
    final failure = classifyFailure(event);
    _playerFailure = event.message;
    _logger.error(LogCategory.player, 'item failed', {
      'mode': modeLabel,
      'kind': failure.name,
      'error': event.message,
      'domain': event.domain ?? '',
      'code': event.code ?? 0,
    });
    final time = currentSeconds;
    if (_onFile) {
      // The file is ours, not the stream: its failure blames no codec, and the playlists carry on at 2× for this token.
      if (_fast case final fast?) {
        fast.uri = null;
        fast.unavailable = 'player';
      }
      _logger.warn(LogCategory.player, 'fast file failed, back to the playlists', {'at': time.round()});
      _fellBackFast('player');
      // Out of the failure's own event first: a player that reports synchronously would fire the load's inside it.
      await Future<void>.value();
      if (current == _epoch) await _switchItem(held: true, failed: true);
      return;
    }
    if (_local != null) {
      await _localItemFailed(failure, current);
      return;
    }
    // Before the video's codec is blamed: an unexplained failure after the item played is more likely the network.
    if (_choseFlac && (failure == ItemFailure.format || (failure == ItemFailure.unknown && !_itemPlayed))) {
      await _refuseFlac('player', failure.name, event.message, time);
      return;
    }
    // Set only until an AAC load plays, so this one hasn't.
    if (_refusedAs == failure.name) _withdrawRefusal('player');
    final kind = TrackSelector.codecKind(choice.video);
    final source = _source;
    final unpatched = source != null && source.mode == PlaybackMode.direct && source.sourceEntry == 'hev1';
    switch (reaction(
      failure,
      btr: activeMode == PlaybackMode.btr,
      servedUnpatchedHEV1: unpatched,
      played: _itemPlayed,
    )) {
      case ItemFailureReaction.fallBackToDirect:
        await _fallBackToDirect('item failed in btr mode', current);
      case ItemFailureReaction.nextCodec:
        await _nextCodec(kind, remember: false, time: time);
      case ItemFailureReaction.nextCodecRemembered:
        await _nextCodec(kind, remember: true, time: time);
      case ItemFailureReaction.restart:
        if (!_claimNetworkRestart()) {
          _fail(PlaybackFailure.network, StackTrace.current);
          return;
        }
        _logger.warn(LogCategory.player, 'restarting with fresh urls', {'at': time});
        await _begin(time);
      case ItemFailureReaction.restartOnceThenNextCodec:
        // Unexplained failures are often expired URLs: one fresh start before the codec is blamed.
        if (!_unknownRetried.contains(kind) && _claimNetworkRestart()) {
          _unknownRetried.add(kind);
          _logger.warn(LogCategory.player, 'unexplained failure, restarting with fresh urls', {
            'at': time,
            'kind': kind,
          });
          await _begin(time);
        } else {
          await _nextCodec(kind, remember: false, time: time);
        }
    }
  }

  /// The files hold one codec, so a refusal ends it; anything else is the local server's, which is prepared again
  /// once a minute at most.
  Future<void> _localItemFailed(ItemFailure failure, int current) async {
    if (failure == ItemFailure.format) {
      _fail(PlaybackFailure.localUnplayable, StackTrace.current);
      return;
    }
    if (!_claimNetworkRestart()) {
      _fail(PlaybackFailure.unplayable, StackTrace.current);
      return;
    }
    _logger.warn(LogCategory.player, 'local item failed, preparing again', {'at': currentSeconds});
    await _reload(current);
  }

  /// What a cached part's failure tells the user: its codec, its files, or the local server.
  static Object _localFailure(Object error) => switch (error) {
    PlaybackError(kind: PlaybackErrorKind.codecUnplayable) => PlaybackFailure.localUnplayable,
    PlaybackError(kind: PlaybackErrorKind.serverDown) => error,
    PlaybackError() || FileSystemException() => PlaybackFailure.localMissing,
    _ => error,
  };

  Future<void> _fallBackToDirect(String reason, int current) async {
    final choice = _choice;
    if (current != _epoch || choice == null) return;
    final next = _advance();
    _cancelRefresh();
    _fellBack = true;
    _phase = PlaybackPhase.loading;
    _updateModeStats();
    _notify();
    final time = currentSeconds;
    final expiring = urlsNearExpiry(choice, _now());
    _logger.warn(LogCategory.player, 'fallback to direct', {'reason': reason, 'at': time, 'urlsExpiring': expiring});
    if (expiring) {
      await _begin(time);
      return;
    }
    // A refusal withdrawn just now leaves AAC chosen where a pick takes FLAC again.
    final dash = _dash;
    final repick = dash != null && _choseFlac != _picksFlac(dash);
    if (repick || !directCanPlay(choice.video, sourceEntry: _source?.sourceEntry)) {
      await _chooseAgain(time);
      return;
    }
    try {
      await _prepareAndLoad(choice, time, next);
      _scheduleRefresh(choice, next);
    } catch (error, stack) {
      await _handle(error, stack, time, next);
    }
  }

  /// A BTR request failed after every retry: fresh URLs once per start, then direct mode.
  Future<void> _ripperFailed(String error, int current) async {
    if (current != _epoch || _choice == null) return;
    // A pipelined request that failed before the refresh landed says nothing about the new URLs.
    if (_refreshingAfterFatal) {
      _logger.info(LogCategory.player, 'btr range failed during url refresh, ignored', {'error': error});
      return;
    }
    if (!_refreshedAfterFatal) {
      _refreshedAfterFatal = true;
      _refreshingAfterFatal = true;
      _logger.warn(LogCategory.player, 'btr range failed, refreshing urls', {'error': error});
      await _refreshUrls(current);
      if (current == _epoch) _refreshingAfterFatal = false;
      return;
    }
    await _fallBackToDirect('btr failed again', current);
  }

  bool _claimNetworkRestart() {
    final now = _now();
    final last = _lastNetworkRestart;
    if (last != null && now.difference(last).inMilliseconds < networkRestartSeconds * 1000) return false;
    _lastNetworkRestart = now;
    return true;
  }

  void _scheduleRefresh(TrackChoice choice, int current, {bool retry = false}) {
    _cancelRefresh();
    final double wait;
    if (retry) {
      wait = refreshRetrySeconds;
    } else {
      final deadline = urlDeadline(choice.video);
      if (deadline == null) return;
      wait = max(minRefreshWaitSeconds, deadline - _now().millisecondsSinceEpoch / 1000 - urlMarginSeconds);
    }
    _refreshTimer = _startTimer(Duration(milliseconds: (wait * 1000).round()), () {
      _refreshTimer = null;
      if (current == _epoch) unawaited(_refreshUrls(current));
    });
  }

  /// BTR swaps the engine's URLs in place; direct mode's playlists name the CDN, so it reloads where it is.
  Future<void> _refreshUrls(int current) async {
    final choice = _choice;
    final token = _token;
    if (choice == null || token == null || current != _epoch) return;
    final TrackChoice refreshed;
    try {
      final info = await _playUrl();
      if (current != _epoch || token != _token) return;
      final dash = info.dash;
      final video = dash?.video
          .where((stream) => stream.id == choice.video.id && stream.codecid == choice.video.codecid)
          .firstOrNull;
      // The FLAC track isn't in the AAC list.
      final audio = _choseFlac ? dash?.flac : dash?.audio.where((stream) => stream.id == choice.audio.id).firstOrNull;
      // The FLAC addresses can't be renewed, and stop working at their deadline.
      final flacGone = _choseFlac && dash != null && dash.flac == null;
      if (flacGone) _flacGone = true;
      // Another codec chosen later must come from these URLs, not the ones about to expire.
      if (dash != null) {
        _dash = dash;
        _flacOffered = dash.flac != null && !_flacGone;
      }
      _qualities = info.qualityOptions;
      _notify();
      if (flacGone) {
        if (!_hiResRefusals.isClosed) _hiResRefusals.add(null);
        final time = currentSeconds;
        _logger.warn(LogCategory.player, 'flac gone on refresh', {'at': time.round(), 'mode': modeLabel});
        // Let go first, so a failure of the FLAC item meanwhile can't be taken for the AAC load's.
        _heldPosition = time;
        _advance();
        _teardownPlayback();
        _playing = null;
        // Left set, the AAC load's own range failures would be ignored as this refresh's.
        _refreshingAfterFatal = false;
        await _chooseAgain(time, fresh: true);
        return;
      }
      if (video == null || audio == null) {
        _logger.warn(LogCategory.player, 'url refresh found no matching streams');
        return;
      }
      refreshed = TrackChoice(video: video, audio: audio);
      if (activeMode == PlaybackMode.btr) {
        await _engine.replaceUrls(token, TrackKind.video, primary: video.baseURL, backups: video.backupURLs);
        await _engine.replaceUrls(token, TrackKind.audio, primary: audio.baseURL, backups: audio.backupURLs);
        if (current != _epoch || token != _token) return;
        _choice = refreshed;
        _logger.info(LogCategory.player, 'urls refreshed', {'mode': modeLabel});
        _scheduleRefresh(refreshed, current);
        return;
      }
    } catch (error) {
      _logger.warn(LogCategory.player, 'url refresh failed, retrying', {
        'error': '$error',
        'seconds': refreshRetrySeconds,
      });
      if (current == _epoch && token == _token) _scheduleRefresh(choice, current, retry: true);
      return;
    }
    _logger.info(LogCategory.player, 'urls refreshed, reloading direct', {'at': currentSeconds});
    _choice = refreshed;
    await _reload(current);
  }

  void _onPlayerEvent(PlayerEvent event) {
    if (_disposed) return;
    // Readings from before the player took the new load would move the clock back to the old one.
    if (_awaitingLoad && (event is PositionChanged || event is DurationChanged)) return;
    final accepted = clock.handle(event);
    switch (event) {
      case PositionChanged(:final seconds, :final rate):
        if (rate > 0) _rate = rate;
        final playing = _status == PlayerStatus.playing;
        // A stale reading from before a seek landed would time the seek as done.
        if (accepted) {
          final ms = _seekTimer.ticked(position: seconds, rate: _reportedRate, playing: playing, atMs: _nowMs());
          if (ms != null) _seekResumed(ms, 'playhead');
          _feedEngine(seconds);
          _checkComfort(seconds);
          _checkReached();
          // Outside the event's delivery: the switch's load makes the player report again.
          if (_step case final step? when step.wait != null && seconds >= step.at) {
            scheduleMicrotask(() {
              if (identical(_step, step) && step.wait != null) _waitFor(step);
            });
          }
          // [readyFast]'s step, never picked, is let go once the playhead passes its second (and what it keeps).
          final keep = player.capabilities.handOver ? readiedKeepSeconds : 0;
          if (_step case final step? when !step.armed && seconds > step.at + keep) _dropStep('unused');
        }
        danmaku.update(positionMs: (seconds * 1000).round(), playing: playing);
      case DurationChanged(:final seconds):
        if (seconds > 0 && seconds.isFinite) {
          duration.value = seconds;
          danmaku.durationMs = (seconds * 1000).round();
        }
      case StatusChanged(:final status):
        _statusChanged(status);
        _holdScreen();
      case RateChanged(:final rate):
        if (rate > 0) _rate = rate;
        _checkReached();
      case SizeChanged(:final width, :final height):
        _videoSize = (width: width, height: height);
        _notify();
      case PlayerFailed():
        if (_awaitingLoad || _choice == null || _phase == PlaybackPhase.idle || _phase == PlaybackPhase.failed) return;
        unawaited(_itemFailed(event).catchError((Object error, StackTrace stack) => _fail(error, stack)));
      case PictureInPictureChanged(:final active):
        _pictureInPicture = active;
        _logger.info(LogCategory.player, 'pip', {'active': active});
        if (active) _endRateHold('pip');
        _notify();
        // Out of the event's own delivery, as a dropped queue's held load is.
        if (!active) scheduleMicrotask(_resumeSwitch);
      case PictureInPictureRestore():
        _restores.add(null);
      case BufferedChanged(:final ranges):
        _buffered = ranges;
        _checkComfort(clock.seconds);
      case PlayerLog(:final kind, :final fields):
        _logger.info(LogCategory.player, kind, {for (final MapEntry(:key, :value) in fields.entries) key: ?value});
      // NowPlaying.swift logs both, with more than Dart knows.
      case RemoteCommand():
        _remoteCommands.add(event);
      case AudioInterruption():
        _interruptions.add(event);
      case HandedOver():
        _handedOver(event);
      case QueueDropped(:final id, :final why):
        _queueDropped(id, why);
    }
  }

  void _statusChanged(PlayerStatus status) {
    _status = status;
    final pauseCut = status != PlayerStatus.paused && _pauseSettle != null;
    if (pauseCut) {
      _pauseSettle!.cancel();
      _pauseSettle = null;
    }
    if (status == PlayerStatus.loading) {
      _awaitingLoad = false;
      return;
    }
    if (_awaitingLoad || _choice == null) return;
    final now = _nowMs();
    switch (status) {
      case PlayerStatus.playing:
        _playWhenLoaded = true;
        _itemPlayed = true;
        _switchLoad = false;
        if (_refusedAs != null && !_choseFlac) {
          _refusedAs = null;
          if (!_hiResRefusals.isClosed) _hiResRefusals.add(null);
        }
        if (!_sawFirstFrame) {
          _sawFirstFrame = true;
          final ms = now - _startedAtMs;
          if (_firstFrameTimed) stats.value = stats.value.copyWith(firstFrameMs: ms);
          final choice = _choice;
          _mark(FirstFrame(ms, timed: _firstFrameTimed));
          _logger.info(LogCategory.player, 'first frame', {
            'ms': ms.round(),
            'timed': _firstFrameTimed,
            'mode': modeLabel,
            'quality': choice?.video.id ?? 0,
            'codecs': choice?.video.codecs ?? '',
            'kbps': (choice?.video.bandwidth ?? 0) ~/ 1000,
            'audioKbps': (choice?.audio.bandwidth ?? 0) ~/ 1000,
            'audioKind': _audioKind,
          });
        }
        final seekMs = _seekTimer.playing(atMs: now);
        if (seekMs != null) _seekResumed(seekMs, 'status');
        if (!_autoPipSet && _autoPipWanted && player.capabilities.pictureInPicture) {
          if (_autoPipAllowed()) {
            _autoPipSet = true;
            _quietly(() => player.setAutoPictureInPicture(true), 'auto pip');
          } else if (!_autoPipRefusalLogged) {
            _autoPipRefusalLogged = true;
            _logger.info(LogCategory.player, 'auto pip off by setting');
          }
        }
        _phase = PlaybackPhase.playing;
        _notify();
        _checkReached();
      case PlayerStatus.buffering:
        // A stall read as a pause for an instant: the player still means to play, and a pending switch stays pending.
        if (pauseCut) _playWhenLoaded = _playWhenLoadedBeforePause;
        // Waits before this load first played are startup, not stalls.
        if (_itemPlayed && !_seekTimer.isRunning) {
          final token = _btrToken;
          if (token != null) _engine.reportStall(token);
          _checkStall();
        }
      case PlayerStatus.paused:
        _seekTimer.paused();
        final wanted = _playWhenLoaded;
        // A switch's item counts as not played, so its start waits aren't stalls; a pause before it plays still holds.
        if (_itemPlayed || _switchLoad) _playWhenLoaded = false;
        _settlePause(wanted);
      case PlayerStatus.ended:
        _playWhenLoaded = false;
        _logger.info(LogCategory.player, 'ended', {'mode': modeLabel});
        if (!_endings.isClosed) _endings.add(null);
      case PlayerStatus.idle || PlayerStatus.loading:
        break;
    }
  }

  /// Paused, the playhead won't reach a pending step's or queued switch's second: the held load instead, once the
  /// pause has lasted [pauseSettleMs]. Playing or buffering meanwhile cancels it ([_statusChanged]). [wanted] is what
  /// [_playWhenLoaded] was before the pause.
  void _settlePause(bool wanted) {
    if (_playsOn || _pauseSettle != null) return;
    final stepDue = _step?.ready == true && _step!.armed;
    if (!stepDue && (_queued == null || _queued!.step != null)) return;
    _playWhenLoadedBeforePause = wanted;
    final current = _epoch;
    _pauseSettle = _startTimer(const Duration(milliseconds: pauseSettleMs), () {
      _pauseSettle = null;
      if (_disposed || current != _epoch || _status != PlayerStatus.paused || _playsOn) return;
      if (_step case final step? when step.ready && step.armed) {
        unawaited(_switchStep(step, why: 'paused'));
      } else if (_queued case final queued? when queued.step == null) {
        _cancelQueue('paused');
        scheduleMicrotask(() {
          if (_switchDue && _queued == null) unawaited(_switchItem(held: true));
        });
      }
    });
  }

  void _checkStall() {
    final current = _epoch;
    final stalledAt = _nowMs();
    final at = currentSeconds;
    late final Timer timer;
    timer = _startTimer(const Duration(milliseconds: 750), () {
      _stallChecks.remove(timer);
      // Playing again within the wait is a hiccup, not a 卡顿.
      if (current != _epoch || _disposed || _status != PlayerStatus.buffering) return;
      final fields = <String, Object>{'at': at.round(), 'mode': modeLabel};
      if (_stallFilter.isSeekWait(stalledAt)) {
        _logger.info(LogCategory.player, 'seek wait', fields);
      } else {
        stats.value = stats.value.copyWith(stalls: stats.value.stalls + 1);
        _logger.warn(LogCategory.player, 'stall', fields);
        _mark(Stall(at));
      }
    });
    _stallChecks.add(timer);
  }

  void _seekResumed(double ms, String via) {
    final s = stats.value;
    final lag = StallFilter.isLag(ms);
    stats.value = s.copyWith(
      lastSeekMs: ms,
      worstSeekMs: max(s.worstSeekMs ?? 0, ms),
      stalls: lag ? s.stalls + 1 : s.stalls,
    );
    _logger.info(LogCategory.player, 'seek resumed', {
      'ms': ms.round(),
      'mode': modeLabel,
      'via': via,
      'lag': lag,
      'precise': _seekPrecise,
    });
    _mark(SeekResumed(ms));
  }

  void _mark(PlaybackMark mark) {
    if (!_marks.isClosed) _marks.add(mark);
  }

  /// The token of the source playing through the engine; null in direct mode and while nothing is loaded.
  String? get _btrToken => _source?.mode == PlaybackMode.btr ? _token : null;

  /// A direct source's file is read through the engine too, which holds its reads to a window past this playhead:
  /// AVPlayer would otherwise read a plain file to its end at once.
  String? get _playheadToken => _btrToken ?? (_onFile ? _token : null);

  /// A regular playhead reading: the engine hears it, with the buffer ahead, at most every [engineFeedMs].
  void _feedEngine(double seconds) {
    final token = _playheadToken;
    if (token == null) return;
    final now = _nowMs();
    final last = _lastFeedMs;
    if (last != null && now - last < engineFeedMs) return;
    _lastFeedMs = now;
    _engine.updatePlayhead(token, seconds: seconds, rate: _reportedRate);
    if (token != _btrToken) return;
    final ahead = _bufferedRange(seconds);
    _engine.reportBuffer(
      token,
      aheadSeconds: ahead == null ? 0 : ahead.end - seconds,
      playing: _status == PlayerStatus.playing,
    );
  }

  ({double start, double end})? _bufferedRange(double seconds) =>
      _buffered.where((range) => range.start <= seconds + 0.5 && range.end >= seconds).firstOrNull;

  void _checkComfort(double seconds) {
    if ((_comfortable && !_stepParked) || !_itemPlayed || _status != PlayerStatus.playing) return;
    final range = _bufferedRange(seconds);
    if (range == null) return;
    final end = duration.value;
    final toEnd = end > 0 && range.end >= end - 0.5;
    if (range.end - seconds < comfortableSeconds && !toEnd) return;
    if (_stepParked) {
      _stepParked = false;
      _resumeStep(fromComfort: true);
    }
    if (_comfortable) return;
    _comfortable = true;
    _notify();
    _warmFastIfDue('comfortable');
  }

  /// A seek or a load reaches the engine at once, whatever [engineFeedMs] allows. The rate is the one playback resumes
  /// at; the buffer waits for the next regular reading.
  void _jumpedTo(double seconds) {
    final token = _playheadToken;
    if (token == null) return;
    _lastFeedMs = _nowMs();
    _engine.updatePlayhead(token, seconds: seconds, rate: _rate);
  }

  void _onEngineFatal(FatalReport report) {
    if (_disposed || report.token != _btrToken) return;
    unawaited(
      _ripperFailed(report.message, _epoch).catchError((Object error, StackTrace stack) => _fail(error, stack)),
    );
  }

  void _onEngineStats(EngineSnapshot snapshot) {
    if (_disposed || _token == null || activeMode != PlaybackMode.btr) return;
    // Another page's playback on the shared engine.
    if (snapshot.token case final token? when token != _token) return;
    stats.value = stats.value.copyWith(
      engine: snapshot,
      downloadBps: snapshot.downloadBps,
      transport: snapshot.transport.isEmpty ? null : snapshot.transport,
    );
  }

  /// Direct mode has no engine stats; its download speed is the player's business.
  void _updateModeStats() {
    final s = stats.value;
    final btr = activeMode == PlaybackMode.btr;
    stats.value = OverlayStats(
      mode: activeMode,
      stream: s.stream,
      transport: s.transport,
      firstFrameMs: s.firstFrameMs,
      lastSeekMs: s.lastSeekMs,
      worstSeekMs: s.worstSeekMs,
      stalls: s.stalls,
      downloadBps: btr ? s.downloadBps : 0,
      engine: btr ? s.engine : null,
    );
  }

  /// The player's rate as AVPlayer reports it: zero unless playing or waiting to play.
  double get _reportedRate => _status == PlayerStatus.playing || _status == PlayerStatus.buffering ? _rate : 0;

  void _stopPlayback() {
    _heldPosition = currentSeconds;
    _advance();
    _teardownPlayback();
    _choice = null;
    _choseFlac = false;
    _dash = null;
    _playing = null;
    _phase = PlaybackPhase.idle;
  }

  void _fail(Object error, StackTrace stack) {
    _heldPosition = currentSeconds;
    _advance();
    _teardownPlayback();
    _warmOutcome = null;
    _parallelOutcome = null;
    _choice = null;
    _choseFlac = false;
    _dash = null;
    _playing = null;
    _failWith(error, _logged(error));
  }

  /// A file error's own text carries its path, which names the app's container: the OS's words only.
  static String _logged(Object error) {
    if (error is! FileSystemException) return '$error';
    final os = error.osError?.message ?? '';
    return os.isEmpty ? error.message : os;
  }

  void _failWith(Object error, String detail) {
    _phase = PlaybackPhase.failed;
    _error = userMessage(error);
    _logger.error(LogCategory.player, 'failed', {'error': detail});
    _notify();
  }

  static String userMessage(Object error) => switch (error) {
    BiliError() => error.userMessage,
    PlaybackError() => error.userMessage,
    PlaybackFailure() => error.userMessage,
    IOException() || TimeoutException() => '网络连接失败，请检查网络后重试',
    _ => '播放失败，请稍后重试',
  };

  void _teardownPlayback() {
    _cancelRefresh();
    for (final timer in _stallChecks) {
      timer.cancel();
    }
    _stallChecks.clear();
    _pauseSettle?.cancel();
    _pauseSettle = null;
    _seekTimer.cancel();
    _comfortable = false;
    // The released item can still report a failure; it must not take over the next load.
    _awaitingLoad = true;
    final token = _token;
    _token = null;
    _source = null;
    _fast = null;
    _onFile = false;
    _switchLoad = false;
    if (token != null) _release(token);
    if (!_disposed) _quietly(player.pause, 'pause');
  }

  void _release(String token) => _quietly(() => _engine.release(token), 'release');

  void _cancelRefresh() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  /// A step across the cap, and a queued switch, belong to the playback they began in.
  int _advance() {
    _endRateHold('reload', apply: false);
    _dropStep('reload');
    _stepParked = false;
    _cancelQueue('reload');
    return ++_epoch;
  }

  void _ensureCurrent(int current) {
    if (current != _epoch) throw const _Stale();
  }

  double _nowMs() => _monotonic.nowMs();

  /// One `trace decision` line ([PlaybackTuning.trace]) for [decision], at the controller's clock.
  void _trace(String decision, Map<String, Object> fields) {
    if (!_tuning.trace) return;
    _logger.info(LogCategory.player, 'trace decision', {'ms': _nowMs().round(), 'd': decision, ...fields});
  }

  /// A line that already says a decision joins the trace with the controller's clock, and [extra] if it has any.
  Map<String, Object> _traced(Map<String, Object> fields, [Map<String, Object> extra = const {}]) =>
      _tuning.trace ? {...fields, ...extra, 'ms': _nowMs().round()} : fields;

  /// Seconds as the trace writes them, to the hundredth.
  static double _s(double seconds) => (seconds * 100).round() / 100;

  void _quietly(Future<void> Function() action, String what) {
    unawaited(
      Future.sync(action).catchError((Object error) {
        _logger.warn(LogCategory.player, '$what failed', {'error': '$error'});
      }),
    );
  }

  /// The screen stays on while the player plays or waits for data to play, or a load under way plays once it lands. A
  /// covered page's player pauses, so it lets go by itself; one playing in the small window or the background goes on
  /// holding, which iOS ignores there. Called wherever its inputs change: the phase ([_notify]), the player's status,
  /// [holdAutoplay], the page's asks, [holdsScreen] and dispose.
  void _holdScreen() {
    final wanted =
        !_disposed &&
        _screenHeld &&
        switch (_phase) {
          PlaybackPhase.loading => _playsOn,
          PlaybackPhase.playing => switch (_status) {
            PlayerStatus.playing || PlayerStatus.buffering => true,
            // A reload under the item playing (a switch, fresh URLs) plays once it lands, as an open's load does.
            PlayerStatus.loading => _playsOn,
            PlayerStatus.idle || PlayerStatus.paused || PlayerStatus.ended => false,
          },
          PlaybackPhase.idle || PlaybackPhase.failed => false,
        };
    _keepAwake.hold(this, wanted);
  }

  void _notify() {
    _holdScreen();
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _holdScreen();
    _endRateHold('disposed', apply: false);
    _dropStep('disposed');
    _cancelWarmFast('disposed');
    _cancelQueue('disposed');
    _forgetCancelled();
    _advance();
    _teardownPlayback();
    _dropWarm('closed');
    _detailRetry?.cancel();
    unawaited(_playerEvents.cancel());
    unawaited(_engineStats.cancel());
    unawaited(_engineFatals.cancel());
    if (_nowPlaying != null) _quietly(() => player.setNowPlaying(null), 'now playing');
    _quietly(player.dispose, 'player dispose');
    _quietly(_engine.dispose, 'engine dispose');
    danmaku.dispose();
    stats.dispose();
    duration.dispose();
    unawaited(_marks.close());
    unawaited(_endings.close());
    unawaited(_fastFellBack.close());
    unawaited(_hiResRefusals.close());
    unawaited(_restores.close());
    unawaited(_remoteCommands.close());
    unawaited(_interruptions.close());
    super.dispose();
  }
}

/// The next video loaded ahead ([PlaybackController.warm]) on [engine]: its playurl answer, the tracks chosen from it,
/// where it starts, and the source holding its headers and first segments. A [parallel] one is an open's own, run
/// beside its view call, from [startAt] when the open was given a start.
final class _Warm {
  _Warm({
    required this.bvid,
    required this.page,
    required this.detail,
    required this.quality,
    required this.codec,
    required this.engine,
    this.parallel = false,
    this.startAt,
  });

  final String bvid;
  final VideoPage page;
  final VideoDetail? detail;
  final int quality;
  final VideoCodec codec;
  final PlaybackEngine engine;
  final bool parallel;
  final double? startAt;

  /// Whether its pick took Hi-Res, as the controller had it when its answer landed; null before.
  bool? hiRes;
  bool tookFlac = false;

  /// The 优先播放HDR清晰度 its pick took, read as its answer landed; null before.
  bool? preferHdr;

  /// The ceiling its pick took, under the rate as its answer landed; null before.
  int? ceiling;

  /// The fingerprint cookies' ask, shared with the open's view.
  Future<void>? cookies;
  late final Future<void> done;
  PlayURLInfo? info;
  DateTime? answeredAt;
  TrackChoice? choice;
  double start = 0;
  PreparedSource? source;

  /// [engine]'s [PlaybackEngine.serverGeneration] when [source] was asked for.
  int serverGeneration = 0;

  /// Why it stopped short; null when it got as far as a source.
  String? failure;

  /// The playurl call's own error, for [PlaybackController.warm] to throw.
  Object? error;

  /// Let go: a source still on its way is released as it lands.
  bool dropped = false;

  /// The player took its source.
  bool promoted = false;
}

/// The plain file `PlaybackEngine.prepareFast` makes over [token]'s segments; [uri] once it has answered.
final class _FastFile {
  _FastFile(this.token);

  final String token;
  Uri? uri;

  /// Why the token plays no file for good: the ask's [PlaybackError] kind (`noSidx`: the index can't be made), `engine`
  /// for any other failure of the ask, or `player` when the file failed there.
  String? unavailable;
}

/// A part's streams [PlaybackEngine.warmFast] makes the file's index for.
typedef _FastKey = ({int cid, int video, String codecs, int audio});

/// A [PlaybackEngine.warmFast] out on [engine] for [key].
final class _FastWarm {
  _FastWarm(this.key, this.engine);

  final _FastKey key;
  final PlaybackEngine engine;
}

/// Which way a step crosses the cap ([PlaybackController.fileDecodeMax]): [up] to the stream under it for a rate above
/// [PlaybackController.playlistMaxRate], [down] back to the user's quality.
enum _CapWay { up, down }

/// A switch across the cap readied in the background: [choice] prepared on [engine] to start at [at], its start
/// downloaded and, going up, its file made, before one load or a hand-over switches to it.
final class _CapStep {
  _CapStep({
    required this.way,
    required this.choice,
    required this.dash,
    required this.at,
    required this.retry,
    required this.from,
    required this.engine,
    required this.serverGeneration,
    required this.armed,
    required this.fromComfort,
  });

  final _CapWay way;

  /// False for [PlaybackController.readyFast]'s, which switches only once a pick wants it.
  bool armed;
  final TrackChoice choice;

  /// The answer [choice] was picked from.
  final Dash dash;
  final double at;

  /// 1 for the step run again after the playhead passed the first one's [at].
  final int retry;

  /// Started again by the comfort check after one given up ([PlaybackController._stepParked]): given up in its turn, a
  /// step down waits for a pick or a seek, and a step up switches by the held load.
  final bool fromComfort;

  /// Queued again after the player was not ready for its first queue ([PlaybackController._requeueStep]).
  bool requeued = false;

  /// The quality playing as it began.
  final int from;
  final PlaybackEngine engine;

  /// [engine]'s [PlaybackEngine.serverGeneration] as it began.
  final int serverGeneration;
  PreparedSource? source;
  Uri? fastUri;
  double prepareMs = 0;
  double? fastMs;
  double primedMs = 0;

  /// Which wait failed, `fast` or `primed`; null for the prepare.
  String? failedIn;

  /// When everything was in hand; from then it waits only for the playhead.
  double? readyMs;
  Timer? wait;
  bool dropped = false;

  bool get ready => readyMs != null;
}

final class _RateHold {
  _RateHold(this.rate);

  /// The rate the item playing keeps.
  final double rate;

  /// The step's queue whose hand-over ends the hold.
  _Queued? queued;
  Timer? timer;
}

/// A switch [BiliPlayer.queue] readied behind the item playing, to take over at [at]: the token's other item (`rate`,
/// or `open` when its load came at a rate that already wanted the file), or a [step]'s stream (`step`).
final class _Queued {
  _Queued({
    required this.id,
    required this.epoch,
    required this.kind,
    required this.at,
    required this.toFile,
    required this.source,
    this.step,
  });

  /// The id [BiliPlayer.queue] was given, which [HandedOver] and [QueueDropped] echo.
  final int id;

  /// The playback it was queued in; adopted only within it.
  final int epoch;

  final String kind;
  final double at;

  final bool toFile;
  final PlayerSource source;
  final _CapStep? step;

  /// Why it was cancelled, for the log of an adoption.
  String? cancelledFor;
}

/// Work of an older epoch; dropped without a word.
final class _Stale implements Exception {
  const _Stale();
}

/// Direct mode got a stream whose hev1 label holds a real hev1 entry: choose again without one.
final class _Reroute implements Exception {
  const _Reroute();
}

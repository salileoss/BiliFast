import 'package:bili_core/api.dart'
    show
        Chapter,
        DanmakuMaskInfo,
        Dash,
        QualityOption,
        VideoCard,
        VideoCodec,
        VideoDetail,
        VideoPage,
        VideoShot,
        VideoView;
import 'package:flutter/foundation.dart';

import '../playback/overlay_stats.dart';
import '../player/bili_player.dart';
import '../player/playback_clock.dart';
import '../player_ui/bar_marks.dart';
import '../player_ui/player_notes.dart';
import '../player_ui/player_readout.dart';
import 'queue/play_queue.dart';

enum LoopMode {
  single('单集循环'),
  list('列表循环'),
  off('不循环');

  const LoopMode(this.label);

  final String label;
}

/// A part of this video, or an episode of the 合集 section holding it: what 选集 lists and 自动连播 plays next.
/// A 合集 episode carries its cover, publish time and counts for the 选集 sheet; a part only its duration.
@immutable
final class Episode {
  const Episode({
    required this.bvid,
    required this.cid,
    required this.title,
    required this.current,
    this.cover,
    this.duration,
    this.pubdate,
    this.views,
    this.danmaku,
  });

  final String bvid;
  final int cid;
  final String title;

  /// The one playing.
  final bool current;
  final String? cover;

  /// Seconds.
  final int? duration;

  /// Unix seconds.
  final int? pubdate;
  final int? views;
  final int? danmaku;

  @override
  bool operator ==(Object other) =>
      other is Episode &&
      other.bvid == bvid &&
      other.cid == cid &&
      other.title == title &&
      other.current == current &&
      other.cover == cover &&
      other.duration == duration &&
      other.pubdate == pubdate &&
      other.views == views &&
      other.danmaku == danmaku;

  @override
  int get hashCode => Object.hash(bvid, cid, title, current, cover, duration, pubdate, views, danmaku);
}

/// What an action left for the toast, and whether it worked (a panel stays open after a failure).
@immutable
final class ActionResult {
  const ActionResult(this.message, {required this.ok});

  final String message;
  final bool ok;
}

/// What the player's controls, gestures and panels read and do, for the video page's one video. It notifies on every
/// change that isn't a listenable of its own.
abstract interface class PlayerSession implements Listenable {
  BiliPlayer get player;

  PlaybackClock get clock;

  PlayerReadout get readout;

  /// Seconds; 0 until the player reports it.
  ValueListenable<double> get duration;

  VideoView? get video;

  VideoPage? get part;

  /// The signed view's detail (counts, uploader, 合集 name and description), null until it arrives.
  VideoDetail? get detail;

  /// The full-screen title: the part's name for a video in parts, otherwise the video's.
  String get title;

  bool get isVertical;

  /// [isVertical] for what lays out by it: an in-page open (选集, ⏭, 合集's next, a related video) clears the last
  /// video's shape before the next one's is in, so until then this keeps the last one's, and the controls and 竖屏's
  /// band don't flip to a wide video's and back.
  bool get layoutVertical;

  /// [layoutVertical], or null while the page's first open has no shape yet: what the orientation waits on.
  bool? get shapeVertical;

  /// The video's width and height, rotation applied: the stream's once known, before that the signed view's; null
  /// until either is in.
  ({int width, int height})? get videoShape;

  /// 竖屏 starts the video over at its end, whatever 自动连播 and the loop mode say; the page sets it with the
  /// presentation.
  bool get loopsAtEnd;
  set loopsAtEnd(bool value);

  /// 看点, empty without them.
  List<Chapter> get chapters;

  /// 人像防挡's mask for the part playing, from the same player info as [chapters]; null until it is known, and for a
  /// part without one or an offline page.
  ValueListenable<DanmakuMaskInfo?> get danmakuMask;

  /// For the end screens; empty until loaded.
  List<VideoCard> get related;

  /// A 离线缓存 part playing from the phone on its own page (158): a wide video's row has no 竖屏, ⋮ has no 缓存, and
  /// [episodes] are the other cached videos.
  bool get offline;

  /// The parts when there are several, otherwise the 合集 section holding this video; empty without either.
  List<Episode> get episodes;

  bool get episodesAreParts;

  /// The ask for [detail] and its retries failed; 简介 shows 点击重试.
  bool get detailFailed;

  void retryDetail();

  /// What 分享 hands the share sheet.
  Uri? get shareLink;

  void togglePlay();

  /// Where a bar drag or a sideways drag aims, null when none runs.
  ValueListenable<double?> get scrubbing;

  /// [scrubbing] while there is one, otherwise the playhead.
  double get position;

  void scrub(double seconds);

  /// The finger rests at [seconds] during a drag, so the engine can start loading there.
  void hint(double seconds);

  /// The drag ended without a seek.
  void cancelScrub();

  /// The seek preview's frames for the part playing; null until [wantSeekFrames] has fetched them, or when it failed.
  ValueListenable<VideoShot?> get seekFrames;

  /// Fetches [seekFrames] for the part playing, once per part.
  void wantSeekFrames();

  /// Seeks at the keyframe nearest [seconds], or exactly with [precise], and holds [scrubbing] there until the seek
  /// lands. A chapter row seeks precisely: the keyframe before its start belongs to the chapter before. Completes with
  /// whether the seek landed: false when the duration isn't known yet or the player failed it.
  Future<bool> commitSeek(double seconds, {bool precise = false});

  /// The chosen speed; it stays for the next part.
  double get rate;

  /// The setters below complete with the failure's toast text, or null when it worked.
  Future<String?> setRate(double rate);

  /// Hold to speed up: 2× while on, then back to [rate].
  void speedUp(bool on);

  bool get speedingUp;

  FitMode get fit;

  Future<String?> setFit(FitMode fit);

  bool get mirrored;

  Future<String?> setMirrored(bool on);

  /// 后台听视频, the same setting as 设置's (PlayerPrefs.backgroundListen).
  bool get backgroundListen;

  /// Saves 后台听视频 and applies it to this page's player at once.
  void setBackgroundListen(bool on);

  LoopMode get loop;

  void setLoop(LoopMode mode);

  bool get autoplayNext;

  void setAutoplayNext(bool on);

  /// 定时关闭: how long it was set for, null when off.
  Duration? get sleepTimer;

  /// Counts down to the pause; null when off.
  ValueListenable<Duration?> get sleepRemaining;

  void setSleepTimer(Duration? after);

  /// The page's own danmaku switch: on as it starts, or the saved one under 记忆弹幕开关状态, which also saves each
  /// toggle for the pages to come.
  bool get danmakuOn;

  void setDanmakuOn(bool on);

  /// The 测试 card's 显示统计.
  bool get showStats;

  void setShowStats(bool on);

  ValueListenable<OverlayStats> get stats;

  /// The 测试 card's BTR 加速.
  bool get btr;

  Future<String?> setBtr(bool on);

  List<QualityOption> get qualities;

  /// The playing part's streams; null until its playurl answer arrives. 缓存 estimates sizes from their bitrates.
  Dash? get dash;

  /// The quality asked for.
  int get quality;

  /// The quality playing, which can be lower than [quality] when the video tops out below it; [quality] until a
  /// stream plays.
  int get playingQuality;

  String qualityName(int qn);

  /// Logged in with 大会员: 大会员 qualities play rather than toasting 开通大会员后可观看.
  bool get isVip;

  Future<String?> setQuality(int qn);

  /// 清晰度's 自动: each open takes the best its video offers that the account may play, under 优先播放HDR清晰度.
  Future<String?> setAutoQuality();

  VideoCodec get codec;

  Future<String?> setCodec(VideoCodec codec);

  /// The part's answer carries a Hi-Res 无损 track ([Dash.flac]); false until it arrives and for an offline page.
  bool get hiResOffered;

  /// Hi-Res 无损 is chosen (PlayerPrefs.hiRes), whether or not this part offers it. The part playing follows it
  /// without a note when it changes elsewhere or the account turns out to have 大会员: once the page shows again, or
  /// has slid in over 推荐's card it took over.
  bool get hiResOn;

  /// Saves the choice and, when the part offers it, reopens at the same second on the FLAC track or back on AAC,
  /// saying so in [notes]: on, Hi-Res无损音质开启中，请稍候 then 已开启 once it plays (274); off, one 关闭 note. A FLAC
  /// track the phone refuses, here or on any open, plays on with AAC, the choice kept, and says 开启失败 once AAC plays;
  /// an AAC load failing the same way first shows it was never the FLAC track's, and says nothing.
  /// Completes with a failure's toast text, or null.
  Future<String?> setHiRes(bool on);

  /// The player's notes: at full screen's bottom left (274), centred over the video in the small player, 竖屏 and the
  /// iPad's page player (307).
  PlayerNotes get notes;

  /// 空降助手's segments of the part playing as the seek bar draws them; empty while it is off, its marks are off, or
  /// the part has none.
  ValueListenable<List<BarMark>> get barMarks;

  /// 章节进度条 (273, PlayerPrefs.chapterBar): the chapters' dots on the bar and their strip under the 章节 panel.
  bool get chapterBar;

  void setChapterBar(bool on);

  /// The video played to its end and nothing plays next: the end screen's moment.
  bool get ended;

  /// Another part, quality or reload is being opened; the player still reports the last one's status until it loads.
  bool get opening;

  /// What 自动连播 would play at the end; with a [queue] playing one of its videos, the part after, then the queue's
  /// next.
  Episode? get next;

  Future<void> replay();

  void playEpisode(Episode episode);

  /// The 收藏夹 or 稍后再看 the page plays through; null on a page opened from anywhere else. A queue is a playlist:
  /// while the video playing is one of its own, its end plays the video's next part, else the queue's next, whatever
  /// 自动连播 says (单集循环 replays), and ⏭ ([next]) and the lock screen's ▶▶ go the same way (the end, ⏭ and ▶▶ wait
  /// for the page that holds the next); the lock screen's ◀◀ goes to the part before, else the queue's video before.
  /// 列表循环 goes round (the last to the first, and ◀◀ from the first to the last) only once the whole list is
  /// loaded: while pages are left, or one failed, the last loaded stops there. The queue's last stops on its last
  /// frame with no end screen. Away from the screen without picture in picture the next plays only with 后台听视频 and
  /// 后台连播 on. [episodes] stay the video's own parts or 合集.
  PlayQueue? get queue;

  /// Plays a video of the page's queue (a row of its sheet or of landscape's 选集, 296, 298); the row playing does
  /// nothing.
  void playQueued(QueueItem item);

  /// The queue's next video is on a page not loaded yet: [next] is null, yet ⏭ has somewhere to go.
  bool get nextOnLaterPage;

  /// ⏭ while [nextOnLaterPage]: the queue's next, once its page is in.
  void playNextQueued();

  void playRelated(VideoCard card);

  /// 稍后再看.
  Future<ActionResult> watchLater();

  bool get pictureInPictureSupported;

  Future<String?> startPictureInPicture();

  bool get canCaptureFrame;

  /// The screenshot button: 已保存到相册, or why not.
  Future<ActionResult> captureFrame();

  /// False while another page covers the page (paused) and once its playback has closed: the session stops acting
  /// on the player (end rules, 定时关闭, background pause, fetches) and ignores its events. A playback the small window
  /// keeps after its page left stays active.
  set active(bool value);

  /// The page showing it is at rest: slid in (or back, once the page above has slid off) and turned into the full
  /// screen it opens with. What waited for that ([hiResOn]'s reopen) goes now, else at a bound after it became active.
  void settled();

  /// 推荐's card plays it inline until a page takes it over: on AAC, whatever [hiResOn] says, till then.
  void holdForCard();
}

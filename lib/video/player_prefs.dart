import 'dart:convert';
import 'dart:io';

import 'package:bili_core/api.dart' show SponsorCategory, VideoCodec;
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart' show NodeMode;
import 'package:flutter/foundation.dart';

import '../player/bili_player.dart';
import '../sponsor/sponsor_look.dart';
import 'player_session.dart';

/// 设置's CDN 节点.
enum NodeChoice {
  auto('自动优选'),
  overseas('海外节点'),
  mainland('大陆节点');

  const NodeChoice(this.label);

  final String label;

  NodeMode get mode => switch (this) {
    auto => NodeMode.auto,
    overseas => NodeMode.overseas,
    mainland => NodeMode.mainland,
  };
}

/// 首页自动播放 (179) and 动态视频是否自动播放 (178): when a list's video plays by itself. 免流 can't be told from
/// mobile data, so [wifiOnly] plays on Wi-Fi alone.
enum AutoplayChoice { always, wifiOnly, off }

/// 首页推荐设置's 每次刷新数量: how many of the official feed's pages one refresh shows. The feed has no size field and
/// each page brings about 7 videos once its ads and live rooms are dropped.
enum FeedRefreshSize {
  one(1, '约7条'),
  two(2, '约14条'),
  three(3, '约20条');

  const FeedRefreshSize(this.pages, this.label);

  final int pages;
  final String label;
}

/// The player's and the video page's settings, 推荐's refresh size among them, as a small JSON file in the support
/// folder.
class PlayerPrefs {
  PlayerPrefs._(this._path, Map<String, Object?> values, this._logger) {
    _read(values);
  }

  /// Kept in memory only, for tests and for platforms without a support folder.
  factory PlayerPrefs.memory({Logger? logger}) => PlayerPrefs._(null, const {}, logger ?? Logger.shared);

  /// What the video page's sessions read; the app puts the loaded file here at launch, and until then it holds the
  /// defaults in memory.
  static PlayerPrefs shared = PlayerPrefs.memory();

  /// [path] null keeps the settings in memory. A file that can't be read is set aside as `.bad` and the defaults
  /// apply; a value of the wrong type falls back to its default alone, logged by its key (never its value).
  static Future<PlayerPrefs> load(String? path, {Logger? logger}) async {
    final log = logger ?? Logger.shared;
    if (path == null) return PlayerPrefs._(null, const {}, log);
    final file = File(path);
    if (!await file.exists()) return PlayerPrefs._(path, const {}, log);
    try {
      final json = jsonDecode(await file.readAsString());
      if (json is! Map<String, Object?>) throw const FormatException('not an object');
      // Older versions omitted the overseas default. Keep it until the user chooses Auto.
      return PlayerPrefs._(path, {'node': NodeChoice.overseas.name, ...json}, log);
    } catch (error) {
      log.warn(LogCategory.app, 'player prefs unreadable, using defaults', {'error': _reason(error)});
    }
    try {
      await file.rename('$path.bad');
    } catch (error) {
      log.warn(LogCategory.app, 'player prefs not set aside', {'error': _reason(error)});
    }
    return PlayerPrefs._(path, const {}, log);
  }

  final String? _path;
  final Logger _logger;
  Future<void> _writing = Future.value();
  final _sponsorChanges = _Changes();

  bool _autoplay = true;
  LoopMode _loop = LoopMode.off;
  FitMode _fit = FitMode.fit;
  bool _btr = true;
  NodeChoice _node = NodeChoice.auto;
  bool _showStats = false;
  bool _danmakuOn = true;
  bool _coinAlsoLike = true;
  bool _danmakuStyleHintSeen = false;
  bool _turnTakeover = true;
  int? _quality;
  VideoCodec? _codec;
  bool _cellularAutoplay = true;
  bool _detailAutoplay = true;
  bool _detailFullScreen = false;
  AutoplayChoice _homeAutoplay = AutoplayChoice.always;
  AutoplayChoice _listAutoplay = AutoplayChoice.always;
  bool _bigCardSound = false;
  FeedRefreshSize _feedRefreshSize = FeedRefreshSize.one;
  bool _verticalFullScreen = true;
  bool _autoPip = true;
  bool _backgroundListen = true;
  bool _backgroundNext = true;
  bool _hiRes = false;
  bool _chapterBar = true;
  bool _showViewers = true;
  bool _rememberDanmaku = false;
  bool _preferHdr = true;
  bool _sponsorOn = false;
  bool _sponsorBar = true;
  bool _sponsorReport = true;
  Map<SponsorCategory, SkipMode> _sponsorModes = const {};

  bool get autoplay => _autoplay;
  set autoplay(bool value) => _set(() => _autoplay = value);

  LoopMode get loop => _loop;
  set loop(LoopMode value) => _set(() => _loop = value);

  FitMode get fit => _fit;
  set fit(FitMode value) => _set(() => _fit = value);

  bool get btr => _btr;
  set btr(bool value) => _set(() => _btr = value);

  NodeChoice get node => _node;
  set node(NodeChoice value) => _set(() => _node = value);

  bool get showStats => _showStats;
  set showStats(bool value) => _set(() => _showStats = value);

  bool get danmakuOn => _danmakuOn;
  set danmakuOn(bool value) => _set(() => _danmakuOn = value);

  /// The coin dialog's 同时点赞内容.
  bool get coinAlsoLike => _coinAlsoLike;
  set coinAlsoLike(bool value) => _set(() => _coinAlsoLike = value);

  /// The send bar's A has been pressed once, so its red dot is gone for good.
  bool get danmakuStyleHintSeen => _danmakuStyleHintSeen;
  set danmakuStyleHintSeen(bool value) => _set(() => _danmakuStyleHintSeen = value);

  /// 开发者's 旋转动画: turns drawn by Flutter (自绘) rather than animated by iOS (系统).
  bool get turnTakeover => _turnTakeover;
  set turnTakeover(bool value) => _set(() => _turnTakeover = value);

  /// Null until the user picks one: the controller's own default applies.
  int? get quality => _quality;
  set quality(int? value) => _set(() => _quality = value);

  VideoCodec? get codec => _codec;
  set codec(VideoCodec? value) => _set(() => _codec = value);

  /// 自动播放设置 (172)'s 流量网络下自动播放: off, nothing from the network plays by itself on mobile data, the video
  /// page included; a cached video still follows 详情页直接播放.
  bool get cellularAutoplay => _cellularAutoplay;
  set cellularAutoplay(bool value) => _set(() => _cellularAutoplay = value);

  /// 详情页直接播放: a video page opened plays at once; off, it opens paused.
  bool get detailAutoplay => _detailAutoplay;
  set detailAutoplay(bool value) => _set(() => _detailAutoplay = value);

  /// 详情页直接全屏播放: a video page opened goes straight to full screen.
  bool get detailFullScreen => _detailFullScreen;
  set detailFullScreen(bool value) => _set(() => _detailFullScreen = value);

  /// 推荐's big card.
  AutoplayChoice get homeAutoplay => _homeAutoplay;
  set homeAutoplay(AutoplayChoice value) => _set(() => _homeAutoplay = value);

  /// 动态's video cards and every other list's.
  AutoplayChoice get listAutoplay => _listAutoplay;
  set listAutoplay(AutoplayChoice value) => _set(() => _listAutoplay = value);

  /// 首页推荐设置's 大卡默认声音 (170): the big cards start with sound; read at launch (重启后生效).
  bool get bigCardSound => _bigCardSound;
  set bigCardSound(bool value) => _set(() => _bigCardSound = value);

  /// 首页推荐设置's 每次刷新数量 (170): how many official pages a 推荐 refresh asks for.
  FeedRefreshSize get feedRefreshSize => _feedRefreshSize;
  set feedRefreshSize(FeedRefreshSize value) => _set(() => _feedRefreshSize = value);

  /// 竖屏模式设置 (173)'s 竖屏视频全屏用竖屏模式播放: off, an upright video's full screen is the ordinary landscape one,
  /// pillarboxed, as on the iPad.
  bool get verticalFullScreen => _verticalFullScreen;
  set verticalFullScreen(bool value) => _set(() => _verticalFullScreen = value);

  /// 应用外自动小窗播放 (174): leaving the app while a video plays starts the small window.
  bool get autoPip => _autoPip;
  set autoPip(bool value) => _set(() => _autoPip = value);

  /// 后台听视频 (174, and ⋮'s row): a video keeps playing with the screen locked or the app in the background.
  bool get backgroundListen => _backgroundListen;
  set backgroundListen(bool value) => _set(() => _backgroundListen = value);

  /// With 后台听视频 on, a video that ends in the background opens the next one and plays it (174's
  /// 后台听视频时，自动连播相关视频).
  bool get backgroundNext => _backgroundNext;
  set backgroundNext(bool value) => _set(() => _backgroundNext = value);

  /// Hi-Res 无损 (274): a video offering it plays its FLAC track; kept across videos.
  bool get hiRes => _hiRes;
  set hiRes(bool value) => _set(() => _hiRes = value);

  /// 章节's 章节进度条 (273): the chapters' dots on the bar and their strip along the bottom under the 章节 panel.
  bool get chapterBar => _chapterBar;
  set chapterBar(bool value) => _set(() => _chapterBar = value);

  /// 其它设置 (279)'s 全屏播放面板展示同时在看人数: the faint N人正在看 in full screen's bottom-left corner (284, 285);
  /// the count under the title stays either way.
  bool get showViewers => _showViewers;
  set showViewers(bool value) => _set(() => _showViewers = value);

  /// 弹幕/字幕设置 (282)'s 记忆弹幕开关状态: each video page keeps its own danmaku switch; while this is on, a toggle is
  /// saved to [danmakuOn] and later pages start from it, otherwise they start on.
  bool get rememberDanmaku => _rememberDanmaku;
  set rememberDanmaku(bool value) => _set(() => _rememberDanmaku = value);

  /// 清晰度设置 (283)'s 优先播放HDR清晰度: off, the automatic quality passes over 真彩 HDR (125) and 杜比视界 (126).
  bool get preferHdr => _preferHdr;
  set preferHdr(bool value) => _set(() => _preferHdr = value);

  /// Fires on every change to 空降助手's settings below, so a player under way follows them at once, its page shown
  /// or not.
  Listenable get sponsorChanges => _sponsorChanges;

  /// 空降助手: the community's segments are looked up and acted on; off, no lookup leaves the phone.
  bool get sponsorOn => _sponsorOn;
  set sponsorOn(bool value) => _setSponsor(() => _sponsorOn = value);

  /// 空降助手's 进度条标记片段: the segments' marks on the seek bar.
  bool get sponsorBar => _sponsorBar;
  set sponsorBar(bool value) => _setSponsor(() => _sponsorBar = value);

  /// 空降助手's 上报跳过次数: each skip the player makes is counted on the node, anonymously.
  bool get sponsorReport => _sponsorReport;
  set sponsorReport(bool value) => _setSponsor(() => _sponsorReport = value);

  /// What [category]'s segments do; its [SponsorLook.defaultMode] until chosen.
  SkipMode sponsorMode(SponsorCategory category) => _sponsorModes[category] ?? category.defaultMode;

  void setSponsorMode(SponsorCategory category, SkipMode mode) =>
      _setSponsor(() => _sponsorModes = {..._sponsorModes, category: mode});

  void _setSponsor(void Function() change) {
    _set(change);
    _sponsorChanges.changed();
  }

  void _read(Map<String, Object?> values) {
    void ignored(String key) => _logger.warn(LogCategory.app, 'player prefs value ignored', {'key': key});
    T? pick<T>(String key) {
      final value = values[key];
      if (value is T) return value;
      if (value != null) ignored(key);
      return null;
    }

    E? named<E extends Enum>(String key, List<E> all) {
      final name = pick<String>(key);
      if (name == null) return null;
      final match = all.where((value) => value.name == name).firstOrNull;
      if (match == null) ignored(key);
      return match;
    }

    _autoplay = pick<bool>('autoplay') ?? _autoplay;
    _loop = named('loop', LoopMode.values) ?? _loop;
    _fit = named('fit', FitMode.values) ?? _fit;
    _btr = pick<bool>('btr') ?? _btr;
    _node = named('node', NodeChoice.values) ?? _node;
    _showStats = pick<bool>('showStats') ?? _showStats;
    _danmakuOn = pick<bool>('danmakuOn') ?? _danmakuOn;
    _coinAlsoLike = pick<bool>('coinAlsoLike') ?? _coinAlsoLike;
    _danmakuStyleHintSeen = pick<bool>('danmakuStyleHintSeen') ?? _danmakuStyleHintSeen;
    // An older file holds a turnMethod instead, where every method but 系统 draws the turn; the next write drops it
    // and its turnPicture and turnSpinStart.
    _turnTakeover = pick<bool>('turnTakeover') ?? values['turnMethod'] != 'system';
    // Before 自动 saved a ceiling it saved the qn it landed on, and a saved 125/126 would now count as a hand pick that
    // 优先播放HDR清晰度 can't pass over; read as the ceiling, they still play HDR while that is on.
    _quality = switch (pick<int>('quality')) {
      125 || 126 => 127,
      final quality => quality,
    };
    _codec = named('codec', VideoCodec.values);
    _cellularAutoplay = pick<bool>('cellularAutoplay') ?? _cellularAutoplay;
    _detailAutoplay = pick<bool>('detailAutoplay') ?? _detailAutoplay;
    _detailFullScreen = pick<bool>('detailFullScreen') ?? _detailFullScreen;
    _homeAutoplay = named('homeAutoplay', AutoplayChoice.values) ?? _homeAutoplay;
    _listAutoplay = named('listAutoplay', AutoplayChoice.values) ?? _listAutoplay;
    _bigCardSound = pick<bool>('bigCardSound') ?? _bigCardSound;
    _feedRefreshSize = named('feedRefreshSize', FeedRefreshSize.values) ?? _feedRefreshSize;
    _verticalFullScreen = pick<bool>('verticalFullScreen') ?? _verticalFullScreen;
    _autoPip = pick<bool>('autoPip') ?? _autoPip;
    _backgroundListen = pick<bool>('backgroundListen') ?? _backgroundListen;
    _backgroundNext = pick<bool>('backgroundNext') ?? _backgroundNext;
    _hiRes = pick<bool>('hiRes') ?? _hiRes;
    _chapterBar = pick<bool>('chapterBar') ?? _chapterBar;
    _showViewers = pick<bool>('showViewers') ?? _showViewers;
    _rememberDanmaku = pick<bool>('rememberDanmaku') ?? _rememberDanmaku;
    _preferHdr = pick<bool>('preferHdr') ?? _preferHdr;
    _sponsorOn = pick<bool>('sponsorOn') ?? _sponsorOn;
    _sponsorBar = pick<bool>('sponsorBar') ?? _sponsorBar;
    _sponsorReport = pick<bool>('sponsorReport') ?? _sponsorReport;
    final modes = pick<Map<String, Object?>>('sponsorModes') ?? const {};
    _sponsorModes = {
      for (final MapEntry(:key, :value) in modes.entries)
        if (SponsorCategory.byKey(key) case final category?)
          if (SkipMode.values.where((mode) => mode.name == value).firstOrNull case final mode?)
            if (category.modes.contains(mode)) category: mode,
    };
    if (_sponsorModes.length != modes.length) ignored('sponsorModes');
  }

  Map<String, Object?> toJson() => {
    'autoplay': _autoplay,
    'loop': _loop.name,
    'fit': _fit.name,
    'btr': _btr,
    'node': _node.name,
    'showStats': _showStats,
    'danmakuOn': _danmakuOn,
    'coinAlsoLike': _coinAlsoLike,
    if (_danmakuStyleHintSeen) 'danmakuStyleHintSeen': true,
    if (!_turnTakeover) 'turnTakeover': false,
    'quality': ?_quality,
    'codec': ?_codec?.name,
    if (!_cellularAutoplay) 'cellularAutoplay': false,
    if (!_detailAutoplay) 'detailAutoplay': false,
    if (_detailFullScreen) 'detailFullScreen': true,
    if (_homeAutoplay != AutoplayChoice.always) 'homeAutoplay': _homeAutoplay.name,
    if (_listAutoplay != AutoplayChoice.always) 'listAutoplay': _listAutoplay.name,
    if (_bigCardSound) 'bigCardSound': true,
    if (_feedRefreshSize != FeedRefreshSize.one) 'feedRefreshSize': _feedRefreshSize.name,
    if (!_verticalFullScreen) 'verticalFullScreen': false,
    if (!_autoPip) 'autoPip': false,
    if (!_backgroundListen) 'backgroundListen': false,
    if (!_backgroundNext) 'backgroundNext': false,
    if (_hiRes) 'hiRes': true,
    if (!_chapterBar) 'chapterBar': false,
    if (!_showViewers) 'showViewers': false,
    if (_rememberDanmaku) 'rememberDanmaku': true,
    if (!_preferHdr) 'preferHdr': false,
    if (_sponsorOn) 'sponsorOn': true,
    if (!_sponsorBar) 'sponsorBar': false,
    if (!_sponsorReport) 'sponsorReport': false,
    if (_sponsorModes.isNotEmpty)
      'sponsorModes': {for (final MapEntry(:key, :value) in _sponsorModes.entries) key.key: value.name},
  };

  void _set(void Function() change) {
    change();
    final path = _path;
    if (path == null) return;
    final text = jsonEncode(toJson());
    // One write after another, so an older state never lands last.
    _writing = _writing.then((_) => _write(path, text));
  }

  Future<void> _write(String path, String text) async {
    try {
      await File(path).parent.create(recursive: true);
      final temporary = File('$path.tmp');
      await temporary.writeAsString(text, flush: true);
      await temporary.rename(path);
    } catch (error) {
      _logger.warn(LogCategory.app, 'player prefs not saved', {'error': _reason(error)});
    }
  }

  /// The error without the text that failed: a FormatException's toString quotes it.
  static String _reason(Object error) => switch (error) {
    FormatException(:final message) => message,
    FileSystemException(:final message, :final osError) => osError == null ? message : '$message: $osError',
    _ => '${error.runtimeType}',
  };

  /// Waits for the writes made so far; for tests.
  Future<void> settle() => _writing;
}

final class _Changes extends ChangeNotifier {
  void changed() => notifyListeners();
}

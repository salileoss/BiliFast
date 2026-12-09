import 'dart:async';
import 'dart:math' as math;

import 'package:bili_core/api.dart' show SkipSegment, SponsorAction, SponsorApi;
import 'package:bili_core/devlog.dart';
import 'package:bili_core/logic.dart' show PlayItem;
import 'package:bili_core/shared.dart' show MonotonicClock;
import 'package:flutter/foundation.dart';

import '../player/bili_player.dart';
import '../player/playback_clock.dart';
import '../player_ui/bar_marks.dart';
import '../player_ui/player_notes.dart';
import '../shared/request_failure.dart';
import '../shared/theme.dart' show SponsorTheme;
import '../video/player_prefs.dart';
import 'sponsor_look.dart';

/// 空降助手 on one page's player: it looks up the community's segments of each part as it opens, marks them on the
/// seek bar, and skips, mutes, offers or jumps as each category's [SkipMode] says.
///
/// Each pass through a segment is judged once, as the playhead enters it. Played into from before its start, an auto
/// skip segment is skipped; a seek or a load landing inside it only offers to, except at the part's very beginning,
/// which counts as before every segment. An auto mute segment mutes either way. The playhead is the [PlaybackClock]'s,
/// read on the player's position events (they go on in the background, unlike frames) and on a timer aimed at the next
/// boundary, so a skip lands within a few milliseconds of it at any rate.
final class SponsorSkipper {
  SponsorSkipper({
    required Stream<PlayerEvent> events,
    required this._clock,
    required this._duration,
    required this._scrubbing,
    required this._seek,
    required this._muted,
    required this._setMuted,
    required this._notes,
    required this._prefs,
    required this._api,
    MonotonicClock? monotonic,
    Timer Function(Duration delay, void Function() callback)? startTimer,
    Logger? logger,
  }) : _monotonic = monotonic ?? MonotonicClock.system,
       _startTimer = startTimer ?? Timer.new,
       _logger = logger ?? Logger.shared {
    _on = _prefs.sponsorOn;
    _events = events.listen(_heard);
    _scrubbing.addListener(_schedule);
    _prefs.sponsorChanges.addListener(_prefsChanged);
  }

  /// Playback landing this early in a part started at its beginning: before every segment, and where 精彩时刻's auto
  /// jump goes from.
  static const beginning = 1.0;

  /// Segments this close count as touching, and an auto run skips them in one seek.
  static const touching = 0.05;

  /// A reading this far behind the last one, or this far ahead of where the rate would take it, is a jump: a seek or a
  /// load landed rather than playback moving on.
  static const backSlack = 1.5;
  static const aheadSlack = 1.0;

  /// After 撤销 the run plays through until the playhead passes its end or goes this far before its start.
  static const undoSlack = 1.0;

  /// The boundary timer is armed only this close to a boundary (the next position event re-arms it) and never
  /// shorter than [timerFloor], so a playhead stalled just short of one doesn't spin.
  static const armWithin = 1.0;
  static const timerFloor = Duration(milliseconds: 8);

  final PlaybackClock _clock;
  final ValueListenable<double> _duration;
  final ValueListenable<double?> _scrubbing;

  /// Completes with whether the seek landed.
  final Future<bool> Function(double seconds) _seek;
  final bool Function() _muted;
  final Future<void> Function(bool muted) _setMuted;
  final PlayerNotes _notes;
  final PlayerPrefs _prefs;
  final SponsorApi _api;
  final MonotonicClock _monotonic;
  final Timer Function(Duration delay, void Function() callback) _startTimer;
  final Logger _logger;
  late final StreamSubscription<PlayerEvent> _events;
  final _marks = ValueNotifier<List<BarMark>>(const []);

  PlayItem? _item;
  bool _on = false;

  /// Bumped whenever the part's segments go, so a lookup or a seek's report for them is dropped.
  int _epoch = 0;

  /// The part's stretches once looked up, null before the answer or with none asked for; and its 精彩时刻, if it has
  /// one.
  List<SkipSegment>? _ranges;
  SkipSegment? _point;

  final _passes = <SkipSegment, _Pass>{};

  /// The passes holding the player muted: it is muted as the first comes and given its sound back as the last goes.
  final _muting = <_Pass>{};
  final _noteIds = <int>{};
  final _reported = <String>{};

  /// Segments of this part whose skip or jump didn't land: from then on they are only offered, so a failing seek isn't
  /// tried again at every position event.
  final _unlanded = <SkipSegment>{};
  bool _pointJudged = false;
  int? _pointOffer;

  /// The run 撤销 brought back, played through.
  ({Set<SkipSegment> segments, double from, double to})? _held;

  /// The playhead at the last check, null once a seek began; and when it was read.
  double? _lastSeen;
  double _lastSeenMs = 0;

  /// Where the playhead's uninterrupted run began, as the last seek or load landed it: [_fromStart] when that was the
  /// part's very beginning.
  double _from = _fromStart;
  static const _fromStart = -1.0;

  Timer? _timer;
  bool _scheduled = false;
  bool _disposed = false;

  /// The part's segments as the seek bar draws them; empty while 空降助手 or its marks are off.
  ValueListenable<List<BarMark>> get marks => _marks;

  /// The part the page plays, or null while none is. A new one drops the last one's segments and notes at once and,
  /// with 空降助手 on, is looked up.
  void follow(PlayItem? item) {
    if (_disposed || item == _item) return;
    _drop();
    _item = item;
    _reported.clear();
    _unlanded.clear();
    _pointJudged = false;
    _lastSeen = null;
    if (item != null && _on) unawaited(_lookUp(item));
  }

  void dispose() {
    if (_disposed) return;
    _drop();
    _disposed = true;
    unawaited(_events.cancel());
    _scrubbing.removeListener(_schedule);
    _prefs.sponsorChanges.removeListener(_prefsChanged);
    _marks.dispose();
  }

  /// 设置 changed 空降助手, which the part playing follows at once, wherever its page is: turned on, it is looked up
  /// again; off, everything of it goes; a category no longer acting ends its passes and its offer.
  void _prefsChanged() {
    final on = _prefs.sponsorOn;
    if (on != _on) {
      _on = on;
      _drop();
      _lastSeen = null;
      if (_item case final item? when on) unawaited(_lookUp(item));
      return;
    }
    for (final pass in [..._passes.values]) {
      if (!_acts(pass.segment)) _endPass(pass);
    }
    if (_point case final point? when !_acts(point)) _removeNote(_pointOffer);
    _mark();
    _schedule();
  }

  Future<void> _lookUp(PlayItem item) async {
    final epoch = _epoch;
    try {
      final segments = await _api.segments(item.bvid, item.cid);
      if (_disposed || epoch != _epoch) return;
      _ranges = [
        for (final segment in segments)
          if (segment.action != SponsorAction.poi) segment,
      ];
      _point = segments.where((segment) => segment.action == SponsorAction.poi).firstOrNull;
      _logger.info(LogCategory.player, 'sponsor segments', {
        'count': segments.length,
        if (segments.isNotEmpty) 'categories': {for (final segment in segments) segment.category.key}.join(','),
      });
      _mark();
      _schedule();
    } catch (error) {
      if (_disposed || epoch != _epoch) return;
      _logger.warn(LogCategory.player, 'sponsor lookup failed', failureLogFields(error));
    }
  }

  void _heard(PlayerEvent event) {
    if (event is PositionChanged || event is StatusChanged || event is RateChanged || event is HandedOver) {
      _schedule();
    }
  }

  /// After the event's delivery, so whoever feeds the clock has done so.
  void _schedule() {
    if (_scheduled || _disposed) return;
    _scheduled = true;
    scheduleMicrotask(_check);
  }

  void _check() {
    _scheduled = false;
    _timer?.cancel();
    _timer = null;
    final ranges = _ranges;
    if (_disposed || !_on || _item == null || (ranges != null && ranges.isEmpty && _point == null)) return;
    if (_scrubbing.value != null) {
      _lastSeen = null;
      return;
    }
    final at = _clock.seconds;
    final now = _monotonic.nowMs();
    final last = _lastSeen;
    final reach = (now - _lastSeenMs) / 1000 * math.max(_clock.rate, 1) + aheadSlack;
    if (last == null || at < last - backSlack || at - last > reach) _from = at <= beginning ? _fromStart : at;
    _lastSeen = at;
    _lastSeenMs = now;
    if (_held case final held? when at >= held.to || at < held.from - undoSlack) _held = null;
    for (final pass in [..._passes.values]) {
      if (!_inside(pass.segment, at)) _endPass(pass);
    }
    if (ranges == null || !_clock.running) return;
    if (!_pointJudged && _judgePoint(at)) return;
    _enter(ranges, at);
    _arm(ranges, at);
  }

  /// 精彩时刻, judged once per part at the first check with playback running: before it, auto jumps there from the
  /// part's beginning, otherwise it is offered. True when it jumped.
  bool _judgePoint(double at) {
    _pointJudged = true;
    final point = _point;
    if (point == null || !_acts(point) || at >= point.start) return false;
    final mode = _mode(point);
    final label = point.category.label;
    if (mode == SkipMode.auto && _from == _fromStart && !_unlanded.contains(point)) {
      _logged('sponsor jump', [point], mode);
      final note = _note(
        '已跳到$label',
        action: NoteAction('撤销', () {
          _logged('sponsor undo', [point]);
          _seekTo(at);
        }),
        shownFor: SponsorTheme.skippedShown,
      );
      _seekTo(point.start, reports: [point], note: note);
      return true;
    }
    _pointOffer = _note(
      '跳到$label？',
      action: NoteAction('跳转', () {
        _logged('sponsor jump', [point], SkipMode.manual);
        _seekTo(point.start, reports: [point]);
      }),
      shownFor: SponsorTheme.pointOffered,
    );
    return false;
  }

  void _enter(List<SkipSegment> ranges, double at) {
    final skips = <SkipSegment>[];
    for (final segment in ranges) {
      if (_passes.containsKey(segment) || !_inside(segment, at)) continue;
      final pass = _passes[segment] = _Pass(segment);
      if (!_acts(segment) || (_held?.segments.contains(segment) ?? false)) continue;
      final auto = _mode(segment) == SkipMode.auto;
      switch (segment.action) {
        case SponsorAction.mute when auto:
          _mute(pass);
        case SponsorAction.mute:
          _offerMute(pass);
        case _ when auto && _from < segment.start && !_unlanded.contains(segment):
          skips.add(segment);
        case _:
          _offerSkip(pass);
      }
    }
    if (skips.isNotEmpty) _autoSkip(skips);
  }

  void _autoSkip(List<SkipSegment> crossed) {
    final (chain, to) = _run(crossed);
    final from = chain.map((segment) => segment.start).reduce(math.min);
    _logged('sponsor skip', chain, SkipMode.auto);
    final note = _note(
      '已跳过${_label(chain)}',
      action: NoteAction('撤销', () {
        _held = (segments: chain.toSet(), from: from, to: to);
        _logged('sponsor undo', chain);
        _seekTo(from);
      }),
      shownFor: SponsorTheme.skippedShown,
    );
    _seekTo(to, reports: chain, note: note);
  }

  void _offerSkip(_Pass pass) {
    final segment = pass.segment;
    pass.note = _note(
      '跳过${segment.category.label}？',
      action: NoteAction('跳过', () {
        pass.note = null;
        final (chain, to) = _run([segment]);
        _logged('sponsor skip', chain, SkipMode.manual);
        _seekTo(to, reports: chain);
      }),
      stay: true,
    );
  }

  void _offerMute(_Pass pass) {
    pass.note = _note(
      '静音${pass.segment.category.label}？',
      action: NoteAction('静音', () {
        pass.note = null;
        _mute(pass, mode: SkipMode.manual);
      }),
      stay: true,
    );
  }

  /// Leaves a player muted already (the app's own setting, or the user's) as it is, never to be unmuted here.
  void _mute(_Pass pass, {SkipMode mode = SkipMode.auto}) {
    if (_muting.isEmpty) {
      if (_muted()) return;
      _quietly(() => _setMuted(true), 'mute');
    }
    _muting.add(pass);
    _logged('sponsor mute', [pass.segment], mode);
    pass.note = _note('已静音${pass.segment.category.label}', action: NoteAction('取消', _unmute), stay: true);
  }

  /// 取消: the sound comes back for the rest of the passes that muted it.
  void _unmute() {
    final muting = [..._muting];
    _muting.clear();
    for (final pass in muting) {
      _removeNote(pass.note);
      pass.note = null;
    }
    _logged('sponsor unmute', [for (final pass in muting) pass.segment]);
    _soundBack();
  }

  void _endPass(_Pass pass) {
    _passes.remove(pass.segment);
    _removeNote(pass.note);
    if (_muting.remove(pass) && _muting.isEmpty) _soundBack();
  }

  void _soundBack() => _quietly(() => _setMuted(false), 'unmute');

  /// [first] with every auto skip segment overlapping or touching them on the way, and where the run ends. Segments
  /// the playhead is already in were judged on their own.
  (List<SkipSegment>, double) _run(List<SkipSegment> first) {
    final chain = [...first];
    var to = first.map(_end).reduce(math.max);
    for (var grew = true; grew;) {
      grew = false;
      for (final segment in _ranges ?? const <SkipSegment>[]) {
        if (chain.contains(segment) || _passes.containsKey(segment) || !_skipsByItself(segment)) continue;
        if (segment.start <= to + touching && _end(segment) > to) {
          chain.add(segment);
          to = _end(segment);
          grew = true;
        }
      }
    }
    return (chain, to);
  }

  bool _skipsByItself(SkipSegment segment) =>
      segment.action == SponsorAction.skip &&
      _mode(segment) == SkipMode.auto &&
      !(_held?.segments.contains(segment) ?? false);

  /// Aims a timer at the next start, or the end of a pass under way, once one is within [armWithin]: position events
  /// alone come too far apart to land on it.
  void _arm(List<SkipSegment> ranges, double at) {
    final rate = _clock.rate;
    if (rate <= 0) return;
    var next = double.infinity;
    for (final segment in ranges) {
      if (_acts(segment) && segment.start > at) next = math.min(next, segment.start);
    }
    for (final pass in _passes.values) {
      final end = _end(pass.segment);
      if ((pass.note != null || _muting.contains(pass)) && end > at) next = math.min(next, end);
    }
    final seconds = (next - at) / rate;
    if (seconds > armWithin) return;
    // A microsecond over, so the playhead read back is past the boundary rather than a rounding short of it.
    final delay = Duration(microseconds: (seconds * Duration.microsecondsPerSecond).ceil() + 1);
    _timer = _startTimer(delay < timerFloor ? timerFloor : delay, _check);
  }

  /// The part's segments, notes and mute go; a lookup under way is dropped.
  void _drop() {
    _epoch += 1;
    _timer?.cancel();
    _timer = null;
    _passes.clear();
    for (final id in [..._noteIds]) {
      _removeNote(id);
    }
    if (_muting.isNotEmpty) {
      _muting.clear();
      _soundBack();
    }
    _ranges = null;
    _point = null;
    _pointOffer = null;
    _held = null;
    _mark();
  }

  void _mark() {
    if (_disposed) return;
    final ranges = _ranges;
    final marks = !_on || !_prefs.sponsorBar || ranges == null
        ? const <BarMark>[]
        : [
            for (final segment in [...ranges, ?_point])
              if (_mode(segment) != SkipMode.off) BarMark(segment.start, segment.end, segment.category.color),
          ];
    if (listEquals(marks, _marks.value)) return;
    _marks.value = marks;
  }

  /// Seeks for a skip or a jump, and reports [reports] once it lands. One that doesn't land takes back [note], which
  /// announced it, and offers its segments again where the playhead still is: a segment by its pass, 精彩时刻 by its
  /// offer.
  void _seekTo(double seconds, {List<SkipSegment> reports = const [], int? note}) {
    final epoch = _epoch;
    _lastSeen = null;
    unawaited(
      _seek(seconds).then((landed) {
        if (!landed) _logger.warn(LogCategory.player, 'sponsor seek failed');
        if (_disposed || epoch != _epoch) return;
        if (landed) return _report(reports);
        _removeNote(note);
        _unlanded.addAll(reports);
        for (final segment in reports) {
          if (_passes[segment] case final pass?) _endPass(pass);
        }
        if (_point case final point? when reports.contains(point)) _pointJudged = false;
      }),
    );
  }

  void _report(List<SkipSegment> segments) {
    if (!_prefs.sponsorReport) return;
    for (final segment in segments) {
      if (!_reported.add(segment.uuid)) continue;
      _quietly(() => _api.reportViewed(segment.uuid), 'sponsor report');
    }
  }

  int _note(String text, {required NoteAction action, bool stay = false, Duration? shownFor}) {
    final id = _notes.add(text, action: action, stay: stay, shownFor: shownFor);
    _noteIds.add(id);
    return id;
  }

  void _removeNote(int? id) {
    if (id == null) return;
    _noteIds.remove(id);
    _notes.remove(id);
  }

  SkipMode _mode(SkipSegment segment) => _prefs.sponsorMode(segment.category);

  bool _acts(SkipSegment segment) => switch (_mode(segment)) {
    SkipMode.auto || SkipMode.manual => true,
    SkipMode.mark || SkipMode.off => false,
  };

  /// A segment's end, no further than the part's: one reaching the end lets the video end.
  double _end(SkipSegment segment) {
    final duration = _duration.value;
    return duration > 0 ? math.min(segment.end, duration) : segment.end;
  }

  bool _inside(SkipSegment segment, double at) => at >= segment.start && at < _end(segment);

  static String _label(List<SkipSegment> chain) {
    final categories = {for (final segment in chain) segment.category};
    return categories.length == 1 ? categories.single.label : '多个片段';
  }

  /// [mode] is how it was done: by itself, or pressed.
  void _logged(String what, List<SkipSegment> segments, [SkipMode? mode]) {
    _logger.info(LogCategory.player, what, {
      'category': {for (final segment in segments) segment.category.key}.join(','),
      'mode': ?mode?.name,
      if (segments.length > 1) 'segments': segments.length,
    });
  }

  void _quietly(Future<void> Function() action, String what) {
    unawaited(
      Future.sync(action).catchError((Object error) {
        _logger.warn(LogCategory.player, '$what failed', failureLogFields(error));
      }),
    );
  }
}

/// One pass of the playhead through a segment, from entering it to leaving it.
final class _Pass {
  _Pass(this.segment);

  final SkipSegment segment;
  int? note;
}

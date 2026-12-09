import 'dart:async';
import 'dart:math' as math;

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/logic.dart' show PlayItem;
import 'package:bili_core/shared.dart' show MonotonicClock;
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/player/playback_clock.dart';
import 'package:bilifast/player_ui/bar_marks.dart';
import 'package:bilifast/player_ui/player_notes.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/sponsor/sponsor_look.dart';
import 'package:bilifast/sponsor/sponsor_skipper.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_sponsor_api.dart';

const bv = 'BV1xx411c7mD';

SkipSegment segment(
  String uuid,
  SponsorCategory category,
  double start,
  double end, {
  SponsorAction action = SponsorAction.skip,
  int cid = 1,
}) => SkipSegment(uuid: uuid, cid: cid, category: category, action: action, start: start, end: end);

SkipSegment point(String uuid, double at, {int cid = 1}) =>
    segment(uuid, SponsorCategory.poiHighlight, at, at, action: SponsorAction.poi, cid: cid);

/// A player on fake time: its playhead runs at [rate] while playing and is reported every 100 ms, as the players do;
/// a seek moves it at once and the bar holds the target for the 50 ms the seek takes to land, or with [seekFails] it
/// stays where it is and the seek says it didn't land.
final class Rig {
  Rig(this.async, {Map<String, List<SkipSegment>>? parts, bool on = true, FakeSponsorApi? api})
    : api = api ?? FakeSponsorApi(byPart: parts) {
    time = MonotonicClock(() => async.elapsed.inMicroseconds / 1000);
    clock = PlaybackClock(clock: time);
    prefs.sponsorOn = on;
    skipper = SponsorSkipper(
      events: _events.stream,
      clock: clock,
      duration: duration,
      scrubbing: scrubbing,
      seek: (seconds) async {
        seeks.add(seconds);
        seekedFrom.add(clock.seconds);
        if (seekFails) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          return false;
        }
        await _land(seconds);
        return true;
      },
      muted: () => muted,
      setMuted: (value) async {
        mutes.add(value);
        muted = value;
      },
      notes: notes,
      prefs: prefs,
      api: this.api,
      monotonic: time,
      logger: Logger(session: 'test')..add(logs),
    );
    _reports = Timer.periodic(const Duration(milliseconds: 100), (_) => _report());
  }

  final FakeAsync async;
  final FakeSponsorApi api;
  late final MonotonicClock time;
  late final PlaybackClock clock;
  late final SponsorSkipper skipper;
  late final Timer _reports;
  final prefs = PlayerPrefs.memory();
  final duration = ValueNotifier<double>(300);
  final scrubbing = ValueNotifier<double?>(null);
  final notes = PlayerNotes();
  final logs = MemorySink();
  final _events = StreamController<PlayerEvent>.broadcast(sync: true);

  /// Each seek the skipper asked for, and where the playhead was then.
  final seeks = <double>[];
  final seekedFrom = <double>[];
  final mutes = <bool>[];
  bool muted = false;
  bool seekFails = false;
  double rate = 1;

  double _from = 0;
  double _atMs = 0;
  bool _playing = false;

  double get _now => time.nowMs();
  double get playhead => _playing ? math.min(_from + (_now - _atMs) / 1000 * rate, duration.value) : _from;

  ValueListenable<List<BarMark>> get marks => skipper.marks;
  List<String> get shown => [for (final note in notes.shown) note.text];
  List<String> get logged => [for (final event in logs.events) event.msg];

  void _emit(PlayerEvent event) {
    clock.handle(event);
    _events.add(event);
  }

  void _report() {
    if (!_playing) return;
    final at = playhead;
    _emit(PositionChanged(seconds: at, hostMs: _now, rate: rate));
    if (at < duration.value) return;
    _from = at;
    _playing = false;
    _emit(const StatusChanged(PlayerStatus.ended));
  }

  void _moveTo(double seconds) {
    _from = seconds;
    _atMs = _now;
  }

  /// Part [cid] opens at [at] and plays, as the page's open does: the old part let go, the clock cleared, the new part
  /// told, then its item loaded.
  void open(int cid, {double at = 0, bool play = true}) {
    _playing = false;
    skipper.follow(null);
    clock.clear();
    skipper.follow(PlayItem(bvid: bv, cid: cid));
    clock.reset(at);
    _moveTo(at);
    _emit(const StatusChanged(PlayerStatus.loading));
    if (play) this.play();
    async.flushMicrotasks();
  }

  void play() {
    _moveTo(playhead);
    _playing = true;
    _emit(const StatusChanged(PlayerStatus.playing));
    _emit(PositionChanged(seconds: _from, hostMs: _now, rate: rate));
    async.flushMicrotasks();
  }

  void pause() {
    _moveTo(playhead);
    _playing = false;
    _emit(PositionChanged(seconds: _from, hostMs: _now, rate: rate));
    _emit(const StatusChanged(PlayerStatus.paused));
    async.flushMicrotasks();
  }

  void setRate(double value) {
    _moveTo(playhead);
    rate = value;
    _emit(RateChanged(value));
    _emit(PositionChanged(seconds: _from, hostMs: _now, rate: rate));
    async.flushMicrotasks();
  }

  /// A seek from the bar, as the page's commitSeek makes it.
  void userSeek(double seconds) {
    unawaited(_land(seconds));
    async.flushMicrotasks();
  }

  Future<void> _land(double seconds) async {
    scrubbing.value = seconds;
    clock.jump(seconds);
    _moveTo(seconds);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    scrubbing.value = null;
  }

  void run(double seconds) => async.elapse(Duration(microseconds: (seconds * 1e6).round()));

  /// Presses the pink word [label] of the newest note showing it, as the notes view does.
  void press(String label) {
    notes.press(notes.shown.lastWhere((note) => note.action?.label == label).id);
    async.flushMicrotasks();
  }

  /// The lookup of part [cid] a [GatedSponsorApi] holds answers now.
  void answer(int cid, List<SkipSegment> segments) {
    (api as GatedSponsorApi).gates['$bv/$cid']!.complete(segments);
    async.flushMicrotasks();
  }

  void dispose() {
    skipper.dispose();
    _reports.cancel();
    notes.dispose();
  }
}

void main() {
  group('off', () {
    test('makes no lookup and marks and does nothing; turned on in 设置, the part playing is looked up at once', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 5, 10)],
          },
          on: false,
        );
        rig.open(1);
        rig.run(3);
        expect(rig.api.lookups, isEmpty);
        expect(rig.marks.value, isEmpty);
        expect(rig.seeks, isEmpty);
        expect(rig.shown, isEmpty);

        rig.prefs.sponsorOn = true;
        async.flushMicrotasks();
        expect(rig.api.lookups, ['$bv/1']);
        expect(rig.marks.value, [const BarMark(5, 10, SponsorTheme.sponsor)]);
        rig.run(2.2);
        expect(rig.seeks, [10], reason: 'played on into it from where it was turned on');

        rig.prefs.sponsorOn = false;
        expect(rig.marks.value, isEmpty);
        expect(rig.shown, isEmpty);
        rig.dispose();
      });
    });

    test('mid-mute gives the sound back and clears the notes and marks; on again looks up and mutes again', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [
              segment('a', SponsorCategory.jumpscare, 10, 20, action: SponsorAction.mute),
              segment('b', SponsorCategory.sponsor, 30, 40),
            ],
          },
        );
        rig.open(1, at: 9);
        rig.run(1.2);
        expect(rig.mutes, [true]);
        expect(rig.shown, ['已静音惊吓片段']);

        rig.prefs.sponsorOn = false;
        expect(rig.mutes, [true, false]);
        expect(rig.shown, isEmpty);
        expect(rig.marks.value, isEmpty);
        rig.run(1);
        expect(rig.mutes, [true, false]);

        rig.prefs.sponsorOn = true;
        async.flushMicrotasks();
        expect(rig.api.lookups, ['$bv/1', '$bv/1']);
        expect(rig.mutes, [true, false, true]);
        expect(rig.shown, ['已静音惊吓片段']);
        expect(rig.marks.value, hasLength(2));
        rig.dispose();
      });
    });
  });

  test('marks: every segment whose mode isn\'t off, a point for 精彩时刻, none while 进度条标记片段 is off', () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        parts: {
          '$bv/1': [
            segment('a', SponsorCategory.sponsor, 5, 10),
            segment('b', SponsorCategory.selfpromo, 20, 30),
            segment('c', SponsorCategory.filler, 40, 50),
            point('d', 60),
          ],
        },
      );
      rig.prefs.setSponsorMode(SponsorCategory.selfpromo, SkipMode.mark);
      rig.open(1, play: false);
      expect(rig.marks.value, [
        const BarMark(5, 10, SponsorTheme.sponsor),
        const BarMark(20, 30, SponsorTheme.selfpromo),
        const BarMark(60, 60, SponsorTheme.poiHighlight),
      ]);
      expect(rig.marks.value.last.point, isTrue);

      rig.prefs.sponsorBar = false;
      expect(rig.marks.value, isEmpty);

      rig.prefs
        ..sponsorBar = true
        ..setSponsorMode(SponsorCategory.sponsor, SkipMode.off);
      expect(rig.marks.value, [
        const BarMark(20, 30, SponsorTheme.selfpromo),
        const BarMark(60, 60, SponsorTheme.poiHighlight),
      ]);
      rig.dispose();
    });
  });

  group('auto skip', () {
    test('fires at the start, not before, lands on the end, offers 撤销 and reports once per load', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10.03, 20)],
          },
        );
        rig.open(1);
        rig.run(10);
        expect(rig.seeks, isEmpty);
        rig.run(0.1);
        expect(rig.seeks, [20]);
        expect(rig.seekedFrom.single, inInclusiveRange(10.03, 10.04), reason: 'its timer, not the next reading');
        expect(rig.shown, ['已跳过恰饭广告']);
        expect(rig.notes.shown.single.action?.label, '撤销');
        rig.run(0.1);
        expect(rig.api.reported, ['a']);
        expect(rig.logged, containsAll(['sponsor segments', 'sponsor skip']));
        final found = rig.logs.events.firstWhere((event) => event.msg == 'sponsor segments').toJson()['f'];
        expect(found, {'count': 1, 'categories': 'sponsor'});
        final skip = rig.logs.events.firstWhere((event) => event.msg == 'sponsor skip').toJson()['f'];
        expect(skip, {'category': 'sponsor', 'mode': 'auto'});

        rig.run(4);
        expect(rig.shown, isEmpty, reason: 'its note stays SponsorTheme.skippedShown');

        rig.userSeek(5);
        rig.run(5.2);
        expect(rig.seeks, [20, 20], reason: 'another pass is judged again');
        rig.run(1);
        expect(rig.api.reported, ['a'], reason: 'reported once per segment per load');
        rig.dispose();
      });
    });

    test('at 2× its timer is still aimed at the start', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10.05, 20)],
          },
        );
        rig.open(1);
        rig.setRate(2);
        rig.run(5);
        expect(rig.seeks, isEmpty);
        rig.run(0.1);
        expect(rig.seeks, [20]);
        expect(rig.seekedFrom.single, inInclusiveRange(10.05, 10.06));
        rig.dispose();
      });
    });

    test('overlapping and touching segments go in one seek to the run\'s end, each reported; a gap is not bridged', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [
              segment('a', SponsorCategory.sponsor, 10, 20),
              segment('b', SponsorCategory.sponsor, 15, 30),
              segment('c', SponsorCategory.padding, 30, 40),
              segment('d', SponsorCategory.sponsor, 42, 50),
            ],
          },
        );
        rig.open(1);
        rig.run(10.1);
        expect(rig.seeks, [40]);
        expect(rig.shown, ['已跳过多个片段']);
        rig.run(0.1);
        expect(rig.api.reported, ['a', 'b', 'c']);
        rig.run(2);
        expect(rig.seeks, [40, 50], reason: 'two seconds of the video between them play');
        rig.run(0.1);
        expect(rig.api.reported, ['a', 'b', 'c', 'd']);
        rig.dispose();
      });
    });

    test('撤销 seeks back to the start and that pass plays through; the next pass skips again', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
          },
        );
        rig.open(1);
        rig.run(10.1);
        expect(rig.seeks, [20]);
        rig.run(1);
        rig.press('撤销');
        expect(rig.seeks, [20, 10]);
        expect(rig.shown, isEmpty);
        expect(rig.logged, contains('sponsor undo'));
        rig.run(11);
        expect(rig.seeks, [20, 10], reason: 'the undone pass plays through');
        expect(rig.playhead, greaterThan(20));
        expect(rig.api.reported, ['a'], reason: '撤销 itself is no skip');

        rig.userSeek(8);
        rig.run(2.2);
        expect(rig.seeks, [20, 10, 20]);
        rig.dispose();
      });
    });

    test('a seek landing inside offers 跳过 instead, which seeks to the end and reports', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
          },
        );
        rig.open(1);
        rig.run(2);
        rig.userSeek(14);
        rig.run(1);
        expect(rig.seeks, isEmpty);
        expect(rig.shown, ['跳过恰饭广告？']);
        rig.press('跳过');
        expect(rig.seeks, [20]);
        rig.run(0.1);
        expect(rig.shown, isEmpty);
        expect(rig.api.reported, ['a']);
        rig.dispose();
      });
    });

    test('a load resuming inside a segment offers it; a load at a segment starting at 0 skips it', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 3, 20)],
            '$bv/2': [segment('b', SponsorCategory.padding, 0, 2.5)],
          },
        );
        rig.open(1, at: 8);
        rig.run(1);
        expect(rig.seeks, isEmpty);
        expect(rig.shown, ['跳过恰饭广告？']);

        rig.open(2);
        rig.run(0.2);
        expect(rig.seeks, [2.5]);
        expect(rig.shown, ['已跳过前后黑屏']);
        rig.dispose();
      });
    });

    test('a segment reaching past the end seeks to the end, so the video ends', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.outro, 290, 312)],
          },
        );
        rig.prefs.setSponsorMode(SponsorCategory.outro, SkipMode.auto);
        rig.open(1, at: 289);
        rig.run(1.1);
        expect(rig.seeks, [300]);
        rig.dispose();
      });
    });
  });

  test('nothing acts while paused or while the bar is held', () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        parts: {
          '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
        },
      );
      rig.open(1, at: 9.5);
      rig.run(0.3);
      rig.pause();
      rig.run(5);
      expect(rig.seeks, isEmpty);
      rig.play();
      rig.run(0.3);
      expect(rig.seeks, [20], reason: 'played on into it from before its start');

      rig.userSeek(9.8);
      rig.run(0.1);
      rig.scrubbing.value = 9.9;
      rig.run(1);
      expect(rig.seeks, [20], reason: 'the playhead crossed the start under a held finger');
      rig.scrubbing.value = null;
      rig.run(0.2);
      expect(rig.seeks, [20]);
      expect(rig.shown.last, '跳过恰饭广告？');
      rig.dispose();
    });
  });

  test('manual: a staying 跳过 note while inside, gone when the playhead leaves', () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        parts: {
          '$bv/1': [segment('a', SponsorCategory.selfpromo, 10, 12)],
        },
      );
      rig.open(1, at: 9);
      rig.run(0.9);
      expect(rig.shown, isEmpty);
      rig.run(0.2);
      expect(rig.shown, ['跳过自我推广？']);
      expect(rig.notes.shown.single.action?.label, '跳过');
      rig.run(1.7);
      expect(rig.shown, ['跳过自我推广？'], reason: 'it stays past the usual few seconds while inside');
      rig.run(0.25);
      expect(rig.shown, isEmpty);
      expect(rig.seeks, isEmpty);
      expect(rig.api.reported, isEmpty);
      rig.dispose();
    });
  });

  group('mute', () {
    test('mutes while inside with 取消 and restores the sound on leaving', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [
              segment('a', SponsorCategory.jumpscare, 10, 12, action: SponsorAction.mute),
              segment('b', SponsorCategory.jumpscare, 20, 25, action: SponsorAction.mute),
            ],
          },
        );
        rig.open(1, at: 9);
        rig.run(1.05);
        expect(rig.mutes, [true]);
        expect(rig.shown, ['已静音惊吓片段']);
        expect(rig.notes.shown.single.action?.label, '取消');
        rig.run(2);
        expect(rig.mutes, [true, false]);
        expect(rig.shown, isEmpty);
        expect(rig.seeks, isEmpty);

        rig.run(8.1);
        expect(rig.mutes, [true, false, true]);
        rig.press('取消');
        expect(rig.mutes, [true, false, true, false]);
        expect(rig.shown, isEmpty);
        rig.run(6);
        expect(rig.mutes, [true, false, true, false], reason: 'the rest of that pass plays with sound');
        expect(rig.api.reported, isEmpty, reason: 'a mute is no skip');
        expect(rig.logged, containsAll(['sponsor mute', 'sponsor unmute']));
        rig.dispose();
      });
    });

    test('a mute segment of a manual category offers 静音, then mutes for the rest of its pass', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.selfpromo, 10, 14, action: SponsorAction.mute)],
          },
        );
        rig.open(1, at: 9.5);
        rig.run(0.6);
        expect(rig.mutes, isEmpty);
        expect(rig.shown, ['静音自我推广？']);
        rig.press('静音');
        expect(rig.mutes, [true]);
        expect(rig.shown, ['已静音自我推广']);
        rig.run(4);
        expect(rig.mutes, [true, false]);
        expect(rig.shown, isEmpty);
        rig.dispose();
      });
    });

    test('never unmutes a player that was muted before', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.jumpscare, 10, 12, action: SponsorAction.mute)],
          },
        )..muted = true;
        rig.open(1, at: 9);
        rig.run(4);
        expect(rig.mutes, isEmpty);
        expect(rig.muted, isTrue);
        rig.dispose();
      });
    });
  });

  group('精彩时刻', () {
    test('manual offers 跳到精彩时刻？ with 跳转 for 8 s as playback starts before it', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [point('p', 60)],
            '$bv/2': [point('q', 60, cid: 2)],
          },
        );
        rig.open(1);
        rig.run(0.2);
        expect(rig.shown, ['跳到精彩时刻？']);
        expect(rig.notes.shown.single.action?.label, '跳转');
        rig.run(7);
        expect(rig.shown, ['跳到精彩时刻？']);
        rig.run(1);
        expect(rig.shown, isEmpty);

        rig.open(2);
        rig.run(1);
        rig.press('跳转');
        expect(rig.seeks, [60]);
        rig.run(0.1);
        expect(rig.api.reported, ['q']);
        expect(rig.shown, isEmpty);

        rig.open(1, at: 70);
        rig.run(1);
        expect(rig.shown, isEmpty, reason: 'started past it');
        rig.dispose();
      });
    });

    test('auto jumps there from the beginning with 撤销 back; resumed partway, it only offers', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [point('p', 60)],
          },
        );
        rig.prefs.setSponsorMode(SponsorCategory.poiHighlight, SkipMode.auto);
        rig.open(1);
        rig.run(0.2);
        expect(rig.seeks, [60]);
        expect(rig.shown, ['已跳到精彩时刻']);
        rig.run(0.1);
        expect(rig.api.reported, ['p']);
        rig.press('撤销');
        expect(rig.seeks.last, lessThan(1));
        rig.run(2);
        expect(rig.seeks, hasLength(2), reason: 'once per load');

        rig.open(1, at: 30);
        rig.run(0.3);
        expect(rig.seeks, hasLength(2));
        expect(rig.shown.last, '跳到精彩时刻？');
        rig.dispose();
      });
    });
  });

  test('a part change drops the segments, notes and mute at once and looks the new part up', () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        parts: {
          '$bv/1': [
            segment('a', SponsorCategory.selfpromo, 10, 20),
            segment('b', SponsorCategory.jumpscare, 10, 20, action: SponsorAction.mute),
          ],
          '$bv/2': [segment('c', SponsorCategory.sponsor, 30, 40, cid: 2)],
        },
      );
      rig.open(1, at: 12);
      rig.run(0.2);
      expect(rig.shown, hasLength(2));
      expect(rig.mutes, [true]);

      rig.skipper.follow(null);
      expect(rig.shown, isEmpty);
      expect(rig.marks.value, isEmpty);
      expect(rig.mutes, [true, false]);

      rig.open(2, at: 12);
      rig.run(0.2);
      expect(rig.api.lookups, ['$bv/1', '$bv/2']);
      expect(rig.marks.value, [const BarMark(30, 40, SponsorTheme.sponsor)]);
      expect(rig.shown, isEmpty, reason: 'the first part\'s segments are gone');
      rig.dispose();
    });
  });

  test('a lookup that fails is logged and nothing else: no note, no marks, no retry until the next open', () {
    fakeAsync((async) {
      final rig = Rig(async);
      rig.api.failing = true;
      rig.open(1);
      rig.run(3);
      expect(rig.logged, contains('sponsor lookup failed'));
      expect(rig.shown, isEmpty);
      expect(rig.marks.value, isEmpty);
      rig.prefs.setSponsorMode(SponsorCategory.sponsor, SkipMode.manual);
      async.flushMicrotasks();
      expect(rig.api.lookups, ['$bv/1']);
      rig.open(2);
      expect(rig.api.lookups, ['$bv/1', '$bv/2']);
      rig.dispose();
    });
  });

  test('上报跳过次数 off sends nothing', () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        parts: {
          '$bv/1': [segment('a', SponsorCategory.sponsor, 1, 5)],
        },
      );
      rig.prefs.sponsorReport = false;
      rig.open(1);
      rig.run(2);
      expect(rig.seeks, [5]);
      expect(rig.api.reported, isEmpty);
      rig.dispose();
    });
  });

  test('disposing gives the sound back and drops the marks and notes', () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        parts: {
          '$bv/1': [segment('a', SponsorCategory.jumpscare, 10, 20, action: SponsorAction.mute)],
        },
      );
      rig.open(1, at: 12);
      rig.run(0.2);
      expect(rig.mutes, [true]);
      rig.skipper.dispose();
      expect(rig.mutes, [true, false]);
      expect(rig.marks.value, isEmpty);
      expect(rig.shown, isEmpty);
      rig.dispose();
    });
  });

  group('a late lookup', () {
    test('after a resume skips an auto segment the playhead played into from before its start', () {
      fakeAsync((async) {
        final rig = Rig(async, api: GatedSponsorApi());
        rig.open(1, at: 8);
        rig.run(4);
        expect(rig.seeks, isEmpty);
        rig.answer(1, [segment('a', SponsorCategory.sponsor, 10, 20)]);
        expect(rig.seeks, [20]);
        expect(rig.shown, ['已跳过恰饭广告']);
        rig.dispose();
      });
    });

    test('from the part\'s beginning still skips', () {
      fakeAsync((async) {
        final rig = Rig(async, api: GatedSponsorApi());
        rig.open(1);
        rig.run(12);
        rig.answer(1, [segment('a', SponsorCategory.sponsor, 10, 20)]);
        expect(rig.seeks, [20]);
        rig.dispose();
      });
    });

    test('after a seek landing inside only offers', () {
      fakeAsync((async) {
        final rig = Rig(async, api: GatedSponsorApi());
        rig.open(1);
        rig.run(2);
        rig.userSeek(12);
        rig.run(1);
        rig.answer(1, [segment('a', SponsorCategory.sponsor, 10, 20)]);
        expect(rig.seeks, isEmpty);
        expect(rig.shown, ['跳过恰饭广告？']);
        rig.dispose();
      });
    });
  });

  test('a seek or a load landing exactly on a start only offers', () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        parts: {
          '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
          '$bv/2': [segment('b', SponsorCategory.sponsor, 10, 20, cid: 2)],
        },
      );
      rig.open(1);
      rig.run(2);
      rig.userSeek(10);
      rig.run(0.2);
      expect(rig.seeks, isEmpty);
      expect(rig.shown, ['跳过恰饭广告？']);

      rig.open(2, at: 10);
      rig.run(0.2);
      expect(rig.seeks, isEmpty);
      expect(rig.shown, ['跳过恰饭广告？']);
      rig.dispose();
    });
  });

  test('a seek across a segment does nothing', () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        parts: {
          '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
        },
      );
      rig.open(1);
      rig.run(2);
      rig.userSeek(25);
      rig.run(1);
      expect(rig.seeks, isEmpty);
      expect(rig.shown, isEmpty);
      expect(rig.api.reported, isEmpty);
      rig.dispose();
    });
  });

  group('runs', () {
    test('a segment within 0.05 s of the run joins it; one 0.06 s off is skipped on its own', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [
              segment('a', SponsorCategory.sponsor, 10, 20),
              segment('b', SponsorCategory.sponsor, 20.04, 30),
              segment('c', SponsorCategory.sponsor, 30.06, 40),
            ],
          },
        );
        rig.open(1);
        rig.run(10.03);
        expect(rig.seeks, [30], reason: 'b joined a\'s run');
        rig.run(0.2);
        expect(rig.seeks, [30, 40], reason: 'c is played into from where the run landed');
        rig.run(0.1);
        expect(rig.api.reported, ['a', 'b', 'c']);
        rig.dispose();
      });
    });

    test('a manual segment touching an auto run is offered on landing, and its 跳过 takes the auto run after it', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [
              segment('a', SponsorCategory.sponsor, 10, 20),
              segment('b', SponsorCategory.selfpromo, 20, 30),
              segment('c', SponsorCategory.padding, 30, 40),
            ],
          },
        );
        rig.open(1);
        rig.run(10.1);
        expect(rig.seeks, [20]);
        expect(rig.shown, ['已跳过恰饭广告', '跳过自我推广？']);
        rig.press('跳过');
        expect(rig.seeks, [20, 40]);
        rig.run(0.1);
        expect(rig.api.reported, ['a', 'b', 'c']);
        rig.dispose();
      });
    });
  });

  test('after 撤销 a seek back less than a second before the run plays it through; one further back skips it', () {
    fakeAsync((async) {
      final rig = Rig(
        async,
        parts: {
          '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
        },
      );
      rig.open(1);
      rig.run(10.1);
      rig.press('撤销');
      expect(rig.seeks, [20, 10]);
      rig.run(1);
      rig.userSeek(9.2);
      rig.run(1.5);
      expect(rig.seeks, [20, 10], reason: 'still the run 撤销 brought back');
      rig.userSeek(8.5);
      rig.run(2);
      expect(rig.seeks, [20, 10, 20]);
      rig.dispose();
    });
  });

  group('a mute held', () {
    test('a segment reaching past the end keeps the player muted until the video ends', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.jumpscare, 295, 310, action: SponsorAction.mute)],
          },
        );
        rig.open(1, at: 294);
        rig.run(1.1);
        expect(rig.mutes, [true]);
        rig.run(4.8);
        expect(rig.mutes, [true]);
        expect(rig.shown, ['已静音惊吓片段']);
        rig.run(0.3);
        expect(rig.mutes, [true, false]);
        expect(rig.shown, isEmpty);
        rig.dispose();
      });
    });

    test('overlapping segments hold the mute until the last one ends', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [
              segment('a', SponsorCategory.jumpscare, 10, 15, action: SponsorAction.mute),
              segment('b', SponsorCategory.jumpscare, 12, 20, action: SponsorAction.mute),
            ],
          },
        );
        rig.open(1, at: 9);
        rig.run(1.1);
        expect(rig.mutes, [true]);
        rig.run(2);
        expect(rig.mutes, [true]);
        expect(rig.shown, ['已静音惊吓片段', '已静音惊吓片段']);
        rig.run(3);
        expect(rig.mutes, [true], reason: 'the second still holds it');
        expect(rig.shown, ['已静音惊吓片段']);
        rig.run(5);
        expect(rig.mutes, [true, false]);
        expect(rig.shown, isEmpty);
        rig.dispose();
      });
    });
  });

  group('a mode changed in 设置', () {
    test('to 仅标记 or 关闭 ends its pass under way: the sound back, the offer gone and its 跳过 dead', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [
              segment('a', SponsorCategory.jumpscare, 10, 20, action: SponsorAction.mute),
              segment('b', SponsorCategory.selfpromo, 10, 20),
            ],
          },
        );
        rig.open(1, at: 9.5);
        rig.run(0.6);
        expect(rig.mutes, [true]);
        expect(rig.shown, ['已静音惊吓片段', '跳过自我推广？']);
        final offer = rig.notes.shown.last.id;

        rig.prefs.setSponsorMode(SponsorCategory.jumpscare, SkipMode.mark);
        expect(rig.mutes, [true, false]);
        expect(rig.shown, ['跳过自我推广？']);
        rig.prefs.setSponsorMode(SponsorCategory.selfpromo, SkipMode.off);
        expect(rig.shown, isEmpty);
        rig.notes.press(offer);
        rig.run(1);
        expect(rig.seeks, isEmpty);
        expect(rig.api.reported, isEmpty);
        expect(rig.mutes, [true, false], reason: 'the rest of the pass plays as it is');
        expect(rig.shown, isEmpty);
        expect(rig.marks.value, [const BarMark(10, 20, SponsorTheme.jumpscare)]);
        rig.dispose();
      });
    });

    test('before its segment is followed: auto turned manual offers, turned off unmarks it and does nothing', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20), segment('b', SponsorCategory.padding, 30, 40)],
          },
        );
        rig.open(1);
        rig.run(5);
        rig.prefs
          ..setSponsorMode(SponsorCategory.sponsor, SkipMode.manual)
          ..setSponsorMode(SponsorCategory.padding, SkipMode.off);
        expect(rig.marks.value, [const BarMark(10, 20, SponsorTheme.sponsor)]);
        rig.run(5.2);
        expect(rig.seeks, isEmpty);
        expect(rig.shown, ['跳过恰饭广告？']);
        rig.run(20);
        expect(rig.seeks, isEmpty);
        expect(rig.shown, isEmpty);
        rig.dispose();
      });
    });

    test('精彩时刻 turned off takes its offer away', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [point('p', 60)],
          },
        );
        rig.open(1);
        rig.run(0.2);
        expect(rig.shown, ['跳到精彩时刻？']);
        rig.prefs.setSponsorMode(SponsorCategory.poiHighlight, SkipMode.off);
        expect(rig.shown, isEmpty);
        expect(rig.marks.value, isEmpty);
        rig.dispose();
      });
    });
  });

  group('精彩时刻 once per load', () {
    test('manual: offered on open, not again after a seek back, again on a reload', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [point('p', 60)],
          },
        );
        rig.open(1);
        rig.run(0.2);
        expect(rig.shown, ['跳到精彩时刻？']);
        rig.run(9);
        expect(rig.shown, isEmpty);
        rig.userSeek(0);
        rig.run(1);
        expect(rig.shown, isEmpty);
        rig.open(1);
        rig.run(0.2);
        expect(rig.shown, ['跳到精彩时刻？']);
        rig.dispose();
      });
    });

    test('auto, opened paused, jumps once it plays', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [point('p', 60)],
          },
        );
        rig.prefs.setSponsorMode(SponsorCategory.poiHighlight, SkipMode.auto);
        rig.open(1, play: false);
        rig.run(2);
        expect(rig.seeks, isEmpty);
        rig.play();
        rig.run(0.2);
        expect(rig.seeks, [60]);
        expect(rig.shown, ['已跳到精彩时刻']);
        rig.dispose();
      });
    });
  });

  group('what lands after the part has gone', () {
    test('an answer for the old part is dropped', () {
      fakeAsync((async) {
        final rig = Rig(async, api: GatedSponsorApi());
        rig.open(1);
        rig.open(2);
        rig.answer(1, [segment('a', SponsorCategory.sponsor, 1, 5)]);
        expect(rig.marks.value, isEmpty);
        expect(rig.logged, isNot(contains('sponsor segments')));
        rig.run(6);
        expect(rig.seeks, isEmpty);
        rig.answer(2, [segment('b', SponsorCategory.sponsor, 10, 20, cid: 2)]);
        expect(rig.marks.value, [const BarMark(10, 20, SponsorTheme.sponsor)]);
        rig.dispose();
      });
    });

    test('an answer after dispose sets nothing', () {
      fakeAsync((async) {
        final rig = Rig(async, api: GatedSponsorApi());
        rig.open(1);
        rig.skipper.dispose();
        rig.answer(1, [segment('a', SponsorCategory.sponsor, 1, 5)]);
        expect(rig.logged, isNot(contains('sponsor segments')));
        expect(rig.marks.value, isEmpty);
        rig.dispose();
      });
    });

    test('a skip whose seek lands after a part change is not reported', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
          },
        );
        rig.open(1);
        rig.run(10.01);
        expect(rig.seeks, [20]);
        rig.open(2);
        rig.run(0.1);
        expect(rig.api.reported, isEmpty);
        rig.dispose();
      });
    });

    test('a skip whose seek lands after dispose is not reported', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
          },
        );
        rig.open(1);
        rig.run(10.01);
        expect(rig.seeks, [20]);
        rig.skipper.dispose();
        rig.run(0.1);
        expect(rig.api.reported, isEmpty);
        rig.dispose();
      });
    });
  });

  group('reports', () {
    test('a seek that didn\'t land reports nothing and is logged', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
          },
        )..seekFails = true;
        rig.open(1);
        rig.run(10.2);
        expect(rig.seeks, [20]);
        expect(rig.api.reported, isEmpty);
        expect(rig.logged, contains('sponsor seek failed'));
        rig.dispose();
      });
    });

    test('a skip at the beginning whose seek fails is tried once, then offered', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 0, 20)],
          },
        )..seekFails = true;
        rig.open(1);
        rig.run(1.5);
        expect(rig.seeks, [20]);
        expect(rig.shown, ['跳过恰饭广告？']);
        rig.dispose();
      });
    });

    test('an auto jump to 精彩时刻 whose seek fails takes its note back and offers the jump', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [point('p', 60)],
          },
        )..seekFails = true;
        rig.prefs.setSponsorMode(SponsorCategory.poiHighlight, SkipMode.auto);
        rig.open(1);
        rig.run(0.03);
        expect(rig.shown, ['已跳到精彩时刻']);
        rig.run(0.3);
        expect(rig.seeks, [60]);
        expect(rig.shown, ['跳到精彩时刻？']);
        expect(rig.api.reported, isEmpty);
        rig.dispose();
      });
    });

    test('a 跳转 whose seek fails offers the jump again', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [point('p', 60)],
          },
        )..seekFails = true;
        rig.open(1);
        rig.run(0.2);
        rig.press('跳转');
        expect(rig.shown, isEmpty);
        rig.run(0.3);
        expect(rig.seeks, [60]);
        expect(rig.shown, ['跳到精彩时刻？']);
        rig.dispose();
      });
    });

    test('a skip whose seek fails takes its note back and offers the segment instead', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
          },
        )..seekFails = true;
        rig.open(1);
        rig.run(10.03);
        expect(rig.seeks, [20]);
        expect(rig.shown, ['已跳过恰饭广告']);
        rig.run(0.3);
        expect(rig.shown, ['跳过恰饭广告？']);
        expect(rig.seeks, [20]);
        rig.dispose();
      });
    });

    test('the same part loaded again reports again', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 1, 5)],
          },
        );
        rig.open(1);
        rig.run(1.2);
        expect(rig.api.reported, ['a']);
        rig.open(1);
        rig.run(1.2);
        expect(rig.seeks, [5, 5]);
        expect(rig.api.reported, ['a', 'a']);
        rig.dispose();
      });
    });

    test('上报跳过次数 turned off before the seek lands sends nothing', () {
      fakeAsync((async) {
        final rig = Rig(
          async,
          parts: {
            '$bv/1': [segment('a', SponsorCategory.sponsor, 10, 20)],
          },
        );
        rig.open(1);
        rig.run(10.01);
        expect(rig.seeks, [20]);
        rig.prefs.sponsorReport = false;
        rig.run(0.1);
        expect(rig.api.reported, isEmpty);
        rig.dispose();
      });
    });
  });
}

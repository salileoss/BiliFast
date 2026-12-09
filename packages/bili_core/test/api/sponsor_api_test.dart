import 'dart:async';
import 'dart:convert';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/shared.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' show RequestAbortedException;
import 'package:test/test.dart';

import 'fake_http.dart';

const _main = 'bsb.prts.cc';
const _mirror = 'bsb.mugendaimewtype.com';
const _minute = 60 * 1000.0;

// Both hash to the prefix 50fa.
const _bv = 'BV1eier6bEbQ';
const _samePrefixBv = 'BV1GJ411DVjh';

/// BVs whose prefixes differ from each other's and from [_bv]'s, so no lookup is answered from the cache.
const _others = ['BV1xx411c7mD', 'BV1GJ411x7h7', 'BV1Q541167Qg', 'BV1uv411q7Mv', 'BV1fK4y1t7hj', 'BV1zs411S7sz'];

String _prefix(String bvid) => sha256.convert(utf8.encode(bvid)).toString().substring(0, 4);

String _path(String bvid) => '/api/skipSegments/${_prefix(bvid)}';

Map<String, Object?> _segment({
  Object? cid = '111',
  Object? category = 'sponsor',
  Object? action = 'skip',
  Object? span = const [10, 20.5],
  Object? uuid = 'uuid-a',
}) => {
  'cid': cid,
  'category': category,
  'actionType': action,
  'segment': span,
  'UUID': uuid,
  'videoDuration': 300.5,
  'locked': 0,
  'votes': 1,
  'description': '',
};

String _body(Map<String, List<Object?>> videos) => jsonEncode([
  for (final MapEntry(:key, :value) in videos.entries) {'videoID': key, 'segments': value},
]);

final class _Events implements LogSink {
  final List<LogEvent> events = [];

  @override
  void receive(LogEvent event) => events.add(event);

  List<LogEvent> at(LogLevel level) => events.where((event) => event.level == level).toList();

  String get text => events.map((event) => event.encode()).join('\n');
}

/// Holds every answer until [open] completes.
final class _Gated implements HTTPTransport {
  _Gated(this._inner);

  final HTTPTransport _inner;
  final open = Completer<void>();

  @override
  Future<HTTPResponse> send(HTTPRequest request) async {
    final response = _inner.send(request);
    await open.future;
    return response;
  }
}

/// Never answers [host] until the request's abort fires, then throws as the real transport does, like a node that
/// trickles its answer a byte at a time. Every other host is answered by [FakeHTTP].
final class _Stalling implements HTTPTransport {
  _Stalling(this._inner, this.host);

  final FakeHTTP _inner;
  final String host;

  @override
  Future<HTTPResponse> send(HTTPRequest request) async {
    if (request.url.host != host) return _inner.send(request);
    _inner.requests.add(request);
    await (request.abort ?? Completer<void>().future);
    throw RequestAbortedException(request.url);
  }
}

/// A timer the test fires by hand.
final class _HeldTimer implements Timer {
  _HeldTimer(this.duration, this._callback);

  final Duration duration;
  final void Function() _callback;
  var _active = true;

  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// Runs [body] with every timer of a second or longer it starts held in [timers] until the test fires it.
R _holdingTimers<R>(List<_HeldTimer> timers, R Function() body) => runZoned(
  body,
  zoneSpecification: ZoneSpecification(
    createTimer: (self, parent, zone, duration, callback) {
      if (duration < const Duration(seconds: 1)) return parent.createTimer(zone, duration, callback);
      final timer = _HeldTimer(duration, callback);
      timers.add(timer);
      return timer;
    },
  ),
);

void main() {
  late FakeHTTP http;
  late ManualClock clock;
  late _Events events;
  late ClientSponsorApi api;

  setUp(() {
    http = FakeHTTP();
    clock = ManualClock();
    events = _Events();
    api = ClientSponsorApi(
      http,
      clock: clock.clock,
      logger: Logger(session: 'test')..add(events),
    );
  });

  List<String> hosts() => [for (final request in http.requests) request.url.host];

  test('the test BVs share or keep apart their prefixes as the tests assume', () {
    expect(_prefix(_bv), '50fa');
    expect(_prefix(_samePrefixBv), _prefix(_bv));
    expect({
      for (final bvid in [_bv, ..._others]) _prefix(bvid),
    }, hasLength(_others.length + 1));
  });

  group('segments', () {
    test('asks the main node by the first four hex digits of the BV\'s SHA-256, with no headers', () async {
      http.routes[_path(_bv)] = (200, '[]');

      await api.segments(_bv, 111);

      final request = http.requests.single;
      expect(request.method, 'GET');
      expect(request.url.scheme, 'https');
      expect(request.url.host, _main);
      expect(request.url.path, '/api/skipSegments/${sha256.convert(utf8.encode(_bv)).toString().substring(0, 4)}');
      expect(request.headers, isEmpty);
      expect(request.body, isNull);
      expect(request.timeout, const Duration(seconds: 6));
    });

    test('sends no query, so a node that turned a category off still answers the rest', () async {
      http.routes[_path(_bv)] = (200, '[]');

      await api.segments(_bv, 111);

      final url = http.requests.single.url;
      expect(url.hasQuery, isFalse);
      expect(url.toString(), 'https://$_main${_path(_bv)}');
    });

    test('keeps the asked video\'s segments of the asked part, cid given as text or number, in start order', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _samePrefixBv: [_segment(uuid: 'other-video')],
          _bv: [
            _segment(uuid: 'late', span: [100, 110]),
            _segment(uuid: 'other-part', cid: '222'),
            _segment(uuid: 'number-cid', cid: 111, category: 'intro', span: [0, 8.133]),
            _segment(uuid: 'text-cid', category: 'outro', span: [8.133, 20.566]),
          ],
        }),
      );

      final segments = await api.segments(_bv, 111);

      expect([for (final segment in segments) segment.uuid], ['number-cid', 'text-cid', 'late']);
      expect(
        segments[1],
        const SkipSegment(
          uuid: 'text-cid',
          cid: 111,
          category: SponsorCategory.outro,
          action: SponsorAction.skip,
          start: 8.133,
          end: 20.566,
        ),
      );
      expect(segments.first.category, SponsorCategory.intro);
    });

    test('reads the mute action and every category key the server names', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [
            for (final (index, category) in SponsorCategory.values.indexed)
              if (category != SponsorCategory.poiHighlight)
                _segment(uuid: category.key, category: category.key, action: 'mute', span: [index, index + 0.5]),
          ],
        }),
      );

      final segments = await api.segments(_bv, 111);

      expect(
        [for (final segment in segments) segment.category],
        [
          for (final category in SponsorCategory.values)
            if (category != SponsorCategory.poiHighlight) category,
        ],
      );
      expect(segments.every((segment) => segment.action == SponsorAction.mute), isTrue);
    });

    test('drops whole-video labels, unknown categories and actions, and malformed segments', () async {
      http.routes[_path(_bv)] = (
        200,
        jsonEncode([
          'not an entry',
          {'videoID': _bv},
          {'segments': <Object?>[]},
          {
            'videoID': _bv,
            'segments': [
              _segment(uuid: 'kept'),
              _segment(uuid: 'full', action: 'full', span: [0, 0]),
              _segment(uuid: 'whole-video', category: 'exclusive_access', action: 'full', span: [0, 0]),
              _segment(uuid: 'aigc', category: 'aigc_voiceover', action: 'full', span: [0, 0]),
              _segment(uuid: 'new-category', category: 'chapter'),
              _segment(uuid: 'new-action', action: 'chapter'),
              _segment(uuid: 'no-category', category: null),
              _segment(uuid: 'bad-cid', cid: 'abc'),
              _segment(uuid: 'no-cid', cid: null),
              _segment(uuid: ''),
              _segment(uuid: null),
              _segment(uuid: 'negative', span: [-1, 5]),
              _segment(uuid: 'backwards', span: [20, 10]),
              _segment(uuid: 'text-times', span: ['10', '20']),
              _segment(uuid: 'one-time', span: [10]),
              _segment(uuid: 'no-span', span: null),
              'not a segment',
            ],
          },
        ]),
      );

      final segments = await api.segments(_bv, 111);

      expect([for (final segment in segments) segment.uuid], ['kept']);
    });

    test('keeps a zero-length segment', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [
            _segment(uuid: 'empty', span: [5, 5]),
            _segment(uuid: 'after', span: [6, 9]),
          ],
        }),
      );

      final segments = await api.segments(_bv, 111);

      expect(
        [for (final segment in segments) (segment.uuid, segment.start, segment.end)],
        [('empty', 5.0, 5.0), ('after', 6.0, 9.0)],
      );
    });

    test('puts the shorter first of segments that start together', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [
            _segment(uuid: 'long', span: [10, 30]),
            _segment(uuid: 'short', span: [10, 15]),
            _segment(uuid: 'first', span: [2, 40]),
          ],
        }),
      );

      final segments = await api.segments(_bv, 111);

      expect([for (final segment in segments) segment.uuid], ['first', 'short', 'long']);
    });

    test('makes a poi a point at its start', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [
            _segment(uuid: 'highlight', category: 'poi_highlight', action: 'poi', span: [30, 35]),
          ],
        }),
      );

      final segment = (await api.segments(_bv, 111)).single;

      expect(segment.action, SponsorAction.poi);
      expect(segment.category, SponsorCategory.poiHighlight);
      expect((segment.start, segment.end), (30.0, 30.0));
    });

    test('an empty array means no segments, from the main node alone', () async {
      http.routes[_path(_bv)] = (200, '[]');

      expect(await api.segments(_bv, 111), isEmpty);
      expect(hosts(), [_main]);
    });

    test('a 404 means no segments, from the main node alone', () async {
      http.routes[_path(_bv)] = (404, 'Not Found');

      expect(await api.segments(_bv, 111), isEmpty);
      expect(hosts(), [_main]);
      expect(events.at(LogLevel.warn), isEmpty);
    });

    test('a 5xx moves to the mirror', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [_segment()],
        }),
      );
      http.answer = (request) => request.url.host == _main ? (502, 'Bad Gateway') : null;

      final segments = await api.segments(_bv, 111);

      expect(segments.single.uuid, 'uuid-a');
      expect(hosts(), [_main, _mirror]);
      expect(http.requests.last.url.path, _path(_bv));
      expect(http.query(http.requests.last), http.query(http.requests.first));
    });

    test('a timeout moves to the mirror', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [_segment()],
        }),
      );
      http.answer = (request) => request.url.host == _main ? throw TimeoutException('slow') : null;

      final segments = await api.segments(_bv, 111);

      expect(segments.single.uuid, 'uuid-a');
      expect(hosts(), [_main, _mirror]);
      expect(http.requests.last.timeout, const Duration(seconds: 6));
      expect(events.at(LogLevel.warn).single.f['error'], const LogString('timeout'));
    });

    test('cancels a node still answering 10 s in, however it trickles, and moves to the mirror', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [_segment()],
        }),
      );
      final stalled = ClientSponsorApi(
        _Stalling(http, _main),
        clock: clock.clock,
        logger: Logger(session: 'test')..add(events),
      );
      final timers = <_HeldTimer>[];

      final lookup = _holdingTimers(timers, () => stalled.segments(_bv, 111));
      await pumpEventQueue();
      expect(hosts(), [_main]);
      expect(timers.single.duration, const Duration(seconds: 10));
      expect(http.requests.single.abort, isNotNull);

      timers.single.fire();

      expect((await lookup).single.uuid, 'uuid-a');
      expect(hosts(), [_main, _mirror]);
      expect(timers.last.duration, const Duration(seconds: 10));
      expect(timers.last.isActive, isFalse, reason: 'an answered request stops its deadline');
      final warn = events.at(LogLevel.warn).single;
      expect(warn.f['node'], const LogString(_main));
      expect(warn.f['error'], const LogString('timeout'));
    });

    test('a 200 whose body isn\'t an array backs the node off', () async {
      http.answer = (request) => request.url.host == _main ? (200, '{"message":"not a list"}') : (200, '[]');

      await api.segments(_others[0], 1);
      expect(hosts(), [_main, _mirror]);

      http.requests.clear();
      await api.segments(_others[1], 1);
      expect(hosts(), [_mirror]);
    });

    test('a network error, another status or a body that isn\'t an array moves to the mirror', () async {
      final mainAnswers = <(int, String)? Function()>[
        () => throw StateError('offline'),
        () => (429, 'Too Many Requests'),
        () => (200, '<html>challenge</html>'),
        () => (200, '{"message":"not a list"}'),
      ];
      http.routes[_path(_bv)] = (200, '[]');
      for (final (index, answer) in mainAnswers.indexed) {
        final fresh = ClientSponsorApi(
          http,
          clock: clock.clock,
          logger: Logger(session: 'test'),
        );
        http.requests.clear();
        http.answer = (request) => request.url.host == _main ? answer() : null;

        expect(await fresh.segments(_bv, 1), isEmpty, reason: 'answer $index');
        expect(hosts(), [_main, _mirror], reason: 'answer $index');
      }
    });

    test('throws when every node fails', () async {
      http.answer = (request) => (503, 'Service Unavailable');

      await expectLater(api.segments(_bv, 111), throwsA(isA<SponsorUnavailable>()));
      expect(hosts(), [_main, _mirror]);
    });

    test('caches no failure: the next lookup asks again', () async {
      http.answer = (request) => (503, '');
      await expectLater(api.segments(_bv, 111), throwsA(isA<SponsorUnavailable>()));

      http.answer = null;
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [_segment()],
        }),
      );
      http.requests.clear();

      expect((await api.segments(_bv, 111)).single.uuid, 'uuid-a');
      expect(http.requests, hasLength(1));
    });
  });

  group('backoff', () {
    test('skips a failed node for 15 minutes, then doubles while it keeps failing, and resets on success', () async {
      var mainUp = false;
      http.answer = (request) => request.url.host == _main && !mainUp ? (503, '') : (200, '[]');
      Future<List<String>> lookUp(int index) async {
        http.requests.clear();
        await api.segments(_others[index], 1);
        return hosts();
      }

      expect(await lookUp(0), [_main, _mirror]);

      clock.advance(15 * _minute - 1);
      expect(await lookUp(1), [_mirror]);

      clock.advance(1);
      expect(await lookUp(2), [_main, _mirror]);

      clock.advance(30 * _minute - 1);
      expect(await lookUp(3), [_mirror]);

      clock.advance(1);
      mainUp = true;
      expect(await lookUp(4), [_main]);

      mainUp = false;
      expect(await lookUp(5), [_main, _mirror]);

      clock.advance(15 * _minute);
      http.requests.clear();
      await api.segments(_bv, 1);
      expect(hosts(), [_main, _mirror]);
    });

    test('caps the backoff at a day', () async {
      const day = 24 * 60 * _minute;
      http.answer = (request) => request.url.host == _main ? (503, '') : (200, '[]');
      Future<List<String>> lookUp(String bvid) async {
        http.requests.clear();
        await api.segments(bvid, 1);
        return hosts();
      }

      // Uncapped, the ninth failure in a row would back off 15 minutes × 2^8, 64 hours.
      for (var failure = 0; failure < 9; failure++) {
        clock.advance(day);
        expect(await lookUp(_bv), [_main, _mirror]);
      }

      clock.advance(day - 1);
      expect(await lookUp(_others[0]), [_mirror]);
      clock.advance(1);
      expect(await lookUp(_others[1]), [_main, _mirror]);
    });

    test('with every node backing off, tries only the one whose backoff ends soonest', () async {
      http.answer = (request) => (503, '');

      await expectLater(api.segments(_bv, 1), throwsA(isA<SponsorUnavailable>()));
      expect(hosts(), [_main, _mirror]);

      clock.advance(10 * _minute);
      http.requests.clear();
      await expectLater(api.segments(_bv, 1), throwsA(isA<SponsorUnavailable>()));
      expect(hosts(), [_main]);

      // The main node now backs off 30 minutes from here; the mirror's 15 end first.
      clock.advance(_minute);
      http.requests.clear();
      http.answer = (request) => request.url.host == _mirror ? (200, '[]') : (503, '');
      expect(await api.segments(_bv, 1), isEmpty);
      expect(hosts(), [_mirror]);
    });

    test('a 404 clears a node\'s backoff, so its next failure backs off 15 minutes again', () async {
      (int, String) mainAnswer = (503, '');
      http.answer = (request) => request.url.host == _main ? mainAnswer : (200, '[]');
      Future<List<String>> lookUp(int index) async {
        http.requests.clear();
        await api.segments(_others[index], 1);
        return hosts();
      }

      expect(await lookUp(0), [_main, _mirror]);

      clock.advance(15 * _minute);
      mainAnswer = (404, '');
      expect(await lookUp(1), [_main]);

      mainAnswer = (503, '');
      expect(await lookUp(2), [_main, _mirror]);

      // Still counting the first failure, the backoff would be 30 minutes.
      clock.advance(15 * _minute);
      expect(await lookUp(3), [_main, _mirror]);
    });

    test('with every node backing off, a report goes to the one whose backoff ends soonest', () async {
      http.routes['POST /api/viewedVideoSponsorTime'] = (200, 'OK');
      http.answer = (request) => request.method == 'POST' ? null : (503, '');

      await expectLater(api.segments(_bv, 1), throwsA(isA<SponsorUnavailable>()));
      clock.advance(10 * _minute);
      await expectLater(api.segments(_bv, 1), throwsA(isA<SponsorUnavailable>()));

      // The main node backs off until minute 40, the mirror until minute 15.
      clock.advance(_minute);
      http.requests.clear();
      await api.reportViewed('a');

      expect(hosts(), [_mirror]);
    });
  });

  group('cache', () {
    test('answers the same prefix from memory for an hour, other parts and videos included', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [_segment(uuid: 'part-1', cid: '1'), _segment(uuid: 'part-2', cid: '2')],
          _samePrefixBv: [_segment(uuid: 'sibling', cid: '9')],
        }),
      );

      expect((await api.segments(_bv, 1)).single.uuid, 'part-1');
      clock.advance(60 * _minute - 1);
      expect((await api.segments(_bv, 2)).single.uuid, 'part-2');
      expect((await api.segments(_samePrefixBv, 9)).single.uuid, 'sibling');
      expect(await api.segments(_bv, 3), isEmpty);
      expect(http.requests, hasLength(1));

      clock.advance(1);
      expect((await api.segments(_bv, 1)).single.uuid, 'part-1');
      expect(http.requests, hasLength(2));
    });

    test('holds 256 prefixes and drops the one stored first', () async {
      http.answer = (request) => (200, '[]');
      final byPrefix = <String, String>{};
      for (var index = 0; byPrefix.length < 257; index++) {
        byPrefix.putIfAbsent(_prefix('BV$index'), () => 'BV$index');
      }
      final bvids = byPrefix.values.toList();

      for (final bvid in bvids.take(256)) {
        await api.segments(bvid, 1);
      }
      expect(http.requests, hasLength(256));

      await api.segments(bvids[0], 1);
      expect(http.requests, hasLength(256), reason: 'a lookup from memory keeps its place');

      await api.segments(bvids[256], 1);
      expect(http.requests, hasLength(257));

      await api.segments(bvids[1], 1);
      expect(http.requests, hasLength(257));

      await api.segments(bvids[0], 1);
      expect(http.requests, hasLength(258));
    });

    test('keeps a 404 as none for the hour too', () async {
      http.routes[_path(_bv)] = (404, '');

      await api.segments(_bv, 1);
      await api.segments(_samePrefixBv, 1);

      expect(http.requests, hasLength(1));
    });

    test('lookups of one prefix at the same time share one request', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [_segment(uuid: 'a', cid: '1')],
          _samePrefixBv: [_segment(uuid: 'b', cid: '2')],
        }),
      );
      final gated = _Gated(http);
      final shared = ClientSponsorApi(
        gated,
        clock: clock.clock,
        logger: Logger(session: 'test'),
      );

      final first = shared.segments(_bv, 1);
      final second = shared.segments(_samePrefixBv, 2);
      final third = shared.segments(_bv, 1);
      await pumpEventQueue();
      expect(http.requests, hasLength(1));

      gated.open.complete();
      final answers = await Future.wait([first, second, third]);

      expect([for (final answer in answers) answer.single.uuid], ['a', 'b', 'a']);
      expect(http.requests, hasLength(1));
    });

    test('a shared request that fails fails every waiting lookup, and the next one asks again', () async {
      http.answer = (request) => (500, '');
      final gated = _Gated(http);
      final shared = ClientSponsorApi(
        gated,
        clock: clock.clock,
        logger: Logger(session: 'test'),
      );

      final first = shared.segments(_bv, 1);
      final second = shared.segments(_samePrefixBv, 2);
      gated.open.complete();

      await expectLater(first, throwsA(isA<SponsorUnavailable>()));
      await expectLater(second, throwsA(isA<SponsorUnavailable>()));
      expect(http.requests, hasLength(2));

      http.answer = null;
      http.routes[_path(_bv)] = (200, '[]');
      clock.advance(15 * _minute);
      expect(await shared.segments(_bv, 1), isEmpty);
      expect(http.requests, hasLength(3));
    });
  });

  group('logging', () {
    test('one info line per lookup with the count kept and the answering host, and a warn per failed node', () async {
      http.routes[_path(_bv)] = (
        200,
        _body({
          _bv: [_segment(uuid: 'secret-uuid-1', cid: '1'), _segment(uuid: 'secret-uuid-2', cid: '2')],
        }),
      );
      http.answer = (request) => request.url.host == _main ? (503, 'main body text') : null;

      await api.segments(_bv, 1);
      await api.segments(_bv, 2);

      final warn = events.at(LogLevel.warn).single;
      expect(warn.cat, LogCategory.api);
      expect(warn.f['node'], const LogString(_main));
      expect(warn.f['status'], const LogInt(503));

      final infos = events.at(LogLevel.info);
      expect(infos, hasLength(2));
      expect(infos.every((event) => event.cat == LogCategory.api), isTrue);
      expect(infos[0].f['kept'], const LogInt(1));
      expect(infos[0].f['node'], const LogString(_mirror));
      expect(infos[0].f['cached'], const LogBool(false));
      expect(infos[1].f['cached'], const LogBool(true));
      expect(infos.any((event) => event.f.containsKey('dropped')), isFalse);

      expect(events.text, isNot(contains('secret-uuid')));
      expect(events.text, isNot(contains('main body text')));
      expect(events.text, isNot(contains(_bv)));
    });

    test('counts the entries and segments that don\'t parse, not the ones left out on purpose', () async {
      http.routes[_path(_bv)] = (
        200,
        jsonEncode([
          'not an entry',
          {'videoID': _bv},
          {
            'videoID': _bv,
            'segments': [
              _segment(uuid: 'kept-uuid'),
              _segment(uuid: 'whole-video', action: 'full', span: [0, 0]),
              _segment(uuid: 'new-category', category: 'chapter'),
              _segment(uuid: 'new-action', action: 'chapter'),
              _segment(uuid: 'no-cid', cid: null),
              _segment(uuid: 'no-action', action: null),
              _segment(uuid: 'backwards', span: [20, 10]),
              'not a segment',
            ],
          },
          {
            'videoID': _samePrefixBv,
            'segments': [_segment(uuid: 'sibling', span: null)],
          },
        ]),
      );

      expect((await api.segments(_bv, 111)).single.uuid, 'kept-uuid');
      await api.segments(_samePrefixBv, 111);

      final infos = events.at(LogLevel.info);
      expect(infos[0].f['kept'], const LogInt(1));
      expect(infos[0].f['dropped'], const LogInt(7));
      expect(infos[1].f['cached'], const LogBool(true));
      expect(infos[1].f['dropped'], const LogInt(7));
      expect(events.text, isNot(contains('uuid')));
    });
  });

  group('reportViewed', () {
    test('posts the UUID to the main node with no body and no headers', () async {
      http.routes['POST /api/viewedVideoSponsorTime'] = (200, 'OK');

      await api.reportViewed('6a8cf495d207');

      final request = http.requests.single;
      expect(request.method, 'POST');
      expect(request.url.host, _main);
      expect(request.url.path, '/api/viewedVideoSponsorTime');
      expect(http.query(request), {'UUID': '6a8cf495d207'});
      expect(request.body, isNull);
      expect(request.headers, isEmpty);
      expect(events.at(LogLevel.warn), isEmpty);
    });

    test('waits 15 s at most for each part of the answer', () async {
      http.routes['POST /api/viewedVideoSponsorTime'] = (200, 'OK');

      await api.reportViewed('6a8cf495d207');

      expect(http.requests.single.timeout, const Duration(seconds: 15));
    });

    test('logs a sent report with its node alone', () async {
      http.routes['POST /api/viewedVideoSponsorTime'] = (200, 'OK');
      http.routes[_path(_bv)] = (200, '[]');
      http.answer = (request) => request.url.host == _main && request.method == 'GET' ? (503, '') : null;
      await api.segments(_bv, 1);

      await api.reportViewed('6a8cf495d207');

      final reported = events.at(LogLevel.info).last;
      expect(reported.cat, LogCategory.api);
      expect(reported.msg, 'sponsor view reported');
      expect(reported.f.keys, ['node']);
      expect(reported.f['node'], const LogString(_mirror));
      expect(events.text, isNot(contains('6a8cf495d207')));
    });

    test('cancels a report still unanswered 15 s in, with a warn', () async {
      final stalled = ClientSponsorApi(
        _Stalling(http, _main),
        clock: clock.clock,
        logger: Logger(session: 'test')..add(events),
      );
      final timers = <_HeldTimer>[];

      final report = _holdingTimers(timers, () => stalled.reportViewed('a'));
      await pumpEventQueue();
      expect(timers.single.duration, const Duration(seconds: 15));
      expect(http.requests.single.abort, isNotNull);

      timers.single.fire();
      await report;

      expect(hosts(), [_main]);
      final warn = events.at(LogLevel.warn).single;
      expect(warn.f['node'], const LogString(_main));
      expect(warn.f['error'], const LogString('timeout'));
      expect(events.at(LogLevel.info), isEmpty);
    });

    test('goes to the first node not backing off', () async {
      http.routes[_path(_bv)] = (200, '[]');
      http.routes['POST /api/viewedVideoSponsorTime'] = (200, 'OK');
      http.answer = (request) => request.url.host == _main ? (503, '') : null;
      await api.segments(_bv, 1);
      http.requests.clear();

      await api.reportViewed('6a8cf495d207');

      expect(hosts(), [_mirror]);
    });

    test('swallows an error and a failed status, with a warn each', () async {
      http.answer = (request) => throw StateError('offline');
      await api.reportViewed('a');

      http.answer = (request) => (500, '');
      await api.reportViewed('b');

      final warns = events.at(LogLevel.warn);
      expect(warns, hasLength(2));
      expect(warns.every((event) => event.cat == LogCategory.api), isTrue);
      expect(warns[0].f['error'], const LogString('StateError'));
      expect(warns[1].f['status'], const LogInt(500));
      expect(http.requests, hasLength(2));
    });

    test('a failed report leaves lookups on the main node', () async {
      http.answer = (request) => request.method == 'POST' ? (500, '') : (200, '[]');
      await api.reportViewed('a');
      http.requests.clear();

      await api.segments(_bv, 1);

      expect(hosts(), [_main]);
    });
  });

  test('with no nodes, a lookup throws without a call and a report does nothing', () async {
    final empty = ClientSponsorApi(
      http,
      nodes: const [],
      clock: clock.clock,
      logger: Logger(session: 'test'),
    );

    await expectLater(empty.segments(_bv, 1), throwsA(isA<SponsorUnavailable>()));
    await empty.reportViewed('a');

    expect(http.requests, isEmpty);
  });

  test('a node with a path keeps it', () async {
    final pathed = ClientSponsorApi(
      http,
      nodes: [Uri.parse('https://example.org/bsb/')],
      clock: clock.clock,
      logger: Logger(session: 'test'),
    );
    http.answer = (request) => (200, '[]');

    await pathed.segments(_bv, 1);

    expect(http.requests.single.url.path, '/bsb${_path(_bv)}');
  });
}

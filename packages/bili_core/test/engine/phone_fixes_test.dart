import 'dart:math';
import 'dart:typed_data';

import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bili_core/src/engine/attempt.dart';
import 'package:bili_core/src/engine/hurry_placement.dart';
import 'package:bili_core/src/engine/node_stats.dart';
import 'package:test/test.dart';

import 'support/sim_cdn.dart';

String _url(String host, [String query = 'os=cosovbv']) => 'https://$host/upgcxcode/1/2/3/v.m4s?$query';

final _akamai = _url('upos-hz-mirrorakam.akamaized.net', 'os=akam');
final _aliov = _url(TestEngine.aliov);
final _cosov = _url(TestEngine.cosov);
final _hk = _url(TestEngine.hk1);

/// One finished transfer of [bytes].
void _measure(NodeStats stats, String url, {required double ttfbMs, required double bytesPerSecond, int? bytes}) {
  final size = bytes ?? 1000000;
  stats
    ..begin(url)
    ..firstByte(url, ms: ttfbMs)
    ..body(url, bytes: size, ms: size / bytesPerSecond * 1000)
    ..end(url, receiving: true);
}

/// The phone as 1.0.0 (1) saw it: cosov's whole piece arrives at once after its first byte, so by body speed it
/// is the fastest node.
NodeStats _phone({required bool keepsOffSlow}) {
  final stats = NodeStats(connectionsPerHost: 8, exploreInHurry: false, keepsOffSlow: keepsOffSlow);
  _measure(stats, _akamai, ttfbMs: 21, bytesPerSecond: 16e6);
  _measure(stats, _aliov, ttfbMs: 219, bytesPerSecond: 2.9e6);
  _measure(stats, _cosov, ttfbMs: 1245, bytesPerSecond: 20e6);
  _measure(stats, _hk, ttfbMs: 360, bytesPerSecond: 0.15e6);
  return stats;
}

const _size = 4 * 1024 * 1024;
const _headerEnd = 1023;
const _segment = 262144;

/// Twelve 2-second segments of 256 KiB after a 1 KiB header.
final _segments = [
  for (var index = 0; index < 12; index++)
    MediaSegment(
      index: index,
      range: ByteRange(_headerEnd + 1 + index * _segment, _headerEnd + (index + 1) * _segment),
      startTime: index * 2.0,
      duration: 2,
    ),
];

RipperSession _session(RangeTransport transport, RipperConfig config, {Logger? logger}) => RipperSession(
  sources: {TrackKind.video: (primary: TestEngine.primary, backups: const <String>[])},
  mode: CustomNodes([NodeAddress('upos-sz-mirrorcos.bilivideo.com')]),
  config: config,
  transport: transport,
  logger: logger ?? Logger(session: 'test'),
)..setSegments(TrackKind.video, _segments);

Future<Uint8List> _read(RipperSession session, ByteRange range) async {
  final builder = BytesBuilder(copy: false);
  await session.read(TrackKind.video, range).forEach(builder.add);
  return builder.takeBytes();
}

Uint8List _bytes(SimCDN cdn, ByteRange range) => Uint8List.sublistView(cdn.content, range.start, range.end + 1);

void main() {
  group('hurryKeepsOffSlow', () {
    test('slow nodes are judged by the time a piece takes, first byte included', () {
      expect(
        HurryPlacement.kept([_akamai, _aliov, _cosov, _hk], _phone(keepsOffSlow: false)),
        contains(_cosov),
        reason: 'by body speed alone cosov is the fastest',
      );
      expect(HurryPlacement.kept([_akamai, _aliov, _cosov, _hk], _phone(keepsOffSlow: true)), [_akamai, _aliov]);
    });

    test('with Akamai full, the overflow goes to aliov rather than past it to cosov', () {
      List<String> overflow({required bool keepsOffSlow}) {
        final stats = _phone(keepsOffSlow: keepsOffSlow)..exploreInHurry = true;
        for (var index = 0; index < 8; index++) {
          stats.begin(_akamai);
        }
        return HurryPlacement.assign(
          urls: [_akamai, _aliov, _cosov],
          count: 24,
          pieceBytes: 64 * 1024,
          nodes: stats,
          delivered: (_) => true,
        );
      }

      expect(overflow(keepsOffSlow: false), contains(_cosov), reason: 'no node may carry more than half');
      expect(overflow(keepsOffSlow: true), isNot(contains(_cosov)));
    });

    test('a node not measured yet keeps its share until two nodes are known', () {
      final stats = NodeStats(exploreInHurry: false, keepsOffSlow: true);
      _measure(stats, _akamai, ttfbMs: 21, bytesPerSecond: 16e6);
      expect(HurryPlacement.kept([_akamai, _aliov, _cosov], stats), [_akamai, _aliov, _cosov]);
    });

    test('with only two known and the second slow, unknown nodes stay in until a third is known', () {
      final stats = NodeStats(exploreInHurry: false, keepsOffSlow: true);
      _measure(stats, _akamai, ttfbMs: 60, bytesPerSecond: 16e6);
      _measure(stats, _cosov, ttfbMs: 1250, bytesPerSecond: 20e6);
      expect(HurryPlacement.kept([_akamai, _aliov, _cosov], stats), contains(_aliov));
      _measure(stats, _aliov, ttfbMs: 219, bytesPerSecond: 2.9e6);
      expect(HurryPlacement.kept([_akamai, _aliov, _cosov, _hk], stats), [_akamai, _aliov]);
    });

    test('slow nodes stay out even where exploring in a hurry is on', () {
      final stats = _phone(keepsOffSlow: true)..exploreInHurry = true;
      final primaries = HurryPlacement.assign(
        urls: [_akamai, _aliov, _cosov, _hk],
        count: 16,
        pieceBytes: 64 * 1024,
        nodes: stats,
        delivered: (_) => true,
      );
      expect(primaries.toSet().difference({_akamai, _aliov}), isEmpty);
    });
  });

  group('medianEstimates', () {
    test('a fifth of cache misses do not move the first byte estimate', () {
      for (final median in [false, true]) {
        final stats = NodeStats(median: median);
        for (final ms in <double>[20, 22, 450, 19, 21, 20, 480, 23, 20, 21]) {
          stats
            ..begin(_akamai)
            ..firstByte(_akamai, ms: ms)
            ..end(_akamai, receiving: true);
        }
        if (median) {
          expect(stats.ttfbMs(_akamai), 21);
        } else {
          expect(stats.ttfbMs(_akamai), greaterThan(60), reason: 'the even average still carries the last miss');
        }
      }
    });

    test('the prior seeds the window, so one cache miss after it does not average in', () {
      final stats = NodeStats(
        median: true,
        priors: NodePriors.fixed({'upos-hz-mirrorakam.akamaized.net': const NodePrior(ttfbMs: 40, bps: 16e6)}),
      );
      stats
        ..begin(_akamai)
        ..firstByte(_akamai, ms: 450)
        ..end(_akamai, receiving: true);
      expect(stats.ttfbMs(_akamai), 40);
    });

    test('one burst does not make a node that waits a second look fast', () {
      final stats = NodeStats(median: true);
      for (var index = 0; index < 4; index++) {
        _measure(stats, _cosov, ttfbMs: 1200, bytesPerSecond: 0.2e6, bytes: 64 * 1024);
      }
      _measure(stats, _cosov, ttfbMs: 1200, bytesPerSecond: 50e6, bytes: 64 * 1024);
      expect(stats.bps(_cosov), lessThan(1e6));
    });
  });

  group('seekHurriesPrefetch', () {
    // Prefetch of segment 3 gets its first piece and then waits; the seek lands while it does.
    Future<(SimCDN, List<LogEvent>, int)> seekOntoPrefetch({required bool on}) async {
      final cdn = SimCDN(size: _size);
      final transport = _Holding(cdn)..holdFrom = _segments[3].range.start + 1;
      final logs = MemorySink();
      final session = _session(
        transport,
        TestEngine.slowConfig.copyWith(seekHurriesPrefetch: on, streamAdopted: true, fixedConcurrency: 48),
        logger: Logger(session: 'test')..add(logs),
      );
      addTearDown(session.close);
      await _read(session, _segments[0].range);
      await eventually(() => session.prefetchedBytes(TrackKind.video) > 0);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      session.updatePlayhead(seconds: _segments[3].startTime, rate: 1);
      final builder = BytesBuilder(copy: false);
      final done = session.read(TrackKind.video, _segments[3].range).forEach(builder.add);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final passedOn = builder.length;
      transport.holdFrom = null;
      await done;
      expect(builder.takeBytes(), _bytes(cdn, _segments[3].range));
      return (cdn, logs.events.toList(), passedOn);
    }

    test('a seek onto a running prefetch keeps its bytes and fetches the rest as a seek', () async {
      final (_, before, _) = await seekOntoPrefetch(on: false);
      expect(before.where((event) => event.msg == 'seek hurried prefetch'), isEmpty);
      final (_, after, passedOn) = await seekOntoPrefetch(on: true);
      final hurried = after.where((event) => event.msg == 'seek hurried prefetch').toList();
      expect(hurried, hasLength(1));
      expect((hurried.single.f['segment']! as LogInt).value, 3);
      final kept = (hurried.single.f['kept']! as LogInt).value;
      expect(kept, greaterThan(0), reason: 'the prefetch had its first piece');
      expect(kept, lessThan(_segment));
      expect(passedOn, kept, reason: 'the front reached the player before the rest was let through');
    });
  });

  group('hurryPieceBytes', () {
    const big = 2 * 1024 * 1024;
    final segment = MediaSegment(
      index: 0,
      range: ByteRange(_headerEnd + 1, _headerEnd + big),
      startTime: 0,
      duration: 5,
    );

    /// The sizes of the requests a seek read of one 2 MiB segment makes after its 64 KiB head.
    Future<List<int>> seekRead({int? cap}) async {
      final cdn = SimCDN(size: _size);
      final transport = _Recording(cdn);
      final session = RipperSession(
        sources: {TrackKind.video: (primary: TestEngine.primary, backups: const <String>[])},
        mode: CustomNodes([NodeAddress('upos-sz-mirrorcos.bilivideo.com')]),
        config: TestEngine.slowConfig.copyWith(prefetchVideoBytes: 0, hurryPieceBytes: cap),
        transport: transport,
        logger: Logger(session: 'test'),
      )..setSegments(TrackKind.video, [segment]);
      addTearDown(session.close);
      expect(await _read(session, segment.range), _bytes(cdn, segment.range));
      return [
        for (final range in transport.ranges)
          if (range.start > segment.range.start + 64 * 1024 && range.end <= segment.range.end) range.length,
      ];
    }

    test('a range in a hurry is cut into pieces no bigger than the cap', () async {
      final uncapped = await seekRead();
      expect(uncapped.reduce(max), greaterThan(256 * 1024), reason: 'one piece per connection, as Swift');
      final capped = await seekRead(cap: 128 * 1024);
      expect(capped.reduce(max), lessThanOrEqualTo(128 * 1024));
      expect(capped.toSet().length, lessThanOrEqualTo(2), reason: 'equal pieces, differing by a byte at most');
    });

    test('the capped pieces leave the connection kept for backups free', () async {
      Future<int> peakPieces({int? cap}) async {
        final cdn = SimCDN(size: _size);
        final transport = _Holding(cdn)..holdFrom = segment.range.start + 64 * 1024;
        final session = RipperSession(
          sources: {TrackKind.video: (primary: TestEngine.primary, backups: const <String>[])},
          mode: CustomNodes([NodeAddress('upos-sz-mirrorcos.bilivideo.com')]),
          config: TestEngine.slowConfig.copyWith(prefetchVideoBytes: 0, hurryPieceBytes: cap, hurryHedgeMinMs: 600),
          transport: transport,
          logger: Logger(session: 'test'),
        )..setSegments(TrackKind.video, [segment]);
        addTearDown(session.close);
        final done = _read(session, segment.range);
        await Future<void>.delayed(const Duration(milliseconds: 150));
        final peak = transport.heldRanges;
        transport.holdFrom = null;
        expect(await done, _bytes(cdn, segment.range));
        return peak;
      }

      expect(await peakPieces(), 7, reason: 'Swift: one piece per connection, less the one kept for backups');
      expect(await peakPieces(cap: 64 * 1024), 7, reason: '31 pieces, 7 at a time');
    });

    test('a range already in small pieces is cut as before', () {
      final range = ByteRange(0, 300 * 1024 - 1);
      expect(range.split(concurrency: 7, minChunk: 64 * 1024), hasLength(5));
      expect(
        range.split(concurrency: max(7, (range.length + 192 * 1024 - 1) ~/ (192 * 1024)), minChunk: 64 * 1024),
        hasLength(5),
      );
    });
  });

  group('trimOnMemoryWarning', () {
    Future<RipperSession> readSix(SimCDN cdn, {required bool trim}) async {
      final session = _session(
        cdn,
        TestEngine.config.copyWith(
          keepBehindSeconds: 30,
          keepBehindBytes: 8 << 20,
          prefetchVideoBytes: 0,
          trimOnMemoryWarning: trim,
        ),
      );
      for (var index = 0; index < 6; index++) {
        session.updatePlayhead(seconds: index * 2.0, rate: 1);
        await _read(session, _segments[index].range);
      }
      session.updatePlayhead(seconds: 14, rate: 1);
      return session;
    }

    test('a memory warning keeps what is near the playhead', () async {
      final trimmed = await readSix(SimCDN(size: _size), trim: true);
      addTearDown(trimmed.close);
      trimmed.dropCache();
      expect(
        [for (final segment in _segments.take(6)) trimmed.isCached(TrackKind.video, segment.range)],
        [false, false, false, false, true, true],
        reason: 'segments that ended over 5 s behind go',
      );

      final cleared = await readSix(SimCDN(size: _size), trim: false);
      addTearDown(cleared.close);
      cleared.dropCache();
      expect([
        for (final segment in _segments.take(6)) cleared.isCached(TrackKind.video, segment.range),
      ], List.filled(6, false));
    });

    test('running prefetch beyond the next 10 s is cancelled, the nearer stays', () async {
      final cdn = SimCDN(
        size: _size,
        behaviors: {'upos-sz-mirrorcos.bilivideo.com': NodeBehavior(bytesPerSecond: _segment / 4)},
      );
      final session = _session(cdn, TestEngine.slowConfig.copyWith(trimOnMemoryWarning: true));
      addTearDown(session.close);
      await _read(session, _segments[0].range);
      expect(session.prefetchedBytes(TrackKind.video), greaterThan(6 * _segment), reason: 'prefetch reaches past 10 s');
      session.dropCache();
      expect(session.prefetchedBytes(TrackKind.video), 5 * _segment, reason: 'segments 1-5 start within 10 s');
    });
  });
}

/// Records the range of every request.
final class _Recording implements RangeTransport {
  _Recording(this.cdn);

  final SimCDN cdn;
  final ranges = <ByteRange>[];

  @override
  int? get connectionsPerHost => cdn.connectionsPerHost;

  @override
  String get name => 'recording';

  @override
  void close() {}

  @override
  Future<TransportResponse> fetch(Uri url, ByteRange range, {CancelToken? cancel}) {
    ranges.add(range);
    return cdn.fetch(url, range, cancel: cancel);
  }
}

/// Holds every request starting at or after [holdFrom] until it is cleared.
final class _Holding implements RangeTransport {
  _Holding(this.cdn);

  final SimCDN cdn;
  int? holdFrom;
  final _held = <ByteRange>{};

  /// Distinct ranges being held right now.
  int get heldRanges => _held.length;

  @override
  int? get connectionsPerHost => cdn.connectionsPerHost;

  @override
  String get name => 'holding';

  @override
  void close() {}

  @override
  Future<TransportResponse> fetch(Uri url, ByteRange range, {CancelToken? cancel}) async {
    _held.add(range);
    try {
      while (range.start >= (holdFrom ?? 1 << 62)) {
        await cancellableSleep(5, cancel);
      }
    } finally {
      _held.remove(range);
    }
    return cdn.fetch(url, range, cancel: cancel);
  }
}

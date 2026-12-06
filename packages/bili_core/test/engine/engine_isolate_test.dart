@Tags(['needs-merge'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bili_core/src/engine/flat_source.dart' show FlatSource;
import 'package:test/test.dart';

import 'support/fake_flat.dart';

const _segments = 6;
const _segmentBytes = 200 * 1024;

RangeTransport _ioTransport() => IoRangeTransport();

/// Room on one node for every head read a warm makes at once.
RangeTransport _wideTransport() => IoRangeTransport(connectionsPerHost: 2 * FlatSource.concurrency);

typedef _Track = ({Uint8List bytes, ByteRange init, ByteRange index});

List<int> _u32(int value) => [for (var shift = 24; shift >= 0; shift -= 8) (value >> shift) & 0xff];

List<int> _box(String type, List<int> payload) => [..._u32(8 + payload.length), ...ascii.encode(type), ...payload];

/// ftyp, an empty moov and a version 0 sidx whose references cover the media that follows: [segments] of
/// [segmentBytes], two seconds each.
_Track _mp4({required int seed, bool withSidx = true, int segments = _segments, int segmentBytes = _segmentBytes}) {
  final ftyp = _box('ftyp', [...ascii.encode('isom'), ..._u32(0)]);
  final moov = _box('moov', []);
  final references = [
    for (var index = 0; index < segments; index++) ...[..._u32(segmentBytes), ..._u32(2000), ..._u32(0x90000000)],
  ];
  final sidx = withSidx
      ? _box('sidx', [..._u32(0), ..._u32(1), ..._u32(1000), ..._u32(0), ..._u32(0), 0, 0, 0, segments, ...references])
      : _box('free', List.filled(36, 0));
  final header = [...ftyp, ...moov, ...sidx];
  final bytes = Uint8List(header.length + segments * segmentBytes)..setAll(0, header);
  for (var index = 0; index < segments * segmentBytes; index++) {
    bytes[header.length + index] = (index * 31 + seed) & 0xff;
  }
  return (
    bytes: bytes,
    init: ByteRange(0, ftyp.length + moov.length - 1),
    index: ByteRange(ftyp.length + moov.length, header.length - 1),
  );
}

/// A CDN node on loopback: serves its files with byte ranges and counts the requests.
final class _CdnNode {
  _CdnNode._(this._server, this.files);

  static Future<_CdnNode> start(Map<String, Uint8List> files) async {
    final node = _CdnNode._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), files);
    node._server.listen(node._handle);
    return node;
  }

  final HttpServer _server;
  final Map<String, Uint8List> files;
  int requests = 0;
  bool _stopped = false;

  /// Requests from this offset on are media requests: counted, held while [hold] is set, refused with [refuseMedia].
  int mediaFrom = 1 << 62;
  int mediaRequests = 0;
  Completer<void>? hold;
  bool refuseMedia = false;

  int get port => _server.port;

  Future<void> _handle(HttpRequest request) async {
    requests += 1;
    final file = files[request.uri.path];
    final response = request.response;
    if (file == null) {
      response.statusCode = 404;
      return response.close();
    }
    final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(request.headers.value('range') ?? '');
    final start = match == null ? 0 : int.parse(match[1]!);
    final end = match == null ? file.length - 1 : int.parse(match[2]!);
    if (start >= mediaFrom) {
      mediaRequests += 1;
      await hold?.future;
      if (refuseMedia) {
        response.statusCode = 403;
        return response.close();
      }
    }
    response
      ..statusCode = match == null ? 200 : 206
      ..headers.set('content-range', 'bytes $start-$end/${file.length}')
      ..contentLength = end - start + 1
      ..add(Uint8List.sublistView(file, start, end + 1));
    await response.close();
  }

  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    await _server.close(force: true);
  }
}

DashStream _stream(
  _CdnNode node,
  String path,
  _Track track, {
  required int id,
  required String codecs,
  String query = 'deadline=1&os=test',
}) => DashStream(
  id: id,
  baseURL: 'http://127.0.0.1:${node.port}$path?$query',
  backupURLs: const [],
  bandwidth: 1000000,
  mimeType: id < 1000 ? 'video/mp4' : 'audio/mp4',
  codecs: codecs,
  codecid: id < 1000 ? 7 : 0,
  width: 1920,
  height: 1080,
  frameRate: '30',
  initialization: track.init,
  indexRange: track.index,
);

Future<({int status, Uint8List body})> _get(Uri url, {String? range}) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(url);
    if (range != null) request.headers.set('range', range);
    final response = await request.close();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    return (status: response.statusCode, body: builder.takeBytes());
  } finally {
    client.close(force: true);
  }
}

void main() {
  late _Track video;
  late _Track audio;
  late _CdnNode first;
  late _CdnNode second;
  late IsolatePlaybackEngine engine;
  late MemorySink log;

  /// [signed] stands for a refreshed playurl: the files' addresses on another host, signed again.
  PlaybackRequest request(PlaybackMode mode, {String videoPath = '/upgcxcode/v.m4s', bool signed = false}) =>
      PlaybackRequest(
        choice: TrackChoice(
          video: _stream(
            signed ? second : first,
            videoPath,
            video,
            id: 80,
            codecs: 'avc1.640032',
            query: signed ? 'deadline=2&os=again' : 'deadline=1&os=test',
          ),
          audio: _stream(
            signed ? second : first,
            '/upgcxcode/a.m4s',
            audio,
            id: 30280,
            codecs: 'mp4a.40.2',
            query: signed ? 'deadline=2&os=again' : 'deadline=1&os=test',
          ),
        ),
        mode: mode,
        mediaHeaders: const {'User-Agent': 'test', 'Referer': 'https://www.bilibili.com/'},
      );

  setUp(() async {
    video = _mp4(seed: 7);
    audio = _mp4(seed: 11);
    final files = {
      '/upgcxcode/v.m4s': video.bytes,
      '/upgcxcode/a.m4s': audio.bytes,
      '/upgcxcode/nosidx.m4s': _mp4(seed: 3, withSidx: false).bytes,
    };
    first = await _CdnNode.start(files);
    second = await _CdnNode.start(files);
    log = MemorySink();
    Logger.shared.add(log);
    engine = await IsolatePlaybackEngine.start(
      transportFactory: _ioTransport,
      options: EngineOptions(
        nodeMode: CustomNodes([
          NodeAddress('127.0.0.1', port: first.port),
          NodeAddress('127.0.0.1', port: second.port),
        ]),
        policy: MediaURLPolicy.any,
        config: const RipperConfig(fixedConcurrency: 8, pieceRounds: 2, firstByteTimeoutMs: 2000),
        statsInterval: const Duration(milliseconds: 200),
      ),
    );
  });

  tearDown(() async {
    await engine.dispose();
    Logger.shared.remove(log);
    await first.stop();
    await second.stop();
  });

  test('BTR: the local server serves the playlists and the media byte-exact', () async {
    final source = await engine.prepare(request(PlaybackMode.btr));
    expect(source.mode, PlaybackMode.btr);
    expect(source.master.host, '127.0.0.1');
    expect(source.video.path, endsWith('/v.mp4'));
    expect(source.audio.path, endsWith('/a.mp4'));
    expect(source.rewroteHEV1, isFalse);

    final master = await _get(source.master);
    expect(master.status, 200);
    expect(utf8.decode(master.body), allOf(contains('v.m3u8'), contains('a.m3u8')));
    final playlist = await _get(source.master.resolve('v.m3u8'));
    expect(utf8.decode(playlist.body), allOf(contains('v.mp4'), contains('#EXT-X-BYTERANGE')));

    final whole = await _get(source.video, range: 'bytes=0-${video.bytes.length - 1}');
    expect(whole.status, 206);
    expect(whole.body, video.bytes);
    final start = audio.index.end + 1 + 2 * _segmentBytes;
    final end = start + _segmentBytes - 1;
    final part = await _get(source.audio, range: 'bytes=$start-$end');
    expect(part.body, Uint8List.sublistView(audio.bytes, start, end + 1));
    expect(first.requests + second.requests, greaterThan(4), reason: 'headers, then pieces of both tracks');

    // The engine isolate's log events reach this isolate's Logger.shared.
    expect(
      await _eventually(() => log.events.any((event) => event.cat == LogCategory.engine && event.msg == 'headers')),
      isTrue,
    );
  });

  test('stats arrive about once an interval while a BTR playback is registered', () async {
    final snapshots = <EngineSnapshot>[];
    final subscription = engine.stats.listen(snapshots.add);
    addTearDown(subscription.cancel);
    final source = await engine.prepare(request(PlaybackMode.btr));
    await _get(source.video, range: 'bytes=0-${video.bytes.length - 1}');
    expect(await _eventually(() => snapshots.any((snapshot) => snapshot.deliveredBytes > 0)), isTrue);
    final last = snapshots.last;
    expect(last.transport, 'dart:io');
    expect(last.concurrency, 8);
    expect(last.nodeStates.map((status) => status.node).toSet(), hasLength(2));
    await engine.release(source.token);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final count = snapshots.length;
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(snapshots.length, count, reason: 'no stats without a BTR playback');
  });

  test('setNodeMode moves the sessions prepared after it to the new nodes', () async {
    final snapshots = <EngineSnapshot>[];
    final subscription = engine.stats.listen(snapshots.add);
    addTearDown(subscription.cancel);
    Set<String> latestNodes() => {for (final status in snapshots.last.nodeStates) status.node};

    final before = await engine.prepare(request(PlaybackMode.btr));
    await _get(before.video, range: 'bytes=0-${video.bytes.length - 1}');
    expect(await _eventually(() => snapshots.isNotEmpty && latestNodes().length == 2), isTrue);
    await engine.release(before.token);

    // Another host name, so the request's own 127.0.0.1 address is out of the mode too.
    engine.setNodeMode(CustomNodes([NodeAddress('localhost', port: second.port)]));
    snapshots.clear();
    final after = await engine.prepare(request(PlaybackMode.btr));
    final whole = await _get(after.video, range: 'bytes=0-${video.bytes.length - 1}');
    expect(whole.body, video.bytes);
    expect(await _eventually(() => snapshots.isNotEmpty), isTrue);
    expect(latestNodes(), hasLength(1), reason: 'only the new mode\'s node');
    expect(latestNodes().single, 'localhost:${second.port}');
    bool logged(LogEvent event) => event.msg == 'node mode' && event.f['mode'] == const LogString('custom 1');
    expect(await _eventually(() => log.events.any(logged)), isTrue);
  });

  test('release forgets the playlists, and releasing again or an unknown token is a no-op', () async {
    final source = await engine.prepare(request(PlaybackMode.btr));
    await engine.release(source.token);
    expect((await _get(source.master)).status, 404);
    await engine.release(source.token);
    await engine.release('unknown');
  });

  test('ensureServing binds again after the server stopped answering', () async {
    expect(await engine.ensureServing(), isFalse);
    expect(engine.serverGeneration, 0);
    await engine.debugStopServer();
    expect(await engine.ensureServing(), isTrue);
    expect(engine.serverGeneration, 1, reason: 'counted for every caller, not only the one whose probe restarted it');
    final source = await engine.prepare(request(PlaybackMode.btr));
    expect((await _get(source.master)).status, 200);
    expect(await engine.ensureServing(), isFalse);
    expect(engine.serverGeneration, 1);
  });

  test('direct: the playlists come from the local server and the media from the CDN', () async {
    final wanted = request(PlaybackMode.direct);
    final source = await engine.prepare(wanted);
    expect(source.mode, PlaybackMode.direct);
    expect(source.video, Uri.parse(wanted.choice.video.baseURL));
    expect(source.audio, Uri.parse(wanted.choice.audio.baseURL));
    expect(source.mediaHeaders, wanted.mediaHeaders);
    expect(source.master.host, '127.0.0.1');
    final playlist = await _get(source.master.resolve('v.m3u8'));
    expect(utf8.decode(playlist.body), contains(wanted.choice.video.baseURL));
  });

  test('errors cross the isolate as the same PlaybackError and RipperError values', () async {
    await expectLater(
      engine.prepare(request(PlaybackMode.btr, videoPath: '/upgcxcode/nosidx.m4s')),
      throwsA(isA<PlaybackError>().having((error) => error.kind, 'kind', PlaybackErrorKind.noSidx)),
    );
    await expectLater(
      engine.prepare(request(PlaybackMode.btr, videoPath: '/upgcxcode/missing.m4s')),
      throwsA(const RipperError.badResponse(404)),
    );
  });

  test('PlaybackEngine.start spawns the isolate engine', () async {
    final started = await PlaybackEngine.start(transportFactory: _ioTransport);
    addTearDown(started.dispose);
    expect(started, isA<IsolatePlaybackEngine>());
    expect(await started.ensureServing(), isFalse);
  });

  test('after dispose every call fails as closed', () async {
    await engine.dispose();
    await expectLater(engine.prepare(request(PlaybackMode.btr)), throwsA(const RipperError(RipperErrorKind.closed)));
    await expectLater(engine.ensureServing(), throwsA(const RipperError(RipperErrorKind.closed)));
    // Fire-and-forget calls have nobody to fail to; they are dropped.
    engine
      ..updatePlayhead('gone', seconds: 1, rate: 1)
      ..reportBuffer('gone', aheadSeconds: 1, playing: true)
      ..reportStall('gone')
      ..dropCache()
      ..dropPrefetch('gone');
    expect(await engine.fatals.isEmpty, isTrue, reason: 'the fatal reports end with the engine');
  });

  group('playhead, buffer, stalls and fatal reports', () {
    late List<EngineSnapshot> snapshots;
    late PreparedSource source;

    /// The video track's media segment [index], as the player asks for it.
    Future<void> segment(int index) {
      final start = video.index.end + 1 + index * _segmentBytes;
      return _get(source.video, range: 'bytes=$start-${start + _segmentBytes - 1}');
    }

    /// Segment 0 is the player's; the other five arrive as prefetch and wait in the cache.
    Future<void> playFirstAndPrefetch() async {
      final subscription = engine.stats.listen(snapshots.add);
      addTearDown(subscription.cancel);
      source = await engine.prepare(request(PlaybackMode.btr));
      await segment(0);
      expect(
        await _eventually(() => snapshots.any((snapshot) => snapshot.deliveredBytes >= _segments * _segmentBytes)),
        isTrue,
      );
    }

    Future<EngineSnapshot> snapshotWithMisses(int misses) async {
      expect(await _eventually(() => snapshots.lastOrNull?.cacheMisses == misses), isTrue);
      return snapshots.last;
    }

    setUp(() => snapshots = []);

    test('a playhead update reaches the session without a reply: segments it left behind leave the cache', () async {
      await playFirstAndPrefetch();
      await segment(1);
      engine.updatePlayhead(source.token, seconds: 100, rate: 1);
      // Commands are handled in order, so the update was applied once this answer is in.
      expect(await engine.ensureServing(), isFalse);
      await segment(2);
      final snapshot = await snapshotWithMisses(2);
      expect(snapshot.cacheHits, 1, reason: 'segment 1 came from the cache; segment 2 was dropped and fetched again');
    });

    test('dropCache empties the cache; buffer and stall reports are taken without a reply', () async {
      await playFirstAndPrefetch();
      engine
        ..reportBuffer(source.token, aheadSeconds: 12, playing: true)
        ..reportStall(source.token)
        ..reportStall('unknown')
        ..dropCache();
      expect(await engine.ensureServing(), isFalse);
      await segment(1);
      final snapshot = await snapshotWithMisses(2);
      expect(snapshot.cacheHits, 0);
    });

    test(
      'dropPrefetch empties only the named playback\'s cache; each snapshot names the playback it describes',
      () async {
        Future<void> read(PreparedSource from, int index) {
          final start = video.index.end + 1 + index * _segmentBytes;
          return _get(from.video, range: 'bytes=$start-${start + _segmentBytes - 1}');
        }

        await playFirstAndPrefetch();
        final covered = source;
        expect(snapshots.last.token, covered.token);
        final shown = await engine.prepare(request(PlaybackMode.btr));
        await read(shown, 0);
        expect(
          await _eventually(
            () => snapshots.any(
              (snapshot) => snapshot.token == shown.token && snapshot.deliveredBytes >= _segments * _segmentBytes,
            ),
          ),
          isTrue,
        );
        engine.dropPrefetch(covered.token);
        expect(await engine.ensureServing(), isFalse);
        await read(shown, 1);
        expect(
          await _eventually(() => snapshots.last.token == shown.token && snapshots.last.cacheHits == 1),
          isTrue,
          reason: 'the playback on top kept its prefetch',
        );

        await engine.release(shown.token);
        await read(covered, 1);
        expect(
          await _eventually(() => snapshots.last.token == covered.token && snapshots.last.cacheMisses == 2),
          isTrue,
        );
        expect(snapshots.last.cacheHits, 0, reason: 'the covered playback\'s prefetch was dropped');
      },
    );

    test('a BTR read that fails after every retry is reported with its token', () async {
      source = await engine.prepare(request(PlaybackMode.btr));
      final fatal = engine.fatals.first.timeout(const Duration(seconds: 10));
      await first.stop();
      await second.stop();
      try {
        await segment(3);
      } on IOException {
        // The local server breaks the response off.
      }
      final report = await fatal;
      expect(report.token, source.token);
      expect(report.message, isNotEmpty);
    });
  });

  test('by default the engine\'s debug events stay in its isolate', () async {
    final source = await engine.prepare(request(PlaybackMode.btr));
    await _get(source.video, range: 'bytes=0-${video.bytes.length - 1}');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(log.events.where((event) => event.cat == LogCategory.engine && event.level == LogLevel.debug), isEmpty);
  });

  // BiliFast's own startup and seek speed-ups, as the app runs them.
  group('startup and seek', () {
    late IsolatePlaybackEngine fast;

    setUp(() async {
      fast = await IsolatePlaybackEngine.start(
        transportFactory: _ioTransport,
        options: EngineOptions(
          nodeMode: CustomNodes([
            NodeAddress('127.0.0.1', port: first.port),
            NodeAddress('127.0.0.1', port: second.port),
          ]),
          policy: MediaURLPolicy.any,
          config: const RipperConfig(
            fixedConcurrency: 8,
            pieceRounds: 2,
            firstByteTimeoutMs: 2000,
            primeStart: true,
            streamAdopted: true,
            seekBurst: true,
            audioFirst: true,
          ),
          statsInterval: const Duration(milliseconds: 200),
          forwardDebugLogs: true,
        ),
      );
    });

    tearDown(() => fast.dispose());

    Iterable<LogEvent> named(String msg) =>
        log.events.where((event) => event.cat == LogCategory.engine && event.msg == msg);
    int done(String msg) => named(msg).where((event) => event.f['outcome'] == const LogString('done')).length;

    test('prepare primes both tracks at the start position, and the player\'s read takes it over', () async {
      final wanted = request(PlaybackMode.btr);
      final source = await fast.prepare(
        PlaybackRequest(choice: wanted.choice, mode: wanted.mode, mediaHeaders: wanted.mediaHeaders, startSeconds: 4.5),
      );
      expect(await _eventually(() => done('prime') == 2), isTrue);
      final primes = named('prime').toList();
      expect(primes.map((event) => event.f['track']).toSet(), {const LogString('video'), const LogString('audio')});
      expect(primes.every((event) => event.f['segment'] == const LogInt(2)), isTrue, reason: '4.5 s is in segment 2');
      final start = video.index.end + 1 + 2 * _segmentBytes;
      final range = '$start-${start + _segmentBytes - 1}';
      final segment = await _get(source.video, range: 'bytes=$range');
      expect(segment.body, Uint8List.sublistView(video.bytes, start, start + _segmentBytes));
      expect(
        await _eventually(
          () => named('read').any(
            (event) =>
                event.f['range'] == LogString(range) &&
                (event.f['source'] == const LogString('memory') || event.f['source'] == const LogString('prime')),
          ),
        ),
        isTrue,
        reason: 'the primed segment came from memory',
      );
    });

    test('a hint starts both tracks where the finger rests', () async {
      final source = await fast.prepare(request(PlaybackMode.btr));
      fast.hint(source.token, 9);
      expect(await _eventually(() => done('hint') == 2), isTrue);
      expect(named('hint').every((event) => event.f['segment'] == const LogInt(4)), isTrue);
    });

    test('preconnect opens a connection to every node of the playurl', () async {
      final before = (first: first.requests, second: second.requests);
      fast.preconnect([request(PlaybackMode.btr).choice.video.baseURL]);
      expect(await _eventually(() => named('preconnect').isNotEmpty), isTrue);
      final event = named('preconnect').single;
      expect(event.f['nodes'], const LogInt(2));
      expect(event.f['answered'], const LogInt(2));
      expect(first.requests, before.first + 1);
      expect(second.requests, before.second + 1);
    });

    test('preconnect after setNodeMode warms only the new mode\'s nodes', () async {
      final before = (first: first.requests, second: second.requests);
      // Another host name, so the playurl's own 127.0.0.1 address is out of the mode too.
      fast.setNodeMode(CustomNodes([NodeAddress('localhost', port: second.port)]));
      fast.preconnect([request(PlaybackMode.btr).choice.video.baseURL]);
      expect(await _eventually(() => named('preconnect').isNotEmpty), isTrue);
      final event = named('preconnect').single;
      expect(event.f['nodes'], const LogInt(1));
      expect(event.f['answered'], const LogInt(1));
      expect(first.requests, before.first, reason: 'the old mode\'s other node is left cold');
      expect(second.requests, before.second + 1);
    });

    test('the engine\'s debug events reach this isolate when asked', () async {
      final source = await fast.prepare(request(PlaybackMode.btr));
      await _get(source.video, range: 'bytes=0-${video.bytes.length - 1}');
      expect(await _eventually(() => named('piece').any((event) => event.level == LogLevel.debug)), isTrue);
    });
  });

  // 竖屏's next video, loaded while another plays (PlaybackRequest.warm), and promoted when it opens.
  group('warm', () {
    late IsolatePlaybackEngine warmed;

    setUp(() async {
      warmed = await IsolatePlaybackEngine.start(
        transportFactory: _ioTransport,
        options: EngineOptions(
          nodeMode: CustomNodes([
            NodeAddress('127.0.0.1', port: first.port),
            NodeAddress('127.0.0.1', port: second.port),
          ]),
          policy: MediaURLPolicy.any,
          config: const RipperConfig(
            fixedConcurrency: 8,
            pieceRounds: 2,
            firstByteTimeoutMs: 2000,
            primeStart: true,
            prefetchOnPrime: true,
            streamAdopted: true,
          ),
          statsInterval: const Duration(milliseconds: 100),
          forwardDebugLogs: true,
        ),
      );
    });

    tearDown(() => warmed.dispose());

    Iterable<LogEvent> named(String msg) =>
        log.events.where((event) => event.cat == LogCategory.engine && event.msg == msg);
    int primed() => named('prime').where((event) => event.f['outcome'] == const LogString('done')).length;

    PlaybackRequest warmOf(PlaybackRequest plain, {double start = 0}) => PlaybackRequest(
      choice: plain.choice,
      mode: plain.mode,
      mediaHeaders: plain.mediaHeaders,
      startSeconds: start,
      warm: true,
    );

    test(
      'the playback on screen keeps the stats and its speed while the next one primes warm; promoted, they are its',
      () async {
        final snapshots = <EngineSnapshot>[];
        final subscription = warmed.stats.listen(snapshots.add);
        addTearDown(subscription.cancel);
        final playing = await warmed.prepare(request(PlaybackMode.btr));
        expect(playing.warm, isNull);
        expect(await _eventually(() => primed() == 2), isTrue);
        await _get(playing.video, range: 'bytes=0-${video.bytes.length - 1}');
        expect(await _eventually(() => snapshots.any((snapshot) => snapshot.deliveredBytes > 0)), isTrue);
        // The bytes of the read above leave the speed.
        await Future<void>.delayed(const Duration(milliseconds: 300));

        final count = snapshots.length;
        final next = await warmed.prepare(warmOf(request(PlaybackMode.btr), start: 4.5));
        expect(next.warm, (segmentBytes: _segmentBytes, primed: true));
        expect(await _eventually(() => primed() == 4), isTrue);
        final warmPrimes = named('prime').skip(2);
        expect(warmPrimes.every((event) => event.f['warm'] == const LogBool(true)), isTrue);
        expect(
          warmPrimes.every((event) => event.f['segment'] == const LogInt(2)),
          isTrue,
          reason: '4.5 s is in segment 2',
        );
        await Future<void>.delayed(const Duration(milliseconds: 400));
        final meanwhile = snapshots.skip(count).toList();
        expect(meanwhile, isNotEmpty);
        expect(meanwhile.every((snapshot) => snapshot.token == playing.token), isTrue);
        expect(
          meanwhile.every((snapshot) => snapshot.downloadBps == 0),
          isTrue,
          reason: 'the warm primes are not the playback\'s speed',
        );

        warmed
          ..promote(next.token, startSeconds: 4.5)
          ..promote(next.token, startSeconds: 4.5)
          ..promote(playing.token, startSeconds: 0);
        await warmed.release(playing.token);
        expect(await _eventually(() => snapshots.last.token == next.token), isTrue);
        expect(await _eventually(() => named('promoted').isNotEmpty), isTrue);
        final start = video.index.end + 1 + 2 * _segmentBytes;
        final range = '$start-${start + _segmentBytes - 1}';
        final segment = await _get(next.video, range: 'bytes=$range');
        expect(segment.body, Uint8List.sublistView(video.bytes, start, start + _segmentBytes));
        expect(
          await _eventually(
            () => named('read')
                .any((event) => event.f['range'] == LogString(range) && event.f['source'] == const LogString('memory')),
          ),
          isTrue,
          reason: 'the warm prime served the read',
        );
        expect(named('promoted'), hasLength(1), reason: 'only a warm source is promoted, once');
      },
    );

    test('a start segment over the limit is not primed warm; promoted, it is primed there as any playback', () async {
      final big = _mp4(seed: 5, segments: 2, segmentBytes: PlaybackRequest.warmPrimeMaxBytes + 1024);
      first.files['/upgcxcode/big.m4s'] = big.bytes;
      final plain = request(PlaybackMode.btr);
      final next = await warmed.prepare(
        warmOf(
          PlaybackRequest(
            choice: TrackChoice(
              video: _stream(first, '/upgcxcode/big.m4s', big, id: 120, codecs: 'avc1.640033'),
              audio: plain.choice.audio,
            ),
            mode: PlaybackMode.btr,
            mediaHeaders: plain.mediaHeaders,
          ),
        ),
      );
      expect(next.warm, (segmentBytes: PlaybackRequest.warmPrimeMaxBytes + 1024, primed: false));
      await warmed.primed(next.token).timeout(const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(named('prime'), isEmpty);

      warmed.promote(next.token, startSeconds: 0);
      expect(await _eventually(() => primed() == 2, seconds: 10), isTrue);
      expect(
        named('prime').every((event) => event.f['warm'] == null),
        isTrue,
        reason: 'primed as an ordinary playback',
      );
    });
  });

  // The controller's quality switch loads a second playback only once its start is in (PlaybackEngine.primed).
  group('primed', () {
    late IsolatePlaybackEngine primer;
    late Completer<void> gate;
    const closed = RipperError(RipperErrorKind.closed);

    setUp(() async {
      primer = await IsolatePlaybackEngine.start(
        transportFactory: _ioTransport,
        options: EngineOptions(
          nodeMode: CustomNodes([
            NodeAddress('127.0.0.1', port: first.port),
            NodeAddress('127.0.0.1', port: second.port),
          ]),
          policy: MediaURLPolicy.any,
          config: const RipperConfig(fixedConcurrency: 8, pieceRounds: 2, firstByteTimeoutMs: 2000, primeStart: true),
          statsInterval: const Duration(milliseconds: 200),
        ),
      );
      // Headers pass; media requests wait until the test opens the gate.
      first.mediaFrom = second.mediaFrom = video.index.end + 1;
      gate = first.hold = second.hold = Completer<void>();
    });

    tearDown(() async {
      if (!gate.isCompleted) gate.complete();
      await primer.dispose();
    });

    PlaybackRequest at(double seconds, {PlaybackMode mode = PlaybackMode.btr}) {
      final plain = request(mode);
      return PlaybackRequest(choice: plain.choice, mode: mode, mediaHeaders: plain.mediaHeaders, startSeconds: seconds);
    }

    /// [future] is still waiting a moment from now.
    Future<bool> pending(Future<void> future) async {
      var ended = false;
      unawaited(future.then((_) => ended = true, onError: (Object _) => ended = true));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      return !ended;
    }

    test('completes once both tracks\' start primes are in', () async {
      final source = await primer.prepare(at(4.5));
      final primed = primer.primed(source.token);
      expect(await _eventually(() => first.mediaRequests + second.mediaRequests >= 2), isTrue);
      expect(await pending(primed), isTrue, reason: 'the CDN holds both primes');
      first.hold = second.hold = null;
      gate.complete();
      await primed.timeout(const Duration(seconds: 5));
      bool done(LogEvent event) => event.msg == 'prime' && event.f['outcome'] == const LogString('done');
      expect(await _eventually(() => log.events.where(done).length == 2), isTrue);
    });

    test('fails closed on a release before or during the wait, and for a token never prepared', () async {
      await expectLater(primer.primed('unknown'), throwsA(closed));
      final source = await primer.prepare(at(4.5));
      final primed = primer.primed(source.token);
      expect(await pending(primed), isTrue);
      await primer.release(source.token);
      await expectLater(primed.timeout(const Duration(seconds: 2)), throwsA(closed));
      await expectLater(primer.primed(source.token), throwsA(closed));
    });

    test('completes at once with priming off, for 直连 and for a 离线缓存 part; released, they fail closed', () async {
      final folder = Directory.systemTemp.createTempSync('primed_');
      addTearDown(() => folder.deleteSync(recursive: true));
      final videoPath = '${folder.path}${Platform.pathSeparator}v.m4s';
      final audioPath = '${folder.path}${Platform.pathSeparator}a.m4s';
      File(videoPath).writeAsBytesSync(video.bytes);
      File(audioPath).writeAsBytesSync(audio.bytes);
      final choice = request(PlaybackMode.btr).choice;

      // The shared engine runs without primeStart; the gate holds every media request.
      final sources = [
        await engine.prepare(at(4.5)),
        await engine.prepare(at(4.5, mode: PlaybackMode.direct)),
        await engine.prepareLocal(
          LocalPlaybackRequest(
            video: choice.video.withoutAddresses(),
            audio: choice.audio.withoutAddresses(),
            videoPath: videoPath,
            audioPath: audioPath,
          ),
        ),
      ];
      expect(sources.map((source) => source.mode), [PlaybackMode.btr, PlaybackMode.direct, PlaybackMode.local]);
      for (final source in sources) {
        await engine.primed(source.token).timeout(const Duration(seconds: 2));
      }
      for (final source in sources) {
        await engine.release(source.token);
        await expectLater(engine.primed(source.token), throwsA(closed), reason: source.mode.name);
      }
    });
  });

  // 3.0×: fast.mp4, a plain MP4 over the playback's own segments, built here by the stand-in format.
  group('prepareFast', () {
    late IsolatePlaybackEngine fast;

    Future<IsolatePlaybackEngine> start({
      double aheadSeconds = 45,
      bool debugLogs = false,
      RangeTransport Function() transport = _ioTransport,
    }) => IsolatePlaybackEngine.start(
      transportFactory: transport,
      options: EngineOptions(
        nodeMode: CustomNodes([
          NodeAddress('127.0.0.1', port: first.port),
          NodeAddress('127.0.0.1', port: second.port),
        ]),
        policy: MediaURLPolicy.any,
        config: RipperConfig(
          fixedConcurrency: 8,
          pieceRounds: 2,
          firstByteTimeoutMs: 2000,
          prefetchAheadSeconds: aheadSeconds,
        ),
        statsInterval: const Duration(milliseconds: 200),
        forwardDebugLogs: debugLogs,
        flatFormat: fakeFlatFormat,
      ),
    );

    setUp(() async {
      fast = await start();
      first.mediaFrom = second.mediaFrom = video.index.end + 1;
    });

    tearDown(() => fast.dispose());

    Iterable<LogEvent> named(String msg) =>
        log.events.where((event) => event.cat == LogCategory.engine && event.msg == msg);

    Uint8List flat() => flatBytes(
      fakeLayoutOf(video: video.bytes, videoIndex: video.index, audio: audio.bytes, audioIndex: audio.index),
      video: video.bytes,
      audio: audio.bytes,
    );

    Matcher throwsKind(PlaybackErrorKind kind) =>
        throwsA(isA<PlaybackError>().having((error) => error.kind, 'kind', kind));

    test(
      'BTR: fast.mp4 is the layout\'s head and both tracks\' segments, byte-exact; asked again, the same address',
      () async {
        final source = await fast.prepare(request(PlaybackMode.btr));
        final address = await fast.prepareFast(source.token);
        expect(address.host, '127.0.0.1');
        expect(address.path, '/${source.token}/fast.mp4');
        expect(await fast.prepareFast(source.token), address);
        final expected = flat();
        final whole = await _get(address);
        expect(whole.status, 200);
        expect(whole.body, expected);
        final part = ByteRange(1000, 700000);
        final partial = await _get(address, range: part.headerValue);
        expect(partial.status, 206);
        expect(partial.body, Uint8List.sublistView(expected, part.start, part.end + 1));

        expect(await _eventually(() => named('fast index').isNotEmpty), isTrue);
        final event = named('fast index').single;
        expect(event.f['mode'], const LogString('btr'));
        expect(event.f['segments'], const LogInt(2 * _segments));
        expect(event.f['fetched'], const LogInt(2 * _segments));
        expect(event.f['cached'], const LogInt(0));
        expect(event.f['reused'], const LogInt(0));
        // Each track's first segment is read whole, for the openings kept in memory.
        expect(event.f['headBytes'], const LogInt(2 * (_segmentBytes + (_segments - 1) * 8192)));
        expect(
          (await _get(source.video, range: 'bytes=0-${video.bytes.length - 1}')).body,
          video.bytes,
          reason: 'the playlists\' media beside it is unchanged',
        );

        await fast.release(source.token);
        expect((await _get(address)).status, 404);
      },
    );

    test('asks that overlap share one build', () async {
      final source = await fast.prepare(request(PlaybackMode.btr));
      final gate = first.hold = second.hold = Completer<void>();
      final asks = [fast.prepareFast(source.token), fast.prepareFast(source.token)];
      expect(await _eventually(() => first.mediaRequests + second.mediaRequests > 0), isTrue);
      first.hold = second.hold = null;
      gate.complete();
      final addresses = await Future.wait(asks);
      expect(addresses[1], addresses[0]);
      expect(await _eventually(() => named('fast index').isNotEmpty), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(named('fast index'), hasLength(1));
    });

    test('a release during the build fails it as closed, as does a token never prepared; no warning for it', () async {
      await fast.dispose();
      fast = await start(debugLogs: true);
      await expectLater(fast.prepareFast('unknown'), throwsA(const RipperError(RipperErrorKind.closed)));
      final source = await fast.prepare(request(PlaybackMode.btr));
      final gate = first.hold = second.hold = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final failed = expectLater(fast.prepareFast(source.token), throwsA(const RipperError(RipperErrorKind.closed)));
      expect(await _eventually(() => first.mediaRequests + second.mediaRequests > 0), isTrue);
      await fast.release(source.token);
      await failed;
      first.hold = second.hold = null;
      gate.complete();
      await expectLater(fast.prepareFast(source.token), throwsA(const RipperError(RipperErrorKind.closed)));
      expect(await _eventually(() => named('fast index dropped').isNotEmpty), isTrue);
      expect(named('fast index dropped').single.level, LogLevel.debug);
      expect(named('fast index failed'), isEmpty);
    });

    test('a moof it can\'t use fails as noSidx, and a later ask builds again', () async {
      final source = await fast.prepare(request(PlaybackMode.btr));
      final start = video.index.end + 1 + 2 * _segmentBytes;
      final original = video.bytes[start];
      video.bytes[start] = fakeUnusable;
      await expectLater(fast.prepareFast(source.token), throwsKind(PlaybackErrorKind.noSidx));
      video.bytes[start] = original;
      final address = await fast.prepareFast(source.token);
      expect((await _get(address)).body, flat());
      expect(await _eventually(() => named('fast index').isNotEmpty), isTrue);
      expect(named('fast index failed'), hasLength(1));
    });

    test('heads the CDN refuses fail as noSource', () async {
      final source = await fast.prepare(request(PlaybackMode.btr));
      first.refuseMedia = second.refuseMedia = true;
      await expectLater(fast.prepareFast(source.token), throwsKind(PlaybackErrorKind.noSource));
    });

    test('direct: fast.mp4 reads from the address that answered', () async {
      final source = await fast.prepare(request(PlaybackMode.direct));
      final address = await fast.prepareFast(source.token);
      expect(address.host, '127.0.0.1');
      expect(address.path, '/${source.token}/fast.mp4');
      final expected = flat();
      expect((await _get(address)).body, expected);
      final part = ByteRange(5000, 900000);
      expect(
        (await _get(address, range: part.headerValue)).body,
        Uint8List.sublistView(expected, part.start, part.end + 1),
      );
      expect(first.mediaRequests, greaterThanOrEqualTo(4 * _segments), reason: 'the heads, then the segments');
      expect(second.mediaRequests, 0, reason: 'only the address that answered');
      expect(await _eventually(() => named('fast index').isNotEmpty), isTrue);
      expect(named('fast index').single.f['mode'], const LogString('direct'));
    });

    test('direct: reads keep within the look-ahead of the playhead the app reports', () async {
      await fast.dispose();
      fast = await start(aheadSeconds: 3);
      final source = await fast.prepare(request(PlaybackMode.direct));
      final address = await fast.prepareFast(source.token);
      fast.updatePlayhead(source.token, seconds: 0, rate: 1);
      // Commands are handled in order, so the report was applied once this answer is in.
      expect(await fast.ensureServing(), isFalse);
      final heads = first.mediaRequests;
      final reading = _get(address);
      // Segments are 2 s long: both tracks' at 0 s and 2 s are within 3 s; those at 4 s wait. Those at 0 s come from
      // the openings the index kept, with no request.
      expect(await _eventually(() => first.mediaRequests == heads + 2), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(first.mediaRequests, heads + 2);
      fast.updatePlayhead(source.token, seconds: 10, rate: 1);
      expect((await reading).body, flat());
      expect(first.mediaRequests, heads + 2 * _segments - 2);
    });

    // 3.0× before anyone picks it: the heads are read while 1× plays, and kept per file across tokens.
    group('warmFast', () {
      LogEvent single(String msg) => named(msg).single;

      void expectNoAddress(Iterable<LogEvent> events) {
        for (final event in events) {
          for (final value in event.f.values) {
            expect('$value', isNot(anyOf(contains('127.0.0.1'), contains('deadline'), contains('upgcxcode'))));
          }
        }
      }

      test(
        'a later token over refreshed addresses reuses every head the warm read, and no address is logged',
        () async {
          await fast.warmFast(request(PlaybackMode.btr));
          expect(await _eventually(() => named('fast warm').isNotEmpty), isTrue);
          final warm = single('fast warm');
          expect(warm.f['through'], const LogString('own'));
          expect(warm.f['segments'], const LogInt(2 * _segments));
          expect(warm.f['fetched'], const LogInt(2 * _segments));
          expect(warm.f['reused'], const LogInt(0));
          expect(warm.f['headBytes'], const LogInt(2 * (_segmentBytes + (_segments - 1) * 8192)));

          final source = await fast.prepare(request(PlaybackMode.btr, signed: true));
          final address = await fast.prepareFast(source.token);
          expect(await _eventually(() => named('fast index').isNotEmpty), isTrue);
          final index = single('fast index');
          expect(index.f['reused'], const LogInt(2 * _segments));
          expect(index.f['fetched'], const LogInt(0));
          expect(index.f['headBytes'], const LogInt(0));
          expect((await _get(address)).body, flat());

          await fast.release(source.token);
          await fast.warmFast(request(PlaybackMode.btr));
          expect(await _eventually(() => named('fast warm').length == 2), isTrue);
          expect(named('fast warm').last.f['fetched'], const LogInt(0), reason: 'kept past the release');
          expectNoAddress(log.events.where((event) => event.msg.startsWith('fast')));
        },
      );

      test('on its own session it reads as many heads at once as a build, and no more; its start is logged', () async {
        await fast.dispose();
        fast = await start(transport: _wideTransport);
        const segments = FlatSource.concurrency;
        video = _mp4(seed: 7, segments: segments);
        audio = _mp4(seed: 11, segments: segments);
        for (final node in [first, second]) {
          node.files['/upgcxcode/v.m4s'] = video.bytes;
          node.files['/upgcxcode/a.m4s'] = audio.bytes;
          node.mediaFrom = video.index.end + 1;
        }
        final gate = first.hold = second.hold = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        int reading() => first.mediaRequests + second.mediaRequests;
        final warming = fast.warmFast(request(PlaybackMode.btr));
        expect(await _eventually(() => reading() == FlatSource.concurrency), isTrue, reason: '${reading()}');
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(reading(), FlatSource.concurrency);
        first.hold = second.hold = null;
        gate.complete();
        await warming;
        expect(await _eventually(() => named('fast warm').isNotEmpty), isTrue);
        final started = single('fast warm start');
        expect(started.f['mode'], const LogString('btr'));
        expect(started.f['through'], const LogString('own'));
        expect(started.f['segments'], const LogInt(2 * segments));
        expect(single('fast warm').f['fetched'], const LogInt(2 * segments));
      });

      test(
        'through a playback of the same files, it reads with the playback\'s session and the build reuses them',
        () async {
          final source = await fast.prepare(request(PlaybackMode.btr));
          await fast.warmFast(request(PlaybackMode.btr, signed: true));
          expect(await _eventually(() => named('fast warm').isNotEmpty), isTrue);
          expect(single('fast warm').f['through'], const LogString('playback'));
          expect(single('fast warm start').f['through'], const LogString('playback'));
          await fast.prepareFast(source.token);
          expect(await _eventually(() => named('fast index').isNotEmpty), isTrue);
          expect(single('fast index').f['fetched'], const LogInt(0));
        },
      );

      test('a newer warm replaces one still running and cancelWarmFast stops one: both fail closed', () async {
        await fast.dispose();
        fast = await start(debugLogs: true);
        final gate = first.hold = second.hold = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        const closed = RipperError(RipperErrorKind.closed);
        final replaced = expectLater(fast.warmFast(request(PlaybackMode.btr)), throwsA(closed));
        expect(await _eventually(() => first.mediaRequests + second.mediaRequests > 0), isTrue);
        final cancelled = expectLater(fast.warmFast(request(PlaybackMode.btr)), throwsA(closed));
        await replaced;
        fast.cancelWarmFast();
        await cancelled;
        first.hold = second.hold = null;
        gate.complete();
        expect(await _eventually(() => named('fast warm dropped').length == 2), isTrue);
        expect(named('fast warm dropped').map((event) => event.f['reason']), const [
          LogString('replaced'),
          LogString('cancelled'),
        ]);
        expect(named('fast warm failed'), isEmpty);

        await fast.warmFast(request(PlaybackMode.btr));
        expect(await _eventually(() => named('fast warm').isNotEmpty), isTrue);
      });

      test('a prepareFast over the same files takes over a warm still running', () async {
        await fast.dispose();
        fast = await start(debugLogs: true);
        final gate = first.hold = second.hold = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final warming = expectLater(
          fast.warmFast(request(PlaybackMode.btr)),
          throwsA(const RipperError(RipperErrorKind.closed)),
        );
        expect(await _eventually(() => first.mediaRequests + second.mediaRequests > 0), isTrue);
        final source = await fast.prepare(request(PlaybackMode.btr));
        final building = fast.prepareFast(source.token);
        await warming;
        first.hold = second.hold = null;
        gate.complete();
        expect((await _get(await building)).body, flat());
        expect(await _eventually(() => named('fast index').isNotEmpty), isTrue);
        final index = single('fast index');
        expect(
          (index.f['reused']! as LogInt).value + (index.f['fetched']! as LogInt).value,
          2 * _segments,
          reason: 'one head each, whoever read it',
        );
        final dropped = single('fast warm dropped');
        expect(dropped.f['reason'], const LogString('prepare'));
        expect(dropped.f['through'], const LogString('own'));
        expect(dropped.f['kept'], isA<LogInt>(), reason: 'it was reading heads');
      });

      test('beside a build of the same files it reads nothing, and ends with the build', () async {
        final source = await fast.prepare(request(PlaybackMode.btr));
        final gate = first.hold = second.hold = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        int reading() => first.mediaRequests + second.mediaRequests;
        final building = fast.prepareFast(source.token);
        expect(await _eventually(() => reading() > 0), isTrue);
        var warmed = false;
        final warming = fast.warmFast(request(PlaybackMode.btr)).then((_) => warmed = true);
        // Commands are handled in order, so the warm has started once this answer is in.
        expect(await fast.ensureServing(), isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(warmed, isFalse, reason: 'it ends with the build');
        first.hold = second.hold = null;
        gate.complete();
        final address = await building;
        await warming;
        expect(reading(), 2 * _segments, reason: 'each head read once, by the build');
        expect(await _eventually(() => named('fast index').isNotEmpty && named('fast warm').isNotEmpty), isTrue);
        final index = single('fast index');
        expect(index.f['fetched'], const LogInt(2 * _segments));
        expect(index.f['reused'], const LogInt(0));
        final warm = single('fast warm');
        expect(warm.f['mode'], const LogString('btr'));
        expect(warm.f['through'], const LogString('build'));
        expect(named('fast warm start'), isEmpty);
        expect((await _get(address)).body, flat());
        expectNoAddress(log.events.where((event) => event.msg.startsWith('fast')));
      });

      test('after a build of the same files it finds every head kept and reads nothing', () async {
        final source = await fast.prepare(request(PlaybackMode.btr));
        await fast.prepareFast(source.token);
        int reading() => first.mediaRequests + second.mediaRequests;
        final heads = reading();
        await fast.warmFast(request(PlaybackMode.btr));
        expect(reading(), heads);
        expect(await _eventually(() => named('fast warm').isNotEmpty), isTrue);
        final warm = single('fast warm');
        expect(warm.f['through'], const LogString('playback'));
        expect(warm.f['reused'], const LogInt(2 * _segments));
        expect(warm.f['fetched'], const LogInt(0));
        expect(warm.f['headBytes'], const LogInt(0));
      });

      test('a build that fails ends the warm waiting on it as kept: the failure is the build\'s to log', () async {
        final source = await fast.prepare(request(PlaybackMode.btr));
        final gate = first.hold = second.hold = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        first.refuseMedia = second.refuseMedia = true;
        final building = expectLater(fast.prepareFast(source.token), throwsKind(PlaybackErrorKind.noSource));
        expect(await _eventually(() => first.mediaRequests + second.mediaRequests > 0), isTrue);
        final warming = fast.warmFast(request(PlaybackMode.btr));
        expect(await fast.ensureServing(), isFalse);
        first.hold = second.hold = null;
        gate.complete();
        await building;
        await warming;
        expect(await _eventually(() => named('fast warm').isNotEmpty), isTrue);
        expect(single('fast warm').f['through'], const LogString('build'));
        expect(named('fast warm failed'), isEmpty);
        expect(named('fast index failed'), hasLength(1));
      });

      test('waiting on a build, a newer warm replaces it and cancelWarmFast stops it; the build goes on', () async {
        await fast.dispose();
        fast = await start(debugLogs: true);
        final source = await fast.prepare(request(PlaybackMode.btr));
        final gate = first.hold = second.hold = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        int reading() => first.mediaRequests + second.mediaRequests;
        final building = fast.prepareFast(source.token);
        expect(await _eventually(() => reading() > 0), isTrue);
        const closed = RipperError(RipperErrorKind.closed);
        final replaced = expectLater(fast.warmFast(request(PlaybackMode.btr)), throwsA(closed));
        final cancelled = expectLater(fast.warmFast(request(PlaybackMode.btr)), throwsA(closed));
        await replaced;
        fast.cancelWarmFast();
        await cancelled;
        first.hold = second.hold = null;
        gate.complete();
        final address = await building;
        expect(reading(), 2 * _segments);
        expect((await _get(address)).body, flat());
        expect(await _eventually(() => named('fast warm dropped').length == 2), isTrue);
        expect(named('fast warm dropped').map((event) => event.f['reason']), const [
          LogString('replaced'),
          LogString('cancelled'),
        ]);
        expect(named('fast warm dropped').map((event) => event.f['through']), everyElement(const LogString('build')));
        expect(named('fast warm'), isEmpty);
      });

      for (final mode in [PlaybackMode.btr, PlaybackMode.direct]) {
        test('${mode.name}: the release of the playback whose build it waits on drops it as released', () async {
          await fast.dispose();
          fast = await start(debugLogs: true);
          final source = await fast.prepare(request(mode));
          final gate = first.hold = second.hold = Completer<void>();
          addTearDown(() {
            if (!gate.isCompleted) gate.complete();
          });
          const closed = RipperError(RipperErrorKind.closed);
          final building = expectLater(fast.prepareFast(source.token), throwsA(closed));
          expect(await _eventually(() => first.mediaRequests + second.mediaRequests > 0), isTrue);
          final warming = expectLater(fast.warmFast(request(mode)), throwsA(closed));
          expect(await fast.ensureServing(), isFalse);
          await fast.release(source.token);
          await building;
          await warming;
          first.hold = second.hold = null;
          gate.complete();
          expect(await _eventually(() => named('fast warm dropped').isNotEmpty), isTrue);
          final dropped = single('fast warm dropped');
          expect(dropped.f['reason'], const LogString('released'));
          expect(dropped.f['through'], const LogString('build'));
          expect(dropped.f['mode'], LogString(mode.name));
        });
      }

      test('the release of the playback it reads through drops it as released', () async {
        await fast.dispose();
        fast = await start(debugLogs: true);
        final source = await fast.prepare(request(PlaybackMode.btr));
        final gate = first.hold = second.hold = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final warming = expectLater(
          fast.warmFast(request(PlaybackMode.btr, signed: true)),
          throwsA(const RipperError(RipperErrorKind.closed)),
        );
        expect(await _eventually(() => first.mediaRequests + second.mediaRequests > 0), isTrue);
        await fast.release(source.token);
        await warming;
        first.hold = second.hold = null;
        gate.complete();
        expect(await _eventually(() => named('fast warm dropped').isNotEmpty), isTrue);
        final dropped = single('fast warm dropped');
        expect(dropped.f['reason'], const LogString('released'));
        expect(dropped.f['through'], const LogString('playback'));
      });

      test('the engine\'s end drops it as disposed', () async {
        await fast.dispose();
        fast = await start(debugLogs: true);
        final gate = first.hold = second.hold = Completer<void>();
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        final warming = expectLater(
          fast.warmFast(request(PlaybackMode.btr)),
          throwsA(const RipperError(RipperErrorKind.closed)),
        );
        expect(await _eventually(() => first.mediaRequests + second.mediaRequests > 0), isTrue);
        await fast.dispose();
        await warming;
        expect(await _eventually(() => named('fast warm dropped').isNotEmpty), isTrue);
        expect(single('fast warm dropped').f['reason'], const LogString('disposed'));
      });

      test('heads the CDN refuses fail the warm as noSource, logged without the transport\'s text', () async {
        first.refuseMedia = second.refuseMedia = true;
        await expectLater(fast.warmFast(request(PlaybackMode.btr)), throwsKind(PlaybackErrorKind.noSource));
        expect(await _eventually(() => named('fast warm failed').isNotEmpty), isTrue);
        expect(single('fast warm failed').level, LogLevel.warn);
        expectNoAddress(named('fast warm failed'));
      });

      test('direct: the warm reads the heads from the address that answers, and the build reuses them', () async {
        await fast.warmFast(request(PlaybackMode.direct));
        expect(await _eventually(() => named('fast warm').isNotEmpty), isTrue);
        expect(single('fast warm').f['mode'], const LogString('direct'));
        final source = await fast.prepare(request(PlaybackMode.direct, signed: true));
        final address = await fast.prepareFast(source.token);
        expect(await _eventually(() => named('fast index').isNotEmpty), isTrue);
        expect(single('fast index').f['reused'], const LogInt(2 * _segments));
        expect((await _get(address)).body, flat());
      });
    });
  });
}

Future<bool> _eventually(bool Function() condition, {double seconds = 3}) async {
  final deadline = DateTime.now().add(Duration(milliseconds: (seconds * 1000).round()));
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return condition();
}

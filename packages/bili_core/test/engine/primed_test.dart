// RipperSession.primed (PlaybackEngine.primed's session side), and fast.mp4's reads over a primed start.

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:bili_core/api.dart';
import 'package:bili_core/dash_hls.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bili_core/src/engine/attempt.dart';
import 'package:bili_core/src/engine/flat_source.dart';
import 'package:test/test.dart';

import 'support/fake_flat.dart';
import 'support/sim_cdn.dart';

const _size = 4 * 1024 * 1024;
const _headerEnd = 1023;
const _segment = 262144;
const _node = 'upos-sz-mirrorcos.bilivideo.com';
const _audioUrl = 'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/3/a.m4s?deadline=9&os=cosbv';

/// Twelve 2-second segments of 256 KiB after a 1 KiB header, the same in both tracks' files.
final _all = [
  for (var index = 0; index < 12; index++)
    MediaSegment(
      index: index,
      range: ByteRange(_headerEnd + 1 + index * _segment, _headerEnd + (index + 1) * _segment),
      startTime: index * 2.0,
      duration: 2,
    ),
];

/// One node, no prefetch, no hurry: every byte is asked for once, by whoever asks first. Timeouts long enough that a
/// held request is never asked again.
final _config = TestEngine.config.copyWith(
  prefetchVideoBytes: 0,
  prefetchAudioBytes: 0,
  hurry: false,
  firstByteTimeoutMs: 10000,
  stallTimeoutMs: 10000,
  attemptTimeoutMs: 20000,
  hedgeDelayMs: 10000,
);

/// Records every request by file (`/v.m4s`, `/a.m4s`); a file's requests can be held or refused.
final class _Cdn implements RangeTransport {
  _Cdn(this.cdn);

  final SimCDN cdn;
  final requests = <({String file, ByteRange range})>[];
  final held = <String>{};
  final refused = <String>{};

  @override
  int? get connectionsPerHost => cdn.connectionsPerHost;

  @override
  String get name => 'files';

  @override
  void close() {}

  @override
  Future<TransportResponse> fetch(Uri url, ByteRange range, {CancelToken? cancel}) async {
    final file = url.path.substring(url.path.lastIndexOf('/'));
    requests.add((file: file, range: range));
    while (held.contains(file)) {
      await cancellableSleep(5, cancel);
    }
    if (refused.contains(file)) return TransportResponse(status: 403, headers: const {}, body: const Stream.empty());
    return cdn.fetch(url, range, cancel: cancel);
  }

  int requestedBytes(String file, ByteRange segment) {
    var sum = 0;
    for (final request in requests) {
      if (request.file != file) continue;
      final overlap = min(request.range.end, segment.end) - max<int>(request.range.start, segment.start) + 1;
      if (overlap > 0) sum += overlap;
    }
    return sum;
  }
}

RipperSession _session(RangeTransport transport, {RipperConfig? config}) {
  final session = RipperSession(
    sources: {
      TrackKind.video: (primary: TestEngine.primary, backups: const <String>[]),
      TrackKind.audio: (primary: _audioUrl, backups: const <String>[]),
    },
    mode: CustomNodes([NodeAddress(_node)]),
    config: config ?? _config,
    transport: transport,
    logger: Logger(session: 'test'),
  );
  for (final track in TrackKind.values) {
    session.setSegments(track, _all);
  }
  addTearDown(session.close);
  return session;
}

/// [future] is still waiting a moment from now.
Future<bool> _pending(Future<void> future) async {
  var ended = false;
  unawaited(future.then((_) => ended = true, onError: (Object _) => ended = true));
  await Future<void>.delayed(const Duration(milliseconds: 60));
  return !ended;
}

Future<void> _until(bool Function() condition) async {
  expect(await eventually(condition, seconds: 10), isTrue, reason: 'timed out waiting');
}

/// A wait that should end at once, or fail the test rather than hang it.
Future<void> _soon(Future<void> future) => future.timeout(const Duration(seconds: 2));

final _closed = throwsA(const RipperError(RipperErrorKind.closed));

Future<Uint8List> _collect(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

void main() {
  group('primed', () {
    test('completes only once both tracks\' start primes are in', () async {
      final cdn = _Cdn(SimCDN(size: _size))..held.add('/v.m4s');
      final session = _session(cdn);
      session
        ..prime(TrackKind.video, seconds: 4.5)
        ..prime(TrackKind.audio, seconds: 4.5);
      final primed = session.primed();
      await _until(() => session.isCached(TrackKind.audio, _all[2].range));
      expect(await _pending(primed), isTrue, reason: 'the video prime is held');
      cdn.held.clear();
      await _soon(primed);
      expect(session.isCached(TrackKind.video, _all[2].range), isTrue);
      expect(session.isCached(TrackKind.audio, _all[2].range), isTrue);
    });

    test('completes at once with nothing primed, or with the start already in', () async {
      final cdn = _Cdn(SimCDN(size: _size))..held.addAll({'/v.m4s', '/a.m4s'});
      await _soon(_session(cdn).primed());

      final open = _Cdn(SimCDN(size: _size));
      final session = _session(open);
      session
        ..prime(TrackKind.video, seconds: 0)
        ..prime(TrackKind.audio, seconds: 0);
      await _soon(session.primed());
      open.held.addAll({'/v.m4s', '/a.m4s'});
      session
        ..prime(TrackKind.video, seconds: 0)
        ..prime(TrackKind.audio, seconds: 0);
      await _soon(session.primed());
    });

    test('fails closed once the session closes, also while it waits', () async {
      final cdn = _Cdn(SimCDN(size: _size))..held.add('/v.m4s');
      final session = _session(cdn)..prime(TrackKind.video, seconds: 0);
      final waiting = session.primed();
      expect(await _pending(waiting), isTrue);
      session.close();
      await expectLater(waiting.timeout(const Duration(seconds: 2)), _closed);
      await expectLater(session.primed(), _closed);
    });

    test('completes when the prime fails: the load then waits on the network as any load', () async {
      final cdn = _Cdn(SimCDN(size: _size))..refused.add('/v.m4s');
      final session = _session(cdn, config: _config.copyWith(pieceRounds: 1));
      session.prime(TrackKind.video, seconds: 0);
      await _soon(session.primed());
      expect(session.isCached(TrackKind.video, _all[0].range), isFalse);
      expect(session.priming(TrackKind.video, _all[0].range), isFalse);
    });

    test('completes when setIdle or dropPrefetch drops the prime', () async {
      final cdn = _Cdn(SimCDN(size: _size))..held.addAll({'/v.m4s', '/a.m4s'});
      final idle = _session(cdn)
        ..prime(TrackKind.video, seconds: 20)
        ..prime(TrackKind.audio, seconds: 20)
        // Idle keeps only what is near the playhead: 20 s is past its 10 s.
        ..updatePlayhead(seconds: 0, rate: 1);
      final waiting = idle.primed();
      expect(await _pending(waiting), isTrue);
      idle.setIdle(true);
      await _soon(waiting);
      expect(idle.priming(TrackKind.video, _all[10].range), isFalse, reason: 'dropped, not downloaded');

      final covered = _session(cdn)
        ..prime(TrackKind.video, seconds: 0)
        ..prime(TrackKind.audio, seconds: 0);
      final dropped = covered.primed();
      expect(await _pending(dropped), isTrue);
      covered.dropPrefetch();
      await _soon(dropped);
    });

    test('a prime the player\'s read took over completes as its download ends', () async {
      final cdn = _Cdn(SimCDN(size: _size))..held.add('/v.m4s');
      final session = _session(cdn)..prime(TrackKind.video, seconds: 0);
      final primed = session.primed();
      final reading = _collect(session.read(TrackKind.video, _all[0].range));
      await _until(() => !session.priming(TrackKind.video, _all[0].range));
      expect(await _pending(primed), isTrue);
      cdn.held.clear();
      await _soon(primed);
      expect(await reading, Uint8List.sublistView(cdn.cdn.content, _all[0].range.start, _all[0].range.end + 1));
      expect(cdn.requestedBytes('/v.m4s', _all[0].range), _segment, reason: 'one download, the prime\'s');
    });
  });

  // The controller's switch above 2.0×: a second token primed at a second ahead, its fast.mp4 loaded there.
  group('fast.mp4 over a primed start', () {
    const primedAt = 10.5;
    final start = _all[5];

    PreparedPlayback playback(SimCDN cdn) {
      final headers = Uint8List.sublistView(cdn.content, 0, _headerEnd + 1);
      PreparedTrack track(int id) => PreparedTrack(
        stream: DashStream(
          id: id,
          baseURL: '',
          backupURLs: const [],
          bandwidth: 1000000,
          mimeType: id < 1000 ? 'video/mp4' : 'audio/mp4',
          codecs: id < 1000 ? 'avc1.640032' : 'mp4a.40.2',
          codecid: 7,
          width: 1920,
          height: 1080,
          frameRate: '30',
          initialization: ByteRange(0, 31),
          indexRange: ByteRange(32, _headerEnd),
        ),
        mediaUrl: '',
        headers: headers,
        totalSize: cdn.content.length,
        segments: _all,
      );
      return PreparedPlayback(video: track(80), audio: track(30280), rewroteHEV1: false, sourceEntry: 'avc1');
    }

    Future<FlatSource> build(RipperSession session, SimCDN cdn) => FlatSource.build(
      playback(cdn),
      SessionFlatReader(session),
      window: SessionFlatWindow(session),
      format: fakeFlatFormat,
    );

    /// As AVPlayer loads the file at the primed second: from 64 KiB before the video piece there (its reads start
    /// 64 KiB-aligned, so in the piece before), through the audio piece after it.
    ({ByteRange range, FlatPiece before}) loadAt(FlatSource source) {
      final pieces = source.layout.pieces;
      final at = pieces.indexWhere((piece) => piece.video && piece.segment == start);
      expect(pieces[at + 1].video, isFalse);
      expect(pieces[at + 1].segment, start);
      return (range: ByteRange(pieces[at].offset - 65536, pieces[at + 1].end - 1), before: pieces[at - 1]);
    }

    Uint8List expected(FlatSource source, SimCDN cdn, ByteRange range) => Uint8List.sublistView(
      flatBytes(source.layout, video: cdn.content, audio: cdn.content),
      range.start,
      range.end + 1,
    );

    test('a read over a primed start that is in takes it from the cache: one download a track', () async {
      final cdn = _Cdn(SimCDN(size: _size));
      final session = _session(cdn)
        ..prime(TrackKind.video, seconds: primedAt)
        ..prime(TrackKind.audio, seconds: primedAt);
      await _soon(session.primed());
      final source = await build(session, cdn.cdn);
      expect(source.cached, 2, reason: 'the primed segments\' heads came from the primes');
      final (:range, :before) = loadAt(source);
      expect(before.video, isFalse, reason: 'the piece before is audio from 2 s earlier');
      final asked = cdn.requests.length;

      expect(await _collect(source.read(range)), expected(source, cdn.cdn, range));
      expect(cdn.requestedBytes('/v.m4s', start.range), _segment, reason: 'video: the prime\'s download alone');
      expect(cdn.requestedBytes('/a.m4s', start.range), _segment, reason: 'audio: the prime\'s download alone');
      expect(
        cdn.requests
            .skip(asked)
            .every((request) => request.file == '/a.m4s' && before.segment.range.contains(request.range)),
        isTrue,
        reason: 'the read fetched only the piece before, which no prime covers',
      );
    });

    test('a read that comes while the prime is still downloading follows it: one download', () async {
      final cdn = _Cdn(SimCDN(size: _size));
      final session = _session(cdn);
      final source = await build(session, cdn.cdn);
      int asked(String file) => cdn.requestedBytes(file, start.range);
      final heads = (video: asked('/v.m4s'), audio: asked('/a.m4s'));
      cdn.held.add('/v.m4s');
      session
        ..prime(TrackKind.video, seconds: primedAt)
        ..prime(TrackKind.audio, seconds: primedAt);
      final (:range, before: _) = loadAt(source);

      final reading = _collect(source.read(range));
      // Only a read takes a prime out of the downloads under way without cancelling it.
      await _until(() => !session.priming(TrackKind.video, start.range));
      cdn.held.clear();
      expect(await reading, expected(source, cdn.cdn, range));
      await _soon(session.primed());
      expect(asked('/v.m4s') - heads.video, _segment, reason: 'one download, the prime\'s');
      expect(asked('/a.m4s') - heads.audio, _segment);
    });
  });
}

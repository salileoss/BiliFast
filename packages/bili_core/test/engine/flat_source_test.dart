import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:bili_core/api.dart';
import 'package:bili_core/dash_hls.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/local_http.dart';
import 'package:bili_core/shared.dart';
import 'package:bili_core/src/engine/connection_pool.dart';
import 'package:bili_core/src/engine/flat_source.dart';
import 'package:bili_core/src/engine/fragment_cache.dart';
import 'package:test/test.dart';

import '../dash_hls/fmp4_fixture.dart';
import 'support/fake_flat.dart';
import 'support/sim_cdn.dart';

const _headerBytes = 64;

/// A track's file: [_headerBytes] of headers, then segments whose first four bytes say how long their "moof" is.
Uint8List _file(int seed, List<int> sizes, List<int> moofs) {
  final random = Random(seed);
  final bytes = Uint8List(_headerBytes + sizes.fold(0, (sum, size) => sum + size));
  for (var index = 0; index < bytes.length; index++) {
    bytes[index] = random.nextInt(256);
  }
  var offset = _headerBytes;
  for (var index = 0; index < sizes.length; index++) {
    ByteData.sublistView(bytes).setUint32(offset, moofs[index]);
    offset += sizes[index];
  }
  return bytes;
}

List<MediaSegment> _segmentsOf(List<int> sizes) {
  var offset = _headerBytes;
  return [
    for (var index = 0; index < sizes.length; index++)
      MediaSegment(
        index: index,
        range: ByteRange(offset, (offset += sizes[index]) - 1),
        startTime: index * 5.0,
        duration: 5,
      ),
  ];
}

DashStream _stream(int id) => DashStream(
  id: id,
  baseURL: 'https://upos.invalid/$id.m4s',
  backupURLs: const [],
  bandwidth: 1000000,
  mimeType: id < 1000 ? 'video/mp4' : 'audio/mp4',
  codecs: id < 1000 ? 'avc1.640032' : 'mp4a.40.2',
  codecid: 7,
  width: 1920,
  height: 1080,
  frameRate: '30',
  initialization: ByteRange(0, 31),
  indexRange: ByteRange(32, _headerBytes - 1),
);

PreparedTrack _track(int id, Uint8List file, List<MediaSegment> segments, {int headerBytes = _headerBytes}) =>
    PreparedTrack(
      stream: _stream(id),
      mediaUrl: 'https://upos.invalid/$id.m4s',
      headers: Uint8List.sublistView(file, 0, headerBytes),
      totalSize: file.length,
      segments: segments,
    );

/// Records what the index asked of the format, with a moof length read from each segment's first four bytes.
final class _Format {
  final parsed = <({int length, SampleDefaults defaults})>[];
  FlatTrack? video;
  FlatTrack? audio;
  int? Function(Uint8List head)? moofEnd;

  /// Thrown by the layout, as [FlatMp4.build] throws for segments it can't lay out.
  Object? buildError;

  FlatFormat get format => FlatFormat(
    defaultsOf: (init) => SampleDefaults(duration: init.length),
    moofEnd: moofEnd ?? (head) => head.length < 4 ? null : ByteData.sublistView(head).getUint32(0),
    parse: (head, {defaults = SampleDefaults.none}) {
      parsed.add((length: head.length, defaults: defaults));
      return fakeParse(head, defaults: defaults);
    },
    build: ({required video, required audio}) {
      if (buildError case final error?) throw error;
      this.video = video;
      this.audio = audio;
      return fakeBuild(video: video, audio: audio);
    },
    slices: fakeSlices,
  );
}

/// One read of a slice: 1000-byte chunks, one per turn of the event loop, and none while paused.
final class _Read {
  _Read(this.file, this.slice) {
    controller = StreamController<List<int>>(
      onListen: () => unawaited(_pump()),
      onPause: () => paused = true,
      onResume: () {
        paused = false;
        _resumed?.complete();
        _resumed = null;
      },
      onCancel: () {
        cancelled = true;
        _resumed?.complete();
        _resumed = null;
      },
    );
  }

  final Uint8List file;
  final ByteRange slice;
  late final StreamController<List<int>> controller;
  bool paused = false;
  bool cancelled = false;
  Completer<void>? _resumed;

  Future<void> _pump() async {
    var position = slice.start;
    while (!cancelled && position <= slice.end) {
      if (paused) {
        await (_resumed = Completer<void>()).future;
        continue;
      }
      await Future<void>.delayed(Duration.zero);
      if (cancelled || paused) continue;
      final end = min(slice.end, position + 999);
      controller.add(Uint8List.sublistView(file, position, end + 1));
      position = end + 1;
    }
    if (!cancelled) await controller.close();
  }
}

final class _Reader implements FlatReader {
  _Reader(this.files);

  final Map<TrackKind, Uint8List> files;

  /// Segments (by track and index) answered without a request, as a session's cache answers them.
  final held = <(TrackKind, int)>{};

  /// Segments (by track and index) whose head read fails.
  final failures = <(TrackKind, int), Object>{};

  /// Head requests made.
  final heads = <(TrackKind, ByteRange)>[];

  /// While set, head requests wait for it.
  Completer<void>? gate;
  int running = 0;
  int peak = 0;
  final reads = <_Read>[];

  @override
  Future<({Uint8List bytes, bool fetched})> head(
    TrackKind track,
    MediaSegment segment,
    ByteRange range,
    CancelToken cancel,
  ) async {
    final bytes = Uint8List.sublistView(files[track]!, range.start, range.end + 1);
    if (held.contains((track, segment.index))) return (bytes: bytes, fetched: false);
    heads.add((track, range));
    running += 1;
    peak = max(peak, running);
    try {
      await cancel.guard(gate?.future ?? Future<void>.delayed(Duration.zero));
      if (failures[(track, segment.index)] case final error?) throw error;
      return (bytes: bytes, fetched: true);
    } finally {
      running -= 1;
    }
  }

  @override
  Stream<List<int>> read(TrackKind track, MediaSegment segment, ByteRange slice) {
    final read = _Read(files[track]!, slice);
    reads.add(read);
    return read.controller.stream;
  }
}

/// A playhead the test moves, [ahead] seconds of reach.
final class _Window implements FlatWindow {
  _Window(this.ahead);

  final double ahead;
  double playhead = 0;

  /// How often a read asked to be woken.
  int waits = 0;

  /// Where reads jumped to.
  final jumps = <double>[];
  Completer<void>? _moved;

  void advance(double seconds) {
    playhead = seconds;
    final moved = _moved;
    _moved = null;
    moved?.complete();
  }

  @override
  bool reaches(double seconds) => seconds - playhead <= ahead;

  @override
  void jumped(double seconds) {
    jumps.add(seconds);
    advance(seconds);
  }

  @override
  Future<void> get moved {
    waits += 1;
    return (_moved ??= Completer<void>()).future;
  }
}

Future<Uint8List> _collect(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

const _sync = 0x02000000;
const _nonSync = 0x01010000;

/// Bilibili-shaped tracks from the fmp4 fixture, for the real [FragmentIndex] and [FlatMp4]: video at 16000 with
/// samples of about 1 KB, so a segment runs past the first head read, its third segment two runs; audio at 44100.
/// [videoTfdt] turns each video fragment's tfdt from where its samples start; [secondMoof] puts video segment 1's
/// samples in two `moof`s.
({TrackFile video, TrackFile audio, List<List<Smp>> videoSamples, List<List<Smp>> audioSamples}) _bilibiliFiles({
  int Function(int index, int start)? videoTfdt,
  bool secondMoof = false,
}) {
  List<Smp> videoRun(int segment, int run, int count) => [
    for (var i = 0; i < count; i++)
      Smp(
        segment == 1 && i == 4 ? 4000 : (segment == 1 && i == 5 ? 12000 : 8000),
        700 + (segment * 131 + run * 57 + i * 97) % 600,
        flags: i == 0 ? _sync : _nonSync,
        cto: const [16000, 40000, 8000, 0, 24000][i % 5],
      ),
  ];
  Fragment videoFragment(List<List<Smp>> runs, int seed, int tfdt) => fragment(
    [for (var r = 0; r < runs.length; r++) Run(runs[r], flags: r == 0 ? 0xb05 : 0xb04, firstSampleFlags: _sync)],
    tfhdFlags: 0x020038,
    defaultDuration: 8000,
    defaultFlags: _nonSync,
    before: [...stypBox(), ...sidxBox()],
    seed: seed,
    tfdt: tfdt,
  );

  final videoRuns = [
    [videoRun(0, 0, 10)],
    [videoRun(1, 0, 10)],
    [videoRun(2, 0, 6), videoRun(2, 1, 6)],
    [videoRun(3, 0, 10)],
  ];
  final videoFragments = <Fragment>[];
  var time = 0;
  for (var i = 0; i < videoRuns.length; i++) {
    final runs = videoRuns[i];
    final tfdt = videoTfdt?.call(i, time) ?? time;
    if (secondMoof && i == 1) {
      final front = runs.single.sublist(0, 5);
      final back = videoFragment([runs.single.sublist(5)], 20 + i, tfdt + durationOf(front));
      videoFragments.add(twoMoofs(videoFragment([front], 10 + i, tfdt), back));
    } else {
      videoFragments.add(videoFragment(runs, 10 + i, tfdt));
    }
    time += durationOf(runs.expand((run) => run));
  }

  final audioRuns = [
    for (final (segment, count) in const [(0, 8), (1, 8), (2, 9), (3, 8)])
      [for (var i = 0; i < count; i++) Smp(1024, 100 + (segment * 11 + i * 17) % 40, flags: _sync)],
  ];
  final audioFragments = <Fragment>[];
  time = 0;
  for (var i = 0; i < audioRuns.length; i++) {
    audioFragments.add(
      fragment(
        [Run(audioRuns[i], flags: 0x201)],
        tfhdFlags: 0x020038,
        defaultDuration: 1024,
        defaultFlags: _sync,
        seed: 30 + i,
        tfdt: time,
      ),
    );
    time += durationOf(audioRuns[i]);
  }

  return (
    video: TrackFile(
      initSegment(handler: 'vide', timescale: 16000, edits: const [(0, 16000)], after: sidxBox()),
      videoFragments,
      const [0, 5, 10, 16],
    ),
    audio: TrackFile(
      initSegment(
        handler: 'soun',
        timescale: 44100,
        edits: const [(0, 2048)],
        trex: const SampleDefaults(duration: 1024, flags: _sync),
      ),
      audioFragments,
      const [0, 5, 9.98, 15],
    ),
    videoSamples: [for (final runs in videoRuns) runs.expand((run) => run).toList()],
    audioSamples: audioRuns,
  );
}

PreparedPlayback _preparedOf(TrackFile video, TrackFile audio) {
  PreparedTrack track(int id, TrackFile file) => PreparedTrack(
    stream: _stream(id),
    mediaUrl: 'https://upos.invalid/$id.m4s',
    headers: file.track.init,
    totalSize: file.bytes.length,
    segments: file.track.segments,
  );
  return PreparedPlayback(video: track(80, video), audio: track(30280, audio), rewroteHEV1: false, sourceEntry: 'hvc1');
}

/// Wraps a SimCDN and records every requested range.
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

  int requestedBytes(ByteRange segment) {
    var sum = 0;
    for (final range in ranges) {
      final overlap = min(range.end, segment.end) - max<int>(range.start, segment.start) + 1;
      if (overlap > 0) sum += overlap;
    }
    return sum;
  }
}

void main() {
  const videoSizes = [20000, 12000, 30000, 5000];
  const audioSizes = [3000, 3000, 3000, 2500];
  late Uint8List videoFile;
  late Uint8List audioFile;
  late PreparedPlayback prepared;
  late _Reader reader;
  late _Format format;

  void prepare({
    List<int> videoMoofs = const [900, 800, 1000, 700],
    List<int> audioMoofs = const [300, 300, 300, 300],
    List<int> videoSegments = videoSizes,
    List<int> audioSegments = audioSizes,
  }) {
    videoFile = _file(1, videoSegments, videoMoofs);
    audioFile = _file(2, audioSegments, audioMoofs);
    prepared = PreparedPlayback(
      video: _track(80, videoFile, _segmentsOf(videoSegments)),
      // A shorter header, so each track's defaults can be told apart.
      audio: _track(30280, audioFile, _segmentsOf(audioSegments), headerBytes: 48),
      rewroteHEV1: false,
      sourceEntry: 'avc1',
    );
    reader = _Reader({TrackKind.video: videoFile, TrackKind.audio: audioFile});
    format = _Format();
  }

  /// More segments than [FlatSource.concurrency] reads at once, both tracks.
  void prepareLong() => prepare(
    videoSegments: List.filled(FlatSource.concurrency, 5000),
    audioSegments: List.filled(FlatSource.concurrency, 2500),
    videoMoofs: List.filled(FlatSource.concurrency, 700),
    audioMoofs: List.filled(FlatSource.concurrency, 300),
  );

  Uint8List expected(FlatSource source) => flatBytes(source.layout, video: videoFile, audio: audioFile);

  group('index', () {
    test(
      'one head read per segment and track, parsed with its init\'s defaults and laid out from the served headers',
      () async {
        prepare();
        final source = await FlatSource.build(prepared, reader, format: format.format);
        final wanted = <(TrackKind, ByteRange)>[
          for (final (kind, track) in [(TrackKind.video, prepared.video), (TrackKind.audio, prepared.audio)])
            for (final segment in track.segments)
              (
                kind,
                ByteRange(
                  segment.range.start,
                  segment.range.start + min<int>(FlatSource.firstHead, segment.range.length) - 1,
                ),
              ),
        ];
        expect(reader.heads.toSet(), wanted.toSet());
        expect(reader.heads, hasLength(8));
        expect(source.fetched, 8);
        expect(source.cached, 0);
        expect(source.fetchedBytes, wanted.fold(0, (sum, item) => sum + item.$2.length));
        expect(format.parsed.map((call) => call.defaults.duration).toSet(), {
          _headerBytes,
          48,
        }, reason: 'each track\'s trex defaults come from its own init');
        expect(identical(format.video!.init, prepared.video.headers), isTrue, reason: 'the served (patched) headers');
        expect(identical(format.audio!.init, prepared.audio.headers), isTrue);
        expect(format.video!.segments, prepared.video.segments);
        expect(format.video!.fragments, hasLength(4));
        expect(format.audio!.fragments, hasLength(4));
        expect(source.segments, 8);
        expect(source.media.totalSize, source.layout.totalSize);
        expect(source.media.prefix, source.layout.head);
      },
    );

    test('segments already held need no request', () async {
      prepare();
      reader.held.addAll({(TrackKind.video, 0), (TrackKind.video, 1), (TrackKind.audio, 3)});
      final source = await FlatSource.build(prepared, reader, format: format.format);
      expect(reader.heads, hasLength(5));
      expect(reader.heads.any((head) => head.$1 == TrackKind.video && head.$2.start == _headerBytes), isFalse);
      expect(source.fetched, 5);
      expect(source.cached, 3);
      expect(format.parsed, hasLength(8));
    });

    test('a moof longer than the first read is read on with a second request; a short segment is read whole', () async {
      prepare(videoMoofs: const [10000, 800, 1000, 700]);
      final source = await FlatSource.build(prepared, reader, format: format.format);
      final first = prepared.video.segments.first.range.start;
      final ofFirst = [
        for (final (kind, range) in reader.heads)
          if (kind == TrackKind.video && range.start >= first && range.end < first + videoSizes.first) range,
      ];
      expect(ofFirst, [
        ByteRange(first, first + FlatSource.firstHead - 1),
        ByteRange(first + FlatSource.firstHead, first + 9999),
      ]);
      expect(format.parsed.map((call) => call.length), contains(10000));
      expect(source.fetched, 9);
      expect(source.cached, 0);
      final short = prepared.video.segments.last.range;
      expect(reader.heads, contains((TrackKind.video, short)), reason: '5000 bytes, under the first read');
    });

    test('a head too short to tell is read on until the format can say', () async {
      const untold = 0xFFFF;
      prepare(videoMoofs: const [untold, 800, 1000, 700]);
      format.moofEnd = (head) {
        final moof = ByteData.sublistView(head).getUint32(0);
        if (moof != untold) return moof;
        return head.length < 2 * FlatSource.firstHead ? null : 900;
      };
      await FlatSource.build(prepared, reader, format: format.format);
      final first = prepared.video.segments.first.range.start;
      expect(reader.heads.where((head) => head.$1 == TrackKind.video && head.$2.start < first + videoSizes.first), [
        (TrackKind.video, ByteRange(first, first + FlatSource.firstHead - 1)),
        (TrackKind.video, ByteRange(first + FlatSource.firstHead, first + 2 * FlatSource.firstHead - 1)),
      ]);
      expect(format.parsed.map((call) => call.length), contains(2 * FlatSource.firstHead));
    });

    test('head reads run a few at once, video and audio together', () async {
      prepareLong();
      final gate = reader.gate = Completer<void>();
      final building = FlatSource.build(prepared, reader, format: format.format);
      expect(await eventually(() => reader.running == FlatSource.concurrency), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(reader.running, FlatSource.concurrency);
      expect(reader.heads.map((head) => head.$1).toSet(), {TrackKind.video, TrackKind.audio});
      reader.gate = null;
      gate.complete();
      await building;
      expect(reader.peak, FlatSource.concurrency);
    });

    test('a moof the format can\'t use fails as noSidx with its reason', () async {
      prepare();
      format.moofEnd = (head) => throw const FormatException('not a moof');
      await expectLater(
        FlatSource.build(prepared, reader, format: format.format),
        throwsA(
          isA<PlaybackError>()
              .having((error) => error.kind, 'kind', PlaybackErrorKind.noSidx)
              .having((error) => error.detail, 'detail', 'not a moof'),
        ),
      );
    });

    test('segments the layout can\'t pair up or size fail as noSidx with its reason, not noSource', () async {
      for (final error in [ArgumentError('video: 4 segments but 3 fragments'), StateError('box of 4294967296 bytes')]) {
        prepare();
        format.buildError = error;
        await expectLater(
          FlatSource.build(prepared, reader, format: format.format),
          throwsA(
            isA<PlaybackError>()
                .having((thrown) => thrown.kind, 'kind', PlaybackErrorKind.noSidx)
                .having((thrown) => thrown.detail, 'detail', '$error'),
          ),
        );
      }
    });

    test('a moof running past its segment fails as noSidx', () async {
      prepare(audioMoofs: const [300, 3001, 300, 300]);
      await expectLater(
        FlatSource.build(prepared, reader, format: format.format),
        throwsA(isA<PlaybackError>().having((error) => error.kind, 'kind', PlaybackErrorKind.noSidx)),
      );
    });

    test('a failed read fails as noSource, never with the transport\'s text, and stops the reads after it', () async {
      prepareLong();
      reader.failures[(TrackKind.video, 0)] = Exception('https://upos.invalid/v.m4s?upsig=secret');
      Object? error;
      try {
        await FlatSource.build(prepared, reader, format: format.format);
      } catch (thrown) {
        error = thrown;
      }
      expect(error, isA<PlaybackError>().having((error) => error.kind, 'kind', PlaybackErrorKind.noSource));
      expect('$error', isNot(contains('upsig')));
      expect(reader.heads.length, lessThan(2 * FlatSource.concurrency), reason: 'the reads not yet started were left');

      prepare();
      reader.failures[(TrackKind.audio, 2)] = const RipperError.badResponse(403);
      await expectLater(
        FlatSource.build(prepared, reader, format: format.format),
        throwsA(
          isA<PlaybackError>()
              .having((error) => error.kind, 'kind', PlaybackErrorKind.noSource)
              .having((error) => error.detail, 'detail', 'badResponse(403)'),
        ),
      );
    });

    test('a build cancelled on its way fails as closed', () async {
      prepare();
      reader.gate = Completer<void>();
      final cancel = CancelToken();
      final building = FlatSource.build(prepared, reader, format: format.format, cancel: cancel);
      expect(await eventually(() => reader.running > 0), isTrue);
      cancel.cancel();
      await expectLater(building, throwsA(const RipperError(RipperErrorKind.closed)));
      expect(reader.running, 0);
    });
  });

  group('index on the real format', () {
    test('the moov indexes every sample of every segment, at its size, place and duration', () async {
      final files = _bilibiliFiles();
      final reader = _Reader({TrackKind.video: files.video.bytes, TrackKind.audio: files.audio.bytes});
      final prepared = _preparedOf(files.video, files.audio);
      final source = await FlatSource.build(prepared, reader);

      final segments = [...prepared.video.segments, ...prepared.audio.segments];
      expect(reader.heads, hasLength(segments.length), reason: 'every moof within the first read');
      expect(
        prepared.video.segments.every((segment) => segment.range.length > FlatSource.firstHead),
        isTrue,
        reason: 'the video moofs were parsed from a head short of the segment',
      );

      final head = source.layout.head;
      final moov = Boxes.top(head).firstWhere((box) => box.type == 'moov');
      final traks = Boxes.children(head, moov).where((box) => box.type == 'trak').toList();
      final file = await _collect(PlaybackRouter.body(source.media, ByteRange(0, source.layout.totalSize - 1)));
      expect(file, hasLength(source.layout.totalSize));

      for (final (index, samples, bytes) in [
        (0, files.videoSamples, files.video.samples),
        (1, files.audioSamples, files.audio.samples),
      ]) {
        final read = ReadTrack(head, traks[index]);
        final all = samples.expand((segment) => segment).toList();
        expect(read.sizes, [for (final sample in all) sample.size], reason: 'trak $index sizes');
        expect(read.durations, [for (final sample in all) sample.duration], reason: 'trak $index durations');
        expect(read.mediaDuration, durationOf(all));
        expect(read.positions, hasLength(all.length));
        for (var i = 0; i < all.length; i++) {
          final at = read.positions[i];
          expect(Uint8List.sublistView(file, at, at + read.sizes[i]), bytes[i], reason: 'trak $index sample $i');
        }
        // Each segment's samples sit inside its own piece of the mdat.
        final pieces = source.layout.pieces.where((piece) => piece.video == (index == 0)).toList();
        var sample = 0;
        for (var s = 0; s < samples.length; s++) {
          for (var k = 0; k < samples[s].length; k++, sample++) {
            expect(read.positions[sample], inInclusiveRange(pieces[s].offset, pieces[s].end - 1));
          }
        }
      }
      final video = ReadTrack(head, traks[0]);
      expect(video.offsets, [
        for (final segment in files.videoSamples)
          for (final sample in segment) sample.cto,
      ]);
      final sync = <int>[];
      var number = 0;
      for (final sample in files.videoSamples.expand((segment) => segment)) {
        number++;
        if (sample.flags == _sync) sync.add(number);
      }
      expect(video.sync, sync);
    });

    Future<void> expectNoSidx(PreparedPlayback prepared, TrackFile video, TrackFile audio, String reason) =>
        expectLater(
          FlatSource.build(prepared, _Reader({TrackKind.video: video.bytes, TrackKind.audio: audio.bytes})),
          throwsA(
            isA<PlaybackError>()
                .having((error) => error.kind, 'kind', PlaybackErrorKind.noSidx)
                .having((error) => error.detail, 'detail', contains(reason)),
          ),
        );

    test('a first tfdt other than 0 fails as noSidx', () async {
      final files = _bilibiliFiles(videoTfdt: (_, start) => start + 1600);
      final prepared = _preparedOf(files.video, files.audio);
      await expectNoSidx(prepared, files.video, files.audio, 'video fragment 0: tfdt 1600 where');
    });

    test('a gap between fragments fails as noSidx', () async {
      final files = _bilibiliFiles(videoTfdt: (index, start) => index == 2 ? start + 8000 : start);
      await expectNoSidx(
        _preparedOf(files.video, files.audio),
        files.video,
        files.audio,
        'video fragment 2: tfdt 168000 where the samples before it end at 160000',
      );
    });

    test('a segment of two moofs fails as noSidx, rather than indexing half its samples', () async {
      final files = _bilibiliFiles(secondMoof: true);
      expect(files.video.track.fragments[1].length, 5);
      await expectNoSidx(_preparedOf(files.video, files.audio), files.video, files.audio, 'video fragment 1: its data');
    });
  });

  // Kept per file across tokens ([FragmentCache]): what a warm or an earlier build read is not read again.
  group('kept', () {
    late Map<TrackKind, KeptStream> kept;

    Uint8List bytesOf(Uint8List file, ByteRange range) => Uint8List.sublistView(file, range.start, range.end + 1);
    int keptFragments() => kept.values.fold(0, (sum, stream) => sum + stream.fragments);

    setUp(() => kept = {TrackKind.video: KeptStream(), TrackKind.audio: KeptStream()});

    test('a build over kept files reads no head; each first segment is read whole into its opening', () async {
      prepare();
      final first = await FlatSource.build(prepared, reader, format: format.format, kept: kept);
      expect(first.reused, 0);
      expect(first.fetched, 8);
      final videoFirst = prepared.video.segments.first.range;
      expect(reader.heads, contains((TrackKind.video, videoFirst)), reason: 'shorter than an opening: all of it');
      expect(kept[TrackKind.video]!.opening, bytesOf(videoFile, videoFirst));
      expect(kept[TrackKind.audio]!.opening, bytesOf(audioFile, prepared.audio.segments.first.range));
      expect(keptFragments(), 8);

      final again = _Reader({TrackKind.video: videoFile, TrackKind.audio: audioFile});
      final second = await FlatSource.build(prepared, again, format: format.format, kept: kept);
      expect(again.heads, isEmpty);
      expect(second.reused, 8);
      expect(second.fetched, 0);
      expect(second.fetchedBytes, 0);
      expect(expected(second), expected(first));
    });

    test('a build reads only the heads a failed warm left out, and the warm fails as noSource', () async {
      prepareLong();
      reader.failures[(TrackKind.audio, 6)] = const RipperError(RipperErrorKind.stalled);
      await expectLater(
        FlatSource.warm(prepared, reader, kept: kept, format: format.format),
        throwsA(isA<PlaybackError>().having((error) => error.kind, 'kind', PlaybackErrorKind.noSource)),
      );
      final warmed = keptFragments();
      expect(warmed, inInclusiveRange(1, 2 * FlatSource.concurrency - 1));
      reader.failures.clear();
      final before = reader.heads.length;
      final source = await FlatSource.build(prepared, reader, format: format.format, kept: kept);
      expect(source.reused, warmed);
      expect(source.fetched, 2 * FlatSource.concurrency - warmed);
      expect(reader.heads.length - before, source.fetched);
      expect(source.layout.pieces, hasLength(2 * FlatSource.concurrency));
    });

    test('a warm reads as many heads at a time as a build and lays nothing out', () async {
      prepareLong();
      final gate = reader.gate = Completer<void>();
      final warming = FlatSource.warm(prepared, reader, kept: kept, format: format.format);
      expect(await eventually(() => reader.running == FlatSource.concurrency), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(reader.running, FlatSource.concurrency);
      reader.gate = null;
      gate.complete();
      final heads = await warming;
      expect(reader.peak, FlatSource.concurrency);
      expect(heads.segments, 2 * FlatSource.concurrency);
      expect(heads.fetched, 2 * FlatSource.concurrency);
      expect(heads.reused, 0);
      expect(format.video, isNull);
      expect(keptFragments(), 2 * FlatSource.concurrency);
      final again = await FlatSource.warm(prepared, reader, kept: kept, format: format.format);
      expect(again.reused, 2 * FlatSource.concurrency);
      expect(again.fetched, 0);
    });

    test('a warm cancelled on its way fails as closed; the heads it had read stay kept', () async {
      prepareLong();
      final firstBatch = reader.gate = Completer<void>();
      final cancel = CancelToken();
      final warming = expectLater(
        FlatSource.warm(prepared, reader, kept: kept, format: format.format, cancel: cancel),
        throwsA(const RipperError(RipperErrorKind.closed)),
      );
      expect(await eventually(() => reader.running == FlatSource.concurrency), isTrue);
      final rest = reader.gate = Completer<void>();
      addTearDown(rest.complete);
      firstBatch.complete();
      expect(await eventually(() => keptFragments() == FlatSource.concurrency), isTrue);
      cancel.cancel();
      await warming;
      expect(keptFragments(), FlatSource.concurrency);
    });

    test(
      'reads of a first segment come from its opening, a later token\'s too; past it, only the rest is read',
      () async {
        prepare(videoSegments: const [FlatSource.openingBytes + 5000, 12000, 30000, 5000]);
        await FlatSource.build(prepared, reader, format: format.format, kept: kept);
        final videoFirst = prepared.video.segments.first.range;
        expect(
          kept[TrackKind.video]!.opening,
          bytesOf(videoFile, ByteRange(videoFirst.start, videoFirst.start + FlatSource.openingBytes - 1)),
        );

        final later = _Reader({TrackKind.video: videoFile, TrackKind.audio: audioFile});
        final source = await FlatSource.build(prepared, later, format: format.format, kept: kept);
        expect(later.heads, isEmpty);
        final all = expected(source);
        final video = source.layout.pieces[0];
        final audio = source.layout.pieces[1];
        expect(video.video, isTrue);
        for (final range in [
          ByteRange(video.offset, video.offset + 300000),
          ByteRange(video.offset + 1000, video.offset + FlatSource.openingBytes - 1),
          ByteRange(audio.offset, audio.end - 1),
        ]) {
          expect(await _collect(source.read(range)), bytesOf(all, range), reason: '$range');
        }
        expect(later.reads, isEmpty);

        final whole = ByteRange(video.offset + 10, video.end - 1);
        expect(await _collect(source.read(whole)), bytesOf(all, whole));
        expect(later.reads.single.slice, ByteRange(videoFirst.start + FlatSource.openingBytes, videoFirst.end));
      },
    );

    test('a consumer that stops inside the opening opens no read', () async {
      prepare(videoSegments: const [FlatSource.openingBytes + 5000, 12000, 30000, 5000]);
      final source = await FlatSource.build(prepared, reader, format: format.format, kept: kept);
      final video = source.layout.pieces[0];
      late final StreamSubscription<List<int>> subscription;
      subscription = source.read(ByteRange(video.offset, source.layout.totalSize - 1)).listen((_) {
        subscription.pause();
      });
      expect(await eventually(() => subscription.isPaused), isTrue);
      await subscription.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(reader.reads, isEmpty);
    });
  });

  group('reads', () {
    late FlatSource source;

    setUp(() async {
      prepare();
      source = await FlatSource.build(prepared, reader, format: format.format);
    });

    test('exact bytes inside one segment, across segments and to the end', () async {
      final pieces = source.layout.pieces;
      final all = expected(source);
      final ranges = [
        ByteRange(pieces[2].offset + 10, pieces[2].offset + 500),
        ByteRange(pieces[0].offset + 5, pieces[3].offset + 7),
        ByteRange(pieces[1].offset + 123, source.layout.totalSize - 1),
        ByteRange(pieces.last.offset, source.layout.totalSize - 1),
      ];
      for (final range in ranges) {
        expect(
          await _collect(source.read(range)),
          Uint8List.sublistView(all, range.start, range.end + 1),
          reason: '$range',
        );
      }
      final whole = ByteRange(10, source.layout.totalSize - 1);
      expect(
        await _collect(PlaybackRouter.body(source.media, whole)),
        Uint8List.sublistView(all, 10),
        reason: 'the head from memory, then the segments',
      );
    });

    test('an open-ended read opens one segment at a time, the next only once the consumer reads on', () async {
      final first = source.layout.pieces.first;
      var got = 0;
      late final StreamSubscription<List<int>> subscription;
      subscription = source.read(ByteRange(first.offset, source.layout.totalSize - 1)).listen((chunk) {
        got += chunk.length;
        subscription.pause();
      });
      addTearDown(subscription.cancel);
      while (got < first.length) {
        expect(await eventually(() => subscription.isPaused), isTrue);
        expect(reader.reads, hasLength(1));
        if (got < first.length) subscription.resume();
      }
      expect(got, first.length);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(reader.reads, hasLength(1), reason: 'the consumer has not taken more yet');
      subscription.resume();
      expect(await eventually(() => reader.reads.length == 2), isTrue);
      expect(reader.reads.last.slice, source.layout.pieces[1].segment.range);
    });

    test('pause reaches the read underneath, and cancel stops it', () async {
      late final StreamSubscription<List<int>> subscription;
      subscription = source.read(ByteRange(source.layout.pieces.first.offset, source.layout.totalSize - 1)).listen((_) {
        subscription.pause();
      });
      expect(await eventually(() => reader.reads.isNotEmpty && reader.reads.single.paused), isTrue);
      subscription.resume();
      expect(reader.reads.single.paused, isFalse);
      await subscription.cancel();
      expect(reader.reads.single.cancelled, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(reader.reads, hasLength(1), reason: 'nothing opens after a cancel');
    });

    test('a read that fails fails the body', () async {
      final failing = _FailingReader(reader);
      final source = await FlatSource.build(prepared, failing, format: format.format);
      final range = ByteRange(source.layout.pieces.first.offset, source.layout.totalSize - 1);
      await expectLater(_collect(source.read(range)), throwsA(const RipperError(RipperErrorKind.stalled)));
    });
  });

  // AVPlayer read a 211 s fast.mp4 to its end within 4 s on the simulator, whatever its forward buffer said.
  group('window', () {
    late _Window window;
    late FlatSource source;

    // Segments are 5 s; the pieces go video 0, audio 0, video 1 (5 s), audio 1, video 2 (10 s), ...
    setUp(() async {
      prepare();
      window = _Window(5);
      source = await FlatSource.build(prepared, reader, window: window, format: format.format);
    });

    test('an open-ended read opens no segment past the window, and goes on as the playhead moves', () async {
      final range = ByteRange(source.layout.head.length, source.layout.totalSize - 1);
      final builder = BytesBuilder(copy: false);
      var done = false;
      source.read(range).listen(builder.add, onDone: () => done = true);
      expect(await eventually(() => window.waits == 1), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(reader.reads, hasLength(4), reason: 'the segments at 0 s and 5 s');
      expect(window.waits, 1, reason: 'it waits for the playhead, no polling');
      window.advance(5);
      expect(await eventually(() => reader.reads.length == 6 && window.waits == 2), isTrue);
      window.advance(10);
      expect(await eventually(() => done), isTrue);
      expect(builder.takeBytes(), Uint8List.sublistView(expected(source), range.start));
    });

    test('a read that jumps past everything read so far moves the window to its first segment', () async {
      final pieces = source.layout.pieces;
      expect(pieces[3].segment.startTime, 5);
      // As AVPlayer's 64 KiB-aligned start does, it begins in the tail of the piece before the one it wants.
      final subscription = source.read(ByteRange(pieces[3].offset + 10, source.layout.totalSize - 1)).listen(null);
      addTearDown(subscription.cancel);
      expect(window.jumps, [5]);
      expect(await eventually(() => window.waits == 1), isTrue);
      expect(reader.reads, hasLength(3), reason: 'audio 1 at 5 s, video and audio 2 at 10 s; 15 s is past the window');
      window.advance(10);
      expect(await eventually(() => reader.reads.length == 5), isTrue);

      // A read going on from where reading stopped is no jump, so it keeps to the window.
      window.advance(0);
      final continuing = source.read(ByteRange(pieces[2].offset, source.layout.totalSize - 1)).listen(null);
      addTearDown(continuing.cancel);
      expect(await eventually(() => reader.reads.length == 7 && window.waits == 2), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(reader.reads, hasLength(7), reason: 'video 1 and audio 1 opened; video 2 is past the window');
      expect(window.jumps, [5]);
    });

    test(
      '直连\'s window: a jump sets its playhead, also before any report, and holds the read to the look-ahead',
      () async {
        final playhead = PlayheadWindow(const RipperConfig(prefetchAheadSeconds: 5));
        final source = await FlatSource.build(prepared, reader, window: playhead, format: format.format);
        final pieces = source.layout.pieces;
        final subscription = source.read(ByteRange(pieces[3].offset + 10, source.layout.totalSize - 1)).listen(null);
        addTearDown(subscription.cancel);
        expect(await eventually(() => reader.reads.length == 3), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(reader.reads, hasLength(3), reason: 'from 5 s, the segments at 15 s are past 5 s of look-ahead');
        playhead.update(seconds: 10, rate: 1);
        expect(await eventually(() => reader.reads.length == 5), isTrue);
      },
    );
  });

  group('over a BTR session', () {
    const segmentLength = 262144;
    const headerEnd = 1023;
    const slowNode = 'upos-sz-mirrorcos.bilivideo.com';
    final all = [
      for (var index = 0; index < 6; index++)
        MediaSegment(
          index: index,
          range: ByteRange(headerEnd + 1 + index * segmentLength, headerEnd + (index + 1) * segmentLength),
          startTime: index * 2.0,
          duration: 2,
        ),
    ];

    late SimCDN cdn;
    late _Recording transport;
    late RipperSession session;
    late FlatSource source;

    setUp(() async {
      // Slow enough that a cancel lands mid-segment: its first 64 KiB piece takes a quarter of a second.
      cdn = SimCDN(
        size: 4 << 20,
        behaviors: {slowNode: NodeBehavior(bytesPerSecond: segmentLength.toDouble())},
      );
      transport = _Recording(cdn);
      session = RipperSession(
        sources: {
          TrackKind.video: (primary: TestEngine.primary, backups: const []),
          TrackKind.audio: (primary: TestEngine.primary, backups: const []),
        },
        mode: CustomNodes([NodeAddress(slowNode)]),
        transport: transport,
        // No prefetch and no hurry: every byte of a segment is asked for by the reads alone.
        config: TestEngine.slowConfig.copyWith(prefetchVideoBytes: 0, prefetchAudioBytes: 0, hurry: false),
        logger: Logger(session: 'test'),
      );
      session
        ..setSegments(TrackKind.video, all)
        ..setSegments(TrackKind.audio, all);
      final headers = Uint8List.sublistView(cdn.content, 0, headerEnd + 1);
      PreparedTrack track(int id) => PreparedTrack(
        stream: _stream(id),
        mediaUrl: '',
        headers: headers,
        totalSize: cdn.content.length,
        segments: all,
      );
      final playback = PreparedPlayback(video: track(80), audio: track(30280), rewroteHEV1: false, sourceEntry: 'avc1');
      source = await FlatSource.build(playback, SessionFlatReader(session), format: fakeFlatFormat);
    });

    tearDown(() => session.close());

    test('heads come beside the player\'s reads; a segment the player let go of mid-read is fetched once', () async {
      expect(source.fetched, 12);
      expect(transport.ranges, hasLength(12), reason: 'one request per head, no race');
      expect(session.seekCount, 0);
      expect(session.mediaRequestCount, 0, reason: 'head reads are not the player\'s');

      // Pieces go video 0, audio 0, video 1, ...: piece 2 is video segment 1.
      final piece = source.layout.pieces[2];
      expect(piece.video, isTrue);
      final before = transport.requestedBytes(piece.segment.range);
      final range = ByteRange(piece.offset + 1000, source.layout.totalSize - 1);
      final first = Completer<void>();
      final abandoned = source.read(range).listen((_) {
        if (!first.isCompleted) first.complete();
      });
      await first.future;
      await abandoned.cancel();
      expect(await eventually(() => session.readsRunning == 0), isTrue);
      expect(
        session.prefetchesRunning(TrackKind.video) == 1 || session.isCached(TrackKind.video, piece.segment.range),
        isTrue,
        reason: 'handed back',
      );

      final again = ByteRange(piece.offset + 1000, piece.end - 1);
      expect(
        await _collect(source.read(again)),
        Uint8List.sublistView(cdn.content, piece.segment.range.start + 1000, piece.segment.range.end + 1),
      );
      expect(
        transport.requestedBytes(piece.segment.range) - before,
        segmentLength,
        reason: 'video segment 1 was downloaded once',
      );
    });

    test('two reads in one segment at once download it once', () async {
      final p = source.layout.pieces[2];
      final before = transport.requestedBytes(p.segment.range);
      final a = _collect(source.read(ByteRange(p.offset, p.end - 1)));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      final b = _collect(source.read(ByteRange(p.offset + 150000, p.end - 1)));
      final (first, second) = await (a, b).wait;
      final segment = Uint8List.sublistView(cdn.content, p.segment.range.start, p.segment.range.end + 1);
      expect(first, segment);
      expect(second, Uint8List.sublistView(segment, 150000));
      expect(transport.requestedBytes(p.segment.range) - before, segmentLength);
    });

    test('the second of two reads in one segment keeps the download when the first lets go', () async {
      final p = source.layout.pieces[2];
      final before = transport.requestedBytes(p.segment.range);
      final first = Completer<void>();
      final abandoned = source.read(ByteRange(p.offset, p.end - 1)).listen((_) {
        if (!first.isCompleted) first.complete();
      });
      await first.future;
      final b = _collect(source.read(ByteRange(p.offset + 1000, p.end - 1)));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await abandoned.cancel();
      expect(await b, Uint8List.sublistView(cdn.content, p.segment.range.start + 1000, p.segment.range.end + 1));
      expect(transport.requestedBytes(p.segment.range) - before, segmentLength);
    });
  });

  test('a warm through the playing session reads after the player\'s reads and before prefetch', () async {
    const segmentLength = 65536;
    const headerEnd = 1023;
    final all = [
      for (var index = 0; index < 4; index++)
        MediaSegment(
          index: index,
          range: ByteRange(headerEnd + 1 + index * segmentLength, headerEnd + (index + 1) * segmentLength),
          startTime: index * 2.0,
          duration: 2,
        ),
    ];
    final cdn = SimCDN(size: 1 << 20);
    final transport = _Recording(cdn);
    final session = RipperSession(
      sources: {
        TrackKind.video: (primary: TestEngine.primary, backups: const []),
        TrackKind.audio: (primary: TestEngine.primary, backups: const []),
      },
      mode: NodeMode.overseas,
      transport: transport,
      config: TestEngine.config.copyWith(fixedConcurrency: 1),
      logger: Logger(session: 'test'),
    );
    addTearDown(session.close);
    session
      ..setSegments(TrackKind.video, all)
      ..setSegments(TrackKind.audio, all);
    final headers = Uint8List.sublistView(cdn.content, 0, headerEnd + 1);
    PreparedTrack track(int id) => PreparedTrack(
      stream: _stream(id),
      mediaUrl: '',
      headers: headers,
      totalSize: cdn.content.length,
      segments: all,
    );
    final playback = PreparedPlayback(video: track(80), audio: track(30280), rewroteHEV1: false, sourceEntry: 'avc1');

    final pool = session.context.pool;
    final held = await pool.acquire(priority: 0, queueClass: QueueClass.ordinary);
    final warming = FlatSource.warm(
      playback,
      SessionFlatReader(session),
      kept: {TrackKind.video: KeptStream(), TrackKind.audio: KeptStream()},
      format: fakeFlatFormat,
    );
    final player = pool.acquire(priority: TestEngine.config.priority, queueClass: QueueClass.ordinary);
    int? headsBeforePrefetch;
    final prefetch = pool.acquire(priority: 10, queueClass: QueueClass.ordinary).then((permit) {
      headsBeforePrefetch = transport.ranges.length;
      return permit;
    });
    expect(await eventually(() => pool.queued == 2 * all.length + 2), isTrue, reason: 'every head waits');
    held.release();
    final playerPermit = await player;
    expect(transport.ranges, isEmpty, reason: 'the player\'s read goes first');
    playerPermit.release();
    final heads = await warming;
    (await prefetch).release();
    expect(heads.fetched, 2 * all.length);
    expect(headsBeforePrefetch, 2 * all.length, reason: 'every head goes before prefetch');
  });

  group('直连 reads', () {
    Future<Object?> failure(RangeTransport transport) async {
      prepare();
      final reader = DirectFlatReader(transport, prepared, reads: CancelToken());
      final segment = prepared.video.segments.first;
      try {
        await _collect(reader.read(TrackKind.video, segment, segment.range));
        return null;
      } catch (error) {
        return error;
      }
    }

    test('a transport\'s own error comes out as noSource with its type alone; the engine\'s own pass', () async {
      final secret = Exception('https://upos.invalid/80.m4s?upsig=secret');
      for (final midBody in [false, true]) {
        final error = await failure(_BrokenTransport(secret, midBody: midBody));
        expect(
          error,
          isA<PlaybackError>()
              .having((error) => error.kind, 'kind', PlaybackErrorKind.noSource)
              .having((error) => error.detail, 'detail', '_Exception'),
          reason: midBody ? 'mid-body' : 'before the headers',
        );
        expect('$error', isNot(contains('upsig')));
      }
      expect(await failure(_BrokenTransport(const RipperError.badResponse(403))), const RipperError.badResponse(403));
      const own = PlaybackError(PlaybackErrorKind.noSidx, 'kept');
      expect(await failure(_BrokenTransport(own, midBody: true)), same(own));
    });
  });
}

/// Fails every request with [error]: before its headers, or after the first bytes of its body.
final class _BrokenTransport implements RangeTransport {
  _BrokenTransport(this.error, {this.midBody = false});

  final Object error;
  final bool midBody;

  @override
  int? get connectionsPerHost => null;

  @override
  String get name => 'broken';

  @override
  void close() {}

  @override
  Future<TransportResponse> fetch(Uri url, ByteRange range, {CancelToken? cancel}) async {
    if (!midBody) throw error;
    Stream<List<int>> body() async* {
      yield Uint8List(10);
      throw error;
    }

    return TransportResponse(
      status: 206,
      headers: {'content-range': 'bytes ${range.start}-${range.end}/${range.end + 1}'},
      body: body(),
    );
  }
}

/// Every segment read fails after its first chunk.
final class _FailingReader implements FlatReader {
  _FailingReader(this._inner);

  final _Reader _inner;

  @override
  Future<({Uint8List bytes, bool fetched})> head(
    TrackKind track,
    MediaSegment segment,
    ByteRange range,
    CancelToken cancel,
  ) => _inner.head(track, segment, range, cancel);

  @override
  Stream<List<int>> read(TrackKind track, MediaSegment segment, ByteRange slice) async* {
    yield Uint8List(10);
    throw const RipperError(RipperErrorKind.stalled);
  }
}

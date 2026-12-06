import 'dart:convert';
import 'dart:typed_data';

import 'package:bili_core/dash_hls.dart';
import 'package:bili_core/shared.dart';
import 'package:test/test.dart';

import 'fmp4_fixture.dart';
import 'real_hev1_init_segment.dart';

const _sync = 0x02000000;
const _nonSync = 0x01010000;
const _ctos = [16000, 40000, 8000, 0, 24000];

final _isFormat = throwsA(isA<FormatException>());

/// Bilibili's video moof: tfhd 0x020038, trun 0xb05 (duration, size and composition offset per sample, the first
/// sample's flags), the rest of the flags from the tfhd.
List<Smp> _videoRun(int count, int seed, {int odd = -1, List<int> ctos = _ctos}) => [
  for (var i = 0; i < count; i++)
    Smp(
      i == odd ? 4000 : (i == odd + 1 && odd >= 0 ? 12000 : 8000),
      40 + (seed * 7 + i * 13) % 50,
      flags: i == 0 ? _sync : _nonSync,
      cto: ctos[i % ctos.length],
    ),
];

/// Bilibili's audio moof: tfhd 0x020038, trun 0x201.
List<Smp> _audioRun(int count, int seed, {bool sameSize = false}) => [
  for (var i = 0; i < count; i++) Smp(1024, sameSize ? 120 : 100 + (seed * 11 + i * 17) % 40, flags: _sync),
];

Fragment _videoFragment(List<List<Smp>> runs, int seed, {int version = 0, int? tfdt = 0}) => fragment(
  [
    for (var r = 0; r < runs.length; r++)
      Run(runs[r], flags: r == 0 ? 0xb05 : 0xb04, version: version, firstSampleFlags: _sync),
  ],
  tfhdFlags: 0x020038,
  defaultDuration: 8000,
  defaultFlags: _nonSync,
  before: [...stypBox(), ...sidxBox()],
  seed: seed,
  tfdt: tfdt,
);

Fragment _audioFragment(List<Smp> samples, int seed, {int? tfdt = 0}) => fragment(
  [Run(samples, flags: 0x201)],
  tfhdFlags: 0x020038,
  defaultDuration: 1024,
  defaultFlags: _sync,
  seed: seed,
  tfdt: tfdt,
);

final class _Pair {
  _Pair(this.video, this.audio, this.videoSamples, this.audioSamples);

  final TrackFile video;
  final TrackFile audio;
  final List<Smp> videoSamples;
  final List<Smp> audioSamples;

  FlatLayout build() => FlatMp4.build(video: video.track, audio: audio.track);
}

_Pair _pair({
  Uint8List? videoInit,
  Uint8List? audioInit,
  List<int> ctos = _ctos,
  int ctoVersion = 0,
  bool sameAudioSize = false,
}) {
  final videoRuns = [
    [_videoRun(10, 1, ctos: ctos)],
    [_videoRun(10, 2, odd: 4, ctos: ctos)],
    [_videoRun(6, 3, ctos: ctos), _videoRun(6, 4, ctos: ctos)],
  ];
  final audioRuns = [
    _audioRun(8, 1, sameSize: sameAudioSize),
    _audioRun(8, 2, sameSize: sameAudioSize),
    _audioRun(9, 3, sameSize: sameAudioSize),
  ];
  final video = TrackFile(
    videoInit ??
        initSegment(
          handler: 'vide',
          timescale: 16000,
          edits: const [(0, 16000)],
          compatible: const ['iso6', 'dby1', 'dash', 'mp41', 'isom'],
          after: sidxBox(),
        ),
    [
      for (var i = 0; i < videoRuns.length; i++)
        _videoFragment(
          videoRuns[i],
          10 + i,
          version: ctoVersion,
          tfdt: durationOf(videoRuns.take(i).expand((runs) => runs.expand((run) => run))),
        ),
    ],
    const [0, 5, 10],
  );
  final audio = TrackFile(
    audioInit ??
        initSegment(
          handler: 'soun',
          timescale: 44100,
          edits: const [(0, 2048)],
          trex: const SampleDefaults(duration: 1024, flags: _sync),
        ),
    [
      for (var i = 0; i < audioRuns.length; i++)
        _audioFragment(audioRuns[i], 20 + i, tfdt: durationOf(audioRuns.take(i).expand((run) => run))),
    ],
    const [0, 5, 9.98],
  );
  return _Pair(
    video,
    audio,
    [
      for (final runs in videoRuns)
        for (final run in runs) ...run,
    ],
    [for (final run in audioRuns) ...run],
  );
}

({BoxHeader moov, ReadTrack video, ReadTrack audio}) _read(Uint8List head) {
  final moov = Boxes.top(head).firstWhere((box) => box.type == 'moov');
  final traks = Boxes.children(head, moov).where((box) => box.type == 'trak').toList();
  return (moov: moov, video: ReadTrack(head, traks[0]), audio: ReadTrack(head, traks[1]));
}

BoxHeader _sourceBox(Uint8List init, String path) {
  final moov = Boxes.top(init).firstWhere((box) => box.type == 'moov');
  return Boxes.at(init, moov, path);
}

int _sum(Iterable<int> values) => values.fold(0, (sum, value) => sum + value);

void _expectSamplesInPlace(Uint8List file, ReadTrack track, List<Uint8List> samples) {
  expect(track.positions, hasLength(samples.length));
  for (var i = 0; i < samples.length; i++) {
    final at = track.positions[i];
    expect(Uint8List.sublistView(file, at, at + track.sizes[i]), samples[i], reason: 'sample $i');
  }
}

void main() {
  group('the moov', () {
    late _Pair pair;
    late FlatLayout layout;
    late ({BoxHeader moov, ReadTrack video, ReadTrack audio}) read;

    setUp(() {
      pair = _pair();
      layout = pair.build();
      read = _read(layout.head);
    });

    test('ftyp: isom, 512, the plain brands and the video file own but its DASH ones', () {
      final ftyp = Boxes.top(layout.head).first;
      expect(ftyp.type, 'ftyp');
      final payload = layout.head.sublist(ftyp.payloadStart, ftyp.end);
      expect(ascii.decode(payload.sublist(0, 4)), 'isom');
      expect(ByteData.sublistView(payload).getUint32(4), 512);
      final brands = [for (var at = 8; at < payload.length; at += 4) ascii.decode(payload.sublist(at, at + 4))];
      expect(brands, ['isom', 'iso2', 'mp41', 'iso5', 'iso6', 'dby1']);
    });

    test('mvhd then the two traks: no mvex, no udta', () {
      expect(Boxes.top(layout.head).map((box) => box.type), ['ftyp', 'moov']);
      expect(Boxes.children(layout.head, read.moov).map((box) => box.type), ['mvhd', 'trak', 'trak']);
    });

    test("the video file's mvhd with next_track_ID 3", () {
      final mvhd = Boxes.raw(layout.head, Boxes.at(layout.head, read.moov, 'mvhd'));
      final source = Boxes.raw(pair.video.track.init, _sourceBox(pair.video.track.init, 'mvhd'));
      expect(mvhd.sublist(0, mvhd.length - 4), source.sublist(0, source.length - 4));
      expect(ByteData.sublistView(mvhd).getUint32(mvhd.length - 4), 3);
    });

    test('the mdat header follows the moov: 64-bit, sized to the end of the file', () {
      expect(layout.head.length, read.moov.end + 16);
      final header = ByteData.sublistView(layout.head, read.moov.end);
      expect(header.getUint32(0), 1);
      expect(ascii.decode(layout.head.sublist(read.moov.end + 4, read.moov.end + 8)), 'mdat');
      expect(header.getUint64(8), layout.totalSize - read.moov.end);
    });

    test('track IDs 1 and 2, the tkhds otherwise unchanged', () {
      expect((read.video.trackId, read.audio.trackId), (1, 2));
      final videoTkhd = Boxes.raw(layout.head, Boxes.at(layout.head, read.video.trak, 'tkhd'));
      expect(videoTkhd, Boxes.raw(pair.video.track.init, _sourceBox(pair.video.track.init, 'trak/tkhd')));
      expect((read.video.trackDuration, read.audio.trackDuration), (15000, 15000));
      for (final trak in [read.video.trak, read.audio.trak]) {
        expect(Boxes.children(layout.head, trak).map((box) => box.type), ['tkhd', 'edts', 'mdia']);
      }
    });

    test("an edit of duration 0 gets the tkhd's, keeping its media_time", () {
      expect(read.video.edits, [(15000, 16000)]);
      expect(read.audio.edits, [(15000, 2048)]);
    });

    test('mdhd duration is the sum of the sample durations', () {
      expect(read.video.mediaDuration, _sum(pair.videoSamples.map((sample) => sample.duration)));
      expect(read.audio.mediaDuration, 25 * 1024);
      expect(read.video.mdhdVersion, 0);
    });

    test('mdia and minf keep their other boxes byte for byte; stsd is copied whole', () {
      for (final (track, init) in [(read.video, pair.video.track.init), (read.audio, pair.audio.track.init)]) {
        final mdia = Boxes.at(layout.head, track.trak, 'mdia');
        expect(Boxes.children(layout.head, mdia).map((box) => box.type), ['mdhd', 'hdlr', 'minf']);
        expect(
          Boxes.raw(layout.head, Boxes.at(layout.head, mdia, 'hdlr')),
          Boxes.raw(init, _sourceBox(init, 'trak/mdia/hdlr')),
        );
        final minf = Boxes.at(layout.head, mdia, 'minf');
        final sourceMinf = _sourceBox(init, 'trak/mdia/minf');
        final kept = Boxes.children(init, sourceMinf).where((box) => box.type != 'stbl').toList();
        final ours = Boxes.children(layout.head, minf);
        expect(ours.map((box) => box.type), [...kept.map((box) => box.type), 'stbl']);
        for (var i = 0; i < kept.length; i++) {
          expect(Boxes.raw(layout.head, ours[i]), Boxes.raw(init, kept[i]));
        }
        expect(track.stsd, Boxes.raw(init, _sourceBox(init, 'trak/mdia/minf/stbl/stsd')));
      }
    });

    test('stbl holds the full sample tables', () {
      expect(read.video.stblTypes, ['stsd', 'stts', 'ctts', 'stss', 'stsc', 'stsz', 'co64']);
      expect(read.audio.stblTypes, ['stsd', 'stts', 'stsc', 'stsz', 'co64']);
    });

    test('stts, run-length', () {
      expect(read.video.durations, [for (final sample in pair.videoSamples) sample.duration]);
      expect(read.audio.durations, List.filled(25, 1024));
      final stbl = Boxes.at(layout.head, read.audio.trak, 'mdia/minf/stbl/stts');
      expect(ByteData.sublistView(layout.head).getUint32(stbl.payloadStart + 4), 1);
    });

    test('ctts version 0 with the composition offsets', () {
      expect(read.video.cttsVersion, 0);
      expect(read.video.offsets, [for (final sample in pair.videoSamples) sample.cto]);
    });

    test('stss lists the sync samples', () {
      expect(read.video.sync, [1, 11, 21, 27]);
      expect(read.audio.sync, isNull);
    });

    test('stsc: a chunk per trun', () {
      expect(read.video.chunkRuns, [(1, 10, 1), (3, 6, 1)]);
      expect(read.audio.chunkRuns, [(1, 8, 1), (3, 9, 1)]);
    });

    test('stsz', () {
      expect(read.video.stszSize, 0);
      expect(read.video.sizes, [for (final sample in pair.videoSamples) sample.size]);
      expect(read.audio.sizes, [for (final sample in pair.audioSamples) sample.size]);
    });

    test("co64: each run's place in the file", () {
      FlatPiece piece(bool video, int index) =>
          layout.pieces.firstWhere((piece) => piece.video == video && piece.segment.index == index);
      final videoRuns = pair.video.track.fragments;
      expect(read.video.chunkOffsets, [
        for (var i = 0; i < 3; i++)
          for (final run in videoRuns[i].runs) piece(true, i).offset + run.offset,
      ]);
      final audioRuns = pair.audio.track.fragments;
      expect(read.audio.chunkOffsets, [
        for (var i = 0; i < 3; i++) piece(false, i).offset + audioRuns[i].runs.single.offset,
      ]);
    });

    test("every sample's bytes sit at its table position", () {
      final file = assemble(layout, video: pair.video.bytes, audio: pair.audio.bytes);
      expect(file.length, layout.totalSize);
      _expectSamplesInPlace(file, read.video, pair.video.samples);
      _expectSamplesInPlace(file, read.audio, pair.audio.samples);
    });
  });

  test('pieces in start time order, video first on a tie, back to back after the head', () {
    final layout = _pair().build();
    expect(
      [for (final piece in layout.pieces) (piece.video, piece.segment.index)],
      [(true, 0), (false, 0), (true, 1), (false, 1), (false, 2), (true, 2)],
    );
    var offset = layout.head.length;
    for (final piece in layout.pieces) {
      expect(piece.offset, offset);
      offset += piece.segment.range.length;
    }
    expect(layout.totalSize, offset);
  });

  test('a sidx after the moov changes nothing', () {
    final withSidx = _pair();
    final without = _pair(
      videoInit: initSegment(
        handler: 'vide',
        timescale: 16000,
        edits: const [(0, 16000)],
        compatible: const ['iso6', 'dby1', 'dash', 'mp41', 'isom'],
      ),
    );
    expect(withSidx.build().head, without.build().head);
    expect(
      withSidx.video.track.segments.first.range.start - without.video.track.segments.first.range.start,
      sidxBox().length,
    );
  });

  test('negative composition offsets give a version 1 ctts', () {
    final pair = _pair(ctos: const [-8000, 16000, 0, -16000], ctoVersion: 1);
    final layout = pair.build();
    final video = _read(layout.head).video;
    expect(video.cttsVersion, 1);
    expect(video.offsets, [for (final sample in pair.videoSamples) sample.cto]);
  });

  test('no ctts when every offset is 0', () {
    final layout = _pair(ctos: const [0]).build();
    expect(_read(layout.head).video.stblTypes, isNot(contains('ctts')));
  });

  test("one sample size for all goes in stsz's size field", () {
    final pair = _pair(sameAudioSize: true);
    final layout = pair.build();
    final audio = _read(layout.head).audio;
    expect(audio.stszSize, 120);
    final stsz = Boxes.at(layout.head, audio.trak, 'mdia/minf/stbl/stsz');
    expect(stsz.end - stsz.payloadStart, 12);
    final file = assemble(layout, video: pair.video.bytes, audio: pair.audio.bytes);
    _expectSamplesInPlace(file, audio, pair.audio.samples);
  });

  test('version 1 mvhd, tkhd, mdhd and elst', () {
    final pair = _pair(
      videoInit: initSegment(
        handler: 'vide',
        timescale: 16000,
        mvhdVersion: 1,
        tkhdVersion: 1,
        mdhdVersion: 1,
        elstVersion: 1,
        edits: const [(0, 16000)],
      ),
      audioInit: initSegment(
        handler: 'soun',
        timescale: 44100,
        tkhdVersion: 1,
        mdhdVersion: 1,
        elstVersion: 1,
        trackId: 1,
        edits: const [(0, 2048)],
      ),
    );
    final layout = pair.build();
    final read = _read(layout.head);
    final mvhd = Boxes.at(layout.head, read.moov, 'mvhd');
    expect(ByteData.sublistView(layout.head).getUint32(mvhd.end - 4), 3);
    expect((read.video.trackId, read.audio.trackId), (1, 2));
    expect((read.video.trackDuration, read.audio.trackDuration), (15000, 15000));
    expect(read.video.edits, [(15000, 16000)]);
    expect(read.audio.edits, [(15000, 2048)]);
    expect((read.video.mdhdVersion, read.video.mediaDuration), (1, _sum(pair.videoSamples.map((s) => s.duration))));
    final file = assemble(layout, video: pair.video.bytes, audio: pair.audio.bytes);
    _expectSamplesInPlace(file, read.video, pair.video.samples);
    _expectSamplesInPlace(file, read.audio, pair.audio.samples);
  });

  test("an empty edit keeps its length; the open one gets the rest of the track's", () {
    final pair = _pair(
      videoInit: initSegment(handler: 'vide', timescale: 16000, edits: const [(500, -1), (0, 16000)]),
    );
    expect(_read(pair.build().head).video.edits, [(500, -1), (14500, 16000)]);
  });

  test('no edts stays without one', () {
    final pair = _pair(videoInit: initSegment(handler: 'vide', timescale: 16000, edits: null));
    final read = _read(pair.build().head);
    expect(Boxes.children(pair.build().head, read.video.trak).map((box) => box.type), ['tkhd', 'mdia']);
  });

  test("the audio file's own movie timescale is converted to the video's", () {
    final pair = _pair(
      audioInit: initSegment(
        handler: 'soun',
        timescale: 44100,
        movieTimescale: 44100,
        trackDuration: 15 * 44100,
        edits: const [(0, 2048)],
      ),
    );
    final audio = _read(pair.build().head).audio;
    expect(audio.trackDuration, 15000);
    expect(audio.edits, [(15000, 2048)]);
  });

  test('durations of 0 are filled from the samples', () {
    final pair = _pair(
      videoInit: initSegment(
        handler: 'vide',
        timescale: 16000,
        movieDuration: 0,
        trackDuration: 0,
        edits: const [(0, 16000)],
      ),
      audioInit: initSegment(handler: 'soun', timescale: 44100, trackDuration: 0, edits: const [(0, 2048)]),
    );
    final layout = pair.build();
    final read = _read(layout.head);
    final videoMedia = _sum(pair.videoSamples.map((s) => s.duration));
    final video = ((videoMedia - 16000) * 1000 / 16000).round();
    final audio = ((25 * 1024 - 2048) * 1000 / 44100).round();
    expect(read.video.trackDuration, video);
    expect(read.video.edits, [(video, 16000)]);
    expect(read.audio.trackDuration, audio);
    final mvhd = Boxes.at(layout.head, read.moov, 'mvhd');
    expect(ByteData.sublistView(layout.head).getUint32(mvhd.payloadStart + 16), video > audio ? video : audio);
  });

  test("ffmpeg's init segment: durations of 0, no edts", () {
    final pair = _pair();
    final init = realHEV1InitSegment;
    final video = TrackFile(
      init,
      [
        _videoFragment([_videoRun(10, 1)], 30),
      ],
      const [0],
    );
    final layout = FlatMp4.build(video: video.track, audio: pair.audio.track);
    final read = _read(layout.head);
    expect(read.video.trackDuration, (10 * 8000 * 1000 / 10240).round());
    expect(read.video.edits, isEmpty);
    expect(read.video.stsd, Boxes.raw(init, _sourceBox(init, 'trak/mdia/minf/stbl/stsd')));
    final mvhd = Boxes.at(layout.head, read.moov, 'mvhd');
    expect(ByteData.sublistView(layout.head).getUint32(mvhd.payloadStart + 16), 15000);
    final file = assemble(layout, video: video.bytes, audio: pair.audio.bytes);
    _expectSamplesInPlace(file, read.video, video.samples);
    _expectSamplesInPlace(file, read.audio, pair.audio.samples);
  });

  test('fragments without a tfdt follow on from each other', () {
    final pair = _pair();
    final audio = TrackFile(
      pair.audio.track.init,
      [_audioFragment(_audioRun(8, 1), 20, tfdt: null), _audioFragment(_audioRun(8, 2), 21, tfdt: null)],
      const [0, 5],
    );
    expect(audio.track.fragments.map((fragment) => fragment.baseMediaDecodeTime), [null, null]);
    final layout = FlatMp4.build(video: pair.video.track, audio: audio.track);
    final read = _read(layout.head).audio;
    expect(read.durations, List.filled(16, 1024));
    _expectSamplesInPlace(assemble(layout, video: pair.video.bytes, audio: audio.bytes), read, audio.samples);
  });

  test('a version 0 mdhd too small for the duration becomes version 1', () {
    final pair = _pair();
    final fragments = [
      madeUpFragment(counts: [3], duration: (_) => 0x7fffffff, size: (_) => 10),
    ];
    final video = FlatTrack(init: pair.video.track.init, segments: madeUpSegments(fragments), fragments: fragments);
    final layout = FlatMp4.build(video: video, audio: pair.audio.track);
    final read = _read(layout.head);
    expect((read.video.mdhdVersion, read.video.mediaDuration), (1, 3 * 0x7fffffff));
    final mdhd = Boxes.at(layout.head, read.video.trak, 'mdia/mdhd');
    final data = ByteData.sublistView(layout.head);
    expect(data.getUint32(mdhd.payloadStart + 20), 16000);
    expect(data.getUint16(mdhd.payloadStart + 32), 0x55c4);
    expect(mdhd.end - mdhd.payloadStart, 36);
  });

  group('refuses', () {
    test('an init segment without a box the moov needs', () {
      final pair = _pair();
      final noStsd = initSegment(handler: 'soun', timescale: 44100, withStsd: false);
      final audio = FlatTrack(init: noStsd, segments: pair.audio.track.segments, fragments: pair.audio.track.fragments);
      expect(() => FlatMp4.build(video: pair.video.track, audio: audio), _isFormat);
      final ftypOnly = Uint8List.sublistView(pair.video.track.init, 0, 24);
      final video = FlatTrack(
        init: ftypOnly,
        segments: pair.video.track.segments,
        fragments: pair.video.track.fragments,
      );
      expect(() => FlatMp4.build(video: video, audio: pair.audio.track), _isFormat);
    });

    test('a run past the end of its segment', () {
      final pair = _pair();
      final fragments = [
        madeUpFragment(counts: [5], duration: (_) => 8000, size: (_) => 100),
      ];
      final video = FlatTrack(
        init: pair.video.track.init,
        segments: madeUpSegments(fragments, slack: -1),
        fragments: fragments,
      );
      expect(() => FlatMp4.build(video: video, audio: pair.audio.track), _isFormat);
    });

    test('a run before the end of its moof', () {
      final pair = _pair();
      final fragments = [
        madeUpFragment(counts: [5], duration: (_) => 8000, size: (_) => 100),
      ];
      final early = FragmentSamples(
        durations: fragments[0].durations,
        sizes: fragments[0].sizes,
        flags: fragments[0].flags,
        compositionOffsets: fragments[0].compositionOffsets,
        runs: [(offset: 100, count: 5)],
        moofEnd: 2000,
      );
      final video = FlatTrack(init: pair.video.track.init, segments: madeUpSegments(fragments), fragments: [early]);
      expect(() => FlatMp4.build(video: video, audio: pair.audio.track), _isFormat);
    });

    test("a fragment's data ending before its segment does", () {
      final pair = _pair();
      final fragments = [
        madeUpFragment(counts: [5], duration: (_) => 8000, size: (_) => 100),
      ];
      final video = FlatTrack(
        init: pair.video.track.init,
        segments: madeUpSegments(fragments, slack: 1),
        fragments: fragments,
      );
      expect(() => FlatMp4.build(video: video, audio: pair.audio.track), _isFormat);
    });

    // FragmentIndex reads the first moof only: its 5 samples, where the segment holds 10.
    test('a segment of two moofs', () {
      final pair = _pair();
      final first = _videoRun(5, 1);
      final second = _videoRun(5, 2);
      final segment = twoMoofs(_videoFragment([first], 30), _videoFragment([second], 31, tfdt: durationOf(first)));
      final video = TrackFile(pair.video.track.init, [segment], const [0]);
      expect(video.track.fragments.single.length, 5);
      expect(
        () => FlatMp4.build(video: video.track, audio: pair.audio.track),
        throwsA(isA<FormatException>().having((error) => error.message, 'message', contains('data ends'))),
      );
    });

    test('a first tfdt other than 0', () {
      final pair = _pair();
      final audio = TrackFile(
        pair.audio.track.init,
        [_audioFragment(_audioRun(8, 1), 20, tfdt: 2048), _audioFragment(_audioRun(8, 2), 21, tfdt: 2048 + 8 * 1024)],
        const [0, 5],
      );
      expect(
        () => FlatMp4.build(video: pair.video.track, audio: audio.track),
        throwsA(isA<FormatException>().having((error) => error.message, 'message', contains('audio fragment 0: tfdt'))),
      );
    });

    test('a gap or overlap between fragments', () {
      final pair = _pair();
      for (final (tfdt, version) in [(8 * 1024 + 1024, 1), (8 * 1024 - 1, 0)]) {
        final audio = TrackFile(
          pair.audio.track.init,
          [
            _audioFragment(_audioRun(8, 1), 20),
            fragment(
              [Run(_audioRun(8, 2), flags: 0x201)],
              tfhdFlags: 0x020038,
              defaultDuration: 1024,
              defaultFlags: _sync,
              seed: 21,
              tfdt: tfdt,
              tfdtVersion: version,
            ),
          ],
          const [0, 5],
        );
        expect(audio.track.fragments[1].baseMediaDecodeTime, tfdt);
        expect(
          () => FlatMp4.build(video: pair.video.track, audio: audio.track),
          throwsA(
            isA<FormatException>().having((error) => error.message, 'message', contains('audio fragment 1: tfdt')),
          ),
          reason: 'tfdt $tfdt',
        );
      }
    });

    test('segments and fragments that do not pair up', () {
      final pair = _pair();
      final video = FlatTrack(
        init: pair.video.track.init,
        segments: pair.video.track.segments,
        fragments: pair.video.track.fragments.take(2).toList(),
      );
      expect(() => FlatMp4.build(video: video, audio: pair.audio.track), throwsArgumentError);
    });
  });

  test('chunk offsets past 4 GiB', () {
    final pair = _pair();
    final videoFragments = [
      for (var i = 0; i < 8; i++)
        madeUpFragment(counts: [2, 1], duration: (_) => 8000, size: (k) => 1000 + k, gap: 600000000),
    ];
    final audioFragments = [
      for (var i = 0; i < 8; i++) madeUpFragment(counts: [4], duration: (_) => 1024, size: (_) => 300),
    ];
    final video = FlatTrack(
      init: pair.video.track.init,
      segments: madeUpSegments(videoFragments),
      fragments: videoFragments,
    );
    final audio = FlatTrack(
      init: pair.audio.track.init,
      segments: madeUpSegments(audioFragments, start: 900),
      fragments: audioFragments,
    );
    final layout = FlatMp4.build(video: video, audio: audio);
    expect(layout.totalSize, greaterThan(1 << 32));
    final read = _read(layout.head);
    final videoPieces = layout.pieces.where((piece) => piece.video).toList();
    final audioPieces = layout.pieces.where((piece) => !piece.video).toList();
    expect(read.video.chunkOffsets, [
      for (var i = 0; i < 8; i++)
        for (final run in videoFragments[i].runs) videoPieces[i].offset + run.offset,
    ]);
    expect(read.audio.chunkOffsets, [
      for (var i = 0; i < 8; i++) audioPieces[i].offset + audioFragments[i].runs.single.offset,
    ]);
    expect(read.video.chunkOffsets.last, greaterThan(1 << 32));
    expect(read.audio.chunkOffsets.last, greaterThan(1 << 32));
    expect(read.video.chunkRuns, [
      (1, 2, 1),
      (2, 1, 1),
      (3, 2, 1),
      (4, 1, 1),
      (5, 2, 1),
      (6, 1, 1),
      (7, 2, 1),
      (8, 1, 1),
      (9, 2, 1),
      (10, 1, 1),
      (11, 2, 1),
      (12, 1, 1),
      (13, 2, 1),
      (14, 1, 1),
      (15, 2, 1),
      (16, 1, 1),
    ]);
    final mdat = ByteData.sublistView(layout.head, read.moov.end);
    expect(mdat.getUint64(8), layout.totalSize - read.moov.end);
  });

  test('an hour of 60 fps video builds quickly', () {
    final pair = _pair();
    const segments = 720;
    final videoFragments = [
      for (var s = 0; s < segments; s++)
        madeUpFragment(
          counts: [300],
          duration: (k) => k % 3 == 2 ? 266 : 267,
          size: (k) => 100 + (k * 37 + s) % 5000,
          flags: (k) => k % 60 == 0 ? _sync : _nonSync,
          cto: (k) => const [534, 1334, 0, 267, 800][k % 5],
        ),
    ];
    final audioFragments = [
      for (var s = 0; s < segments; s++)
        madeUpFragment(counts: [235], duration: (_) => 1024, size: (k) => 200 + (k * 13 + s) % 300),
    ];
    final video = FlatTrack(
      init: pair.video.track.init,
      segments: madeUpSegments(videoFragments),
      fragments: videoFragments,
    );
    final audio = FlatTrack(
      init: pair.audio.track.init,
      segments: madeUpSegments(audioFragments, start: 900),
      fragments: audioFragments,
    );
    final clock = Stopwatch()..start();
    final layout = FlatMp4.build(video: video, audio: audio);
    clock.stop();
    expect(clock.elapsed, lessThan(const Duration(seconds: 15)));
    final read = _read(layout.head);
    expect(read.video.sizes, hasLength(216000));
    expect(read.audio.sizes, hasLength(segments * 235));
    expect(read.video.sync, hasLength(3600));
    expect(read.video.chunkOffsets, hasLength(segments));
    expect(layout.pieces, hasLength(2 * segments));
  });

  group('slices', () {
    late _Pair pair;
    late FlatLayout layout;
    late Uint8List file;

    setUp(() {
      pair = _pair();
      layout = pair.build();
      file = assemble(layout, video: pair.video.bytes, audio: pair.audio.bytes);
    });

    List<(int, ByteRange)> slices(int start, int end) => [
      for (final slice in layout.slices(ByteRange(start, end))) (layout.pieces.indexOf(slice.piece), slice.source),
    ];

    test('nothing for a range inside the head', () {
      expect(slices(0, layout.head.length - 1), isEmpty);
      expect(slices(5, 10), isEmpty);
    });

    test('the part past the head', () {
      final first = layout.pieces[0].segment.range.start;
      expect(slices(10, layout.head.length + 9), [(0, ByteRange(first, first + 9))]);
    });

    test('inside one piece, in its own file', () {
      final piece = layout.pieces[2];
      final base = piece.segment.range.start;
      expect(slices(piece.offset + 5, piece.offset + 20), [(2, ByteRange(base + 5, base + 20))]);
      expect(slices(piece.offset, piece.end - 1), [(2, piece.segment.range)]);
    });

    test('across several pieces', () {
      final from = layout.pieces[1];
      final to = layout.pieces[3];
      expect(slices(from.offset + 3, to.offset + 4), [
        (1, ByteRange(from.segment.range.start + 3, from.segment.range.end)),
        (2, layout.pieces[2].segment.range),
        (3, ByteRange(to.segment.range.start, to.segment.range.start + 4)),
      ]);
    });

    test("to the file's end and past it", () {
      final last = layout.pieces.last;
      expect(slices(layout.pieces[4].offset, layout.totalSize - 1), [
        (4, layout.pieces[4].segment.range),
        (5, last.segment.range),
      ]);
      expect(slices(layout.totalSize - 5, layout.totalSize + 1000), [
        (5, ByteRange(last.segment.range.end - 4, last.segment.range.end)),
      ]);
      expect(slices(layout.totalSize, layout.totalSize + 10), isEmpty);
    });

    test("the slices' bytes are the file's", () {
      final total = layout.totalSize;
      final points = [0, 7, layout.head.length - 1, layout.head.length, layout.head.length + 1, total - 1, total];
      for (final piece in layout.pieces) {
        points.addAll([piece.offset - 1, piece.offset, piece.offset + 1, piece.end - 1, piece.end]);
      }
      for (final start in points) {
        for (final end in points) {
          if (start < 0 || end < start) continue;
          final expected = <int>[];
          for (var at = start < layout.head.length ? layout.head.length : start; at <= end && at < total; at++) {
            expected.add(file[at]);
          }
          final got = <int>[
            for (final slice in layout.slices(ByteRange(start, end)))
              ...(slice.piece.video ? pair.video.bytes : pair.audio.bytes).sublist(
                slice.source.start,
                slice.source.end + 1,
              ),
          ];
          expect(got, expected, reason: '$start-$end');
        }
      }
    });
  });
}

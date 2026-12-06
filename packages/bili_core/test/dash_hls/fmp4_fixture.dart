import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bili_core/dash_hls.dart';
import 'package:bili_core/shared.dart';

import 'mp4_builder.dart';

List<int> _box(String type, List<int> payload) => MP4Builder.box(type, payload);

List<int> _full(String type, int version, int flags, List<int> payload) =>
    MP4Builder.box(type, [...MP4Builder.be32(version << 24 | flags), ...payload]);

List<int> _u32(int value) => MP4Builder.be32(value & 0xffffffff);

List<int> _u64(int value) => MP4Builder.be64(value);

List<int> _fourcc(String type) => ascii.encode(type);

const _matrix = [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000];

/// A sample as a fixture `moof` describes it; [size] bytes of it go into the `mdat`.
final class Smp {
  const Smp(this.duration, this.size, {this.flags = 0, this.cto = 0});

  final int duration;
  final int size;
  final int flags;

  /// Written as its low 32 bits, so a version 0 run can carry a value a signed read would take as negative.
  final int cto;
}

/// One `trun`; [flags] decides which fields it writes. With 0x1 its data offset is [dataOffset], or by default where
/// its data really is: right after the previous run's, past the `mdat` header.
final class Run {
  const Run(this.samples, {this.flags = 0x301, this.version = 0, this.firstSampleFlags = 0, this.dataOffset});

  final List<Smp> samples;
  final int flags;
  final int version;
  final int firstSampleFlags;
  final int? dataOffset;
}

final class Fragment {
  const Fragment({required this.bytes, required this.samples, required this.moofStart, required this.moofEnd});

  /// The whole segment: anything before the moof, the moof, the mdat.
  final Uint8List bytes;

  /// Each sample's bytes, in order.
  final List<Uint8List> samples;
  final int moofStart;
  final int moofEnd;
}

/// A DASH media segment of one `traf` (or [trafCount] copies of it), its `tfdt` saying [tfdt] (none when null).
Fragment fragment(
  List<Run> runs, {
  int tfhdFlags = 0x020000,
  int trackId = 1,
  int descriptionIndex = 1,
  int defaultDuration = 0,
  int defaultSize = 0,
  int defaultFlags = 0,
  int baseDataOffset = 0,
  List<int> before = const [],
  int trafCount = 1,
  int seed = 1,
  int? tfdt = 0,
  int tfdtVersion = 1,
}) {
  List<int> moof(List<int> offsets) {
    final traf = _box('traf', [
      ..._full('tfhd', 0, tfhdFlags, [
        ..._u32(trackId),
        if (tfhdFlags & 0x1 != 0) ..._u64(baseDataOffset),
        if (tfhdFlags & 0x2 != 0) ..._u32(descriptionIndex),
        if (tfhdFlags & 0x8 != 0) ..._u32(defaultDuration),
        if (tfhdFlags & 0x10 != 0) ..._u32(defaultSize),
        if (tfhdFlags & 0x20 != 0) ..._u32(defaultFlags),
      ]),
      if (tfdt != null) ..._full('tfdt', tfdtVersion, 0, tfdtVersion == 1 ? _u64(tfdt) : _u32(tfdt)),
      for (var i = 0; i < runs.length; i++)
        ..._full('trun', runs[i].version, runs[i].flags, [
          ..._u32(runs[i].samples.length),
          if (runs[i].flags & 0x1 != 0) ..._u32(offsets[i]),
          if (runs[i].flags & 0x4 != 0) ..._u32(runs[i].firstSampleFlags),
          for (final sample in runs[i].samples) ...[
            if (runs[i].flags & 0x100 != 0) ..._u32(sample.duration),
            if (runs[i].flags & 0x200 != 0) ..._u32(sample.size),
            if (runs[i].flags & 0x400 != 0) ..._u32(sample.flags),
            if (runs[i].flags & 0x800 != 0) ..._u32(sample.cto),
          ],
        ]),
    ]);
    return _box('moof', [..._full('mfhd', 0, 0, _u32(seed)), for (var i = 0; i < trafCount; i++) ...traf]);
  }

  final moofSize = moof(List.filled(runs.length, 0)).length;
  final offsets = <int>[];
  var cursor = moofSize + 8;
  for (final run in runs) {
    offsets.add(run.dataOffset ?? cursor);
    for (final sample in run.samples) {
      cursor += sample.size;
    }
  }
  final random = Random(seed);
  final samples = [
    for (final run in runs)
      for (final sample in run.samples) Uint8List.fromList(List.generate(sample.size, (_) => random.nextInt(256))),
  ];
  final bytes = Uint8List.fromList([
    ...before,
    ...moof(offsets),
    ..._box('mdat', [for (final sample in samples) ...sample]),
  ]);
  return Fragment(bytes: bytes, samples: samples, moofStart: before.length, moofEnd: before.length + moofSize);
}

/// One segment holding [first]'s fragment and then [second]'s, `moof` and `mdat` each.
Fragment twoMoofs(Fragment first, Fragment second) => Fragment(
  bytes: Uint8List.fromList([...first.bytes, ...second.bytes]),
  samples: [...first.samples, ...second.samples],
  moofStart: first.moofStart,
  moofEnd: first.moofEnd,
);

/// The sum of [samples]' durations, where the next fragment's `tfdt` is.
int durationOf(Iterable<Smp> samples) => samples.fold(0, (sum, sample) => sum + sample.duration);

List<int> stypBox() => _box('styp', [..._fourcc('msdh'), ..._u32(0), ..._fourcc('msdh'), ..._fourcc('msix')]);

List<int> sidxBox() => MP4Builder.sidx(version: 0, timescale: 1000, earliest: 0, firstOffset: 0, refs: [(4000, 5000)]);

List<int> videoEntry() => _full('stsd', 0, 0, [
  ..._u32(1),
  ..._box('hvc1', [
    ...MP4Builder.zeros(6),
    ...MP4Builder.be16(1),
    ...List.generate(70, (i) => i * 7 & 0xff),
    ..._box('hvcC', [1, 2, 3, 4, 5, 6]),
    ..._box('dvcC', [1, 0, 0x10, 0x3f, 0, 0, 0, 0]),
    ..._box('colr', [..._fourcc('nclx'), 0, 9, 0, 16, 0, 9, 0x80]),
  ]),
]);

List<int> audioEntry() => _full('stsd', 0, 0, [
  ..._u32(1),
  ..._box('mp4a', [
    ...MP4Builder.zeros(6),
    ...MP4Builder.be16(1),
    ...MP4Builder.zeros(8),
    ...MP4Builder.be16(2),
    ...MP4Builder.be16(16),
    ...MP4Builder.zeros(4),
    ..._u32(44100 << 16),
    ..._box('esds', [0, 0, 0, 0, 3, 0x19, 0, 2, 0, 4, 0x11, 0x40, 0x15]),
  ]),
]);

/// A DASH init segment of one track, shaped as Bilibili's: [edits] are (segment_duration, media_time), the
/// fragmented file's single "to the end" edit by default; null leaves out `edts`, and a null [trex] `mvex`.
Uint8List initSegment({
  required String handler,
  required int timescale,
  int movieTimescale = 1000,
  int movieDuration = 15000,
  int trackDuration = 15000,
  int mvhdVersion = 0,
  int tkhdVersion = 0,
  int mdhdVersion = 0,
  int elstVersion = 0,
  List<(int, int)>? edits = const [(0, 0)],
  SampleDefaults? trex = SampleDefaults.none,
  String major = 'iso5',
  List<String> compatible = const ['iso6', 'mp41'],
  int trackId = 1,
  List<int> after = const [],
  bool withStsd = true,
}) {
  final mvhd = _full('mvhd', mvhdVersion, 0, [
    ...(mvhdVersion == 1 ? [..._u64(1), ..._u64(2)] : [..._u32(1), ..._u32(2)]),
    ..._u32(movieTimescale),
    ...(mvhdVersion == 1 ? _u64(movieDuration) : _u32(movieDuration)),
    ..._u32(0x00010000),
    ...MP4Builder.be16(0x0100),
    ...MP4Builder.zeros(10),
    for (final value in _matrix) ..._u32(value),
    ...MP4Builder.zeros(24),
    ..._u32(trackId + 1),
  ]);
  final tkhd = _full('tkhd', tkhdVersion, 7, [
    ...(tkhdVersion == 1 ? [..._u64(1), ..._u64(2)] : [..._u32(1), ..._u32(2)]),
    ..._u32(trackId),
    ..._u32(0),
    ...(tkhdVersion == 1 ? _u64(trackDuration) : _u32(trackDuration)),
    ...MP4Builder.zeros(8),
    ...MP4Builder.be16(0),
    ...MP4Builder.be16(0),
    ...MP4Builder.be16(handler == 'soun' ? 0x0100 : 0),
    ...MP4Builder.be16(0),
    for (final value in _matrix) ..._u32(value),
    ..._u32(handler == 'vide' ? 1920 << 16 : 0),
    ..._u32(handler == 'vide' ? 1080 << 16 : 0),
  ]);
  final edts = edits == null
      ? <int>[]
      : _box(
          'edts',
          _full('elst', elstVersion, 0, [
            ..._u32(edits.length),
            for (final (duration, time) in edits) ...[
              ...(elstVersion == 1 ? [..._u64(duration), ..._u64(time)] : [..._u32(duration), ..._u32(time)]),
              ...MP4Builder.be16(1),
              ...MP4Builder.be16(0),
            ],
          ]),
        );
  final mdhd = _full('mdhd', mdhdVersion, 0, [
    ...(mdhdVersion == 1 ? [..._u64(1), ..._u64(2)] : [..._u32(1), ..._u32(2)]),
    ..._u32(timescale),
    ...(mdhdVersion == 1 ? _u64(0) : _u32(0)),
    ...MP4Builder.be16(0x55c4),
    ...MP4Builder.be16(0),
  ]);
  final hdlr = _full('hdlr', 0, 0, [
    ..._u32(0),
    ..._fourcc(handler),
    ...MP4Builder.zeros(12),
    ...utf8.encode(handler == 'vide' ? 'VideoHandler' : 'SoundHandler'),
    0,
  ]);
  final stbl = _box('stbl', [
    if (withStsd) ...(handler == 'vide' ? videoEntry() : audioEntry()),
    ..._full('stts', 0, 0, _u32(0)),
    ..._full('stsc', 0, 0, _u32(0)),
    ..._full('stsz', 0, 0, [..._u32(0), ..._u32(0)]),
    ..._full('stco', 0, 0, _u32(0)),
  ]);
  final minf = _box('minf', [
    ...(handler == 'vide' ? _full('vmhd', 0, 1, MP4Builder.zeros(8)) : _full('smhd', 0, 0, MP4Builder.zeros(4))),
    ..._box('dinf', _full('dref', 0, 0, [..._u32(1), ..._full('url ', 0, 1, [])])),
    ...stbl,
  ]);
  final trak = _box('trak', [
    ...tkhd,
    ...edts,
    ..._box('mdia', [...mdhd, ...hdlr, ...minf]),
  ]);
  final mvex = trex == null
      ? <int>[]
      : _box('mvex', [
          ..._full('mehd', 0, 0, _u32(movieDuration)),
          ..._full('trex', 0, 0, [
            ..._u32(trackId),
            ..._u32(1),
            ..._u32(trex.duration),
            ..._u32(trex.size),
            ..._u32(trex.flags),
          ]),
        ]);
  return Uint8List.fromList([
    ..._box('ftyp', [..._fourcc(major), ..._u32(0x200), for (final brand in compatible) ..._fourcc(brand)]),
    ..._box('moov', [...mvhd, ...trak, ..._box('udta', _full('meta', 0, 0, MP4Builder.zeros(12))), ...mvex]),
    ...after,
  ]);
}

/// A whole track file (init segment, then its media segments) and what [FlatMp4.build] takes from it.
final class TrackFile {
  TrackFile._(this.bytes, this.track, this.samples);

  factory TrackFile(Uint8List init, List<Fragment> fragments, List<double> startTimes) {
    final bytes = <int>[...init];
    final segments = <MediaSegment>[];
    for (var i = 0; i < fragments.length; i++) {
      final start = bytes.length;
      bytes.addAll(fragments[i].bytes);
      final next = i + 1 < startTimes.length ? startTimes[i + 1] : startTimes[i] + 5;
      segments.add(
        MediaSegment(
          index: i,
          range: ByteRange(start, bytes.length - 1),
          startTime: startTimes[i],
          duration: next - startTimes[i],
        ),
      );
    }
    final defaults = FragmentIndex.defaultsOf(init);
    final track = FlatTrack(
      init: init,
      segments: segments,
      fragments: [for (final fragment in fragments) FragmentIndex.parse(fragment.bytes, defaults: defaults)],
    );
    return TrackFile._(Uint8List.fromList(bytes), track, [for (final fragment in fragments) ...fragment.samples]);
  }

  final Uint8List bytes;
  final FlatTrack track;

  /// Every sample's bytes, in decode order.
  final List<Uint8List> samples;
}

/// The plain file itself: [layout]'s head, then each piece's bytes from its own track's file.
Uint8List assemble(FlatLayout layout, {required Uint8List video, required Uint8List audio}) {
  final out = BytesBuilder(copy: false)..add(layout.head);
  for (final piece in layout.pieces) {
    final source = piece.video ? video : audio;
    out.add(Uint8List.sublistView(source, piece.segment.range.start, piece.segment.range.end + 1));
  }
  return out.takeBytes();
}

/// [FragmentSamples] made up directly, for files too big to write out: [counts] samples per run, every run's data
/// back to back from [moofEnd].
FragmentSamples madeUpFragment({
  required List<int> counts,
  required int Function(int) duration,
  required int Function(int) size,
  int Function(int)? flags,
  int Function(int)? cto,
  int moofEnd = 2000,
  int gap = 0,
}) {
  final total = counts.fold(0, (sum, count) => sum + count);
  final durations = Uint32List(total);
  final sizes = Uint32List(total);
  final sampleFlags = Uint32List(total);
  final offsets = Int32List(total);
  for (var i = 0; i < total; i++) {
    durations[i] = duration(i);
    sizes[i] = size(i);
    sampleFlags[i] = flags?.call(i) ?? 0;
    offsets[i] = cto?.call(i) ?? 0;
  }
  final runs = <({int offset, int count})>[];
  var cursor = moofEnd + 8;
  var sample = 0;
  for (final count in counts) {
    runs.add((offset: cursor, count: count));
    for (var k = sample; k < sample + count; k++) {
      cursor += sizes[k];
    }
    cursor += gap;
    sample += count;
  }
  return FragmentSamples(
    durations: durations,
    sizes: sizes,
    flags: sampleFlags,
    compositionOffsets: offsets,
    runs: runs,
    moofEnd: moofEnd,
  );
}

/// Segment ranges laid back to back from [start], each just long enough for its fragment's data plus [slack].
List<MediaSegment> madeUpSegments(
  List<FragmentSamples> fragments, {
  int start = 1000,
  double every = 5,
  int slack = 0,
}) {
  final segments = <MediaSegment>[];
  var cursor = start;
  for (var i = 0; i < fragments.length; i++) {
    final last = fragments[i].runs.last;
    var end = last.offset;
    final before = fragments[i].runs.take(fragments[i].runs.length - 1).fold(0, (sum, run) => sum + run.count);
    for (var k = before; k < before + last.count; k++) {
      end += fragments[i].sizes[k];
    }
    final length = end + slack;
    segments.add(
      MediaSegment(index: i, range: ByteRange(cursor, cursor + length - 1), startTime: i * every, duration: every),
    );
    cursor += length;
  }
  return segments;
}

/// The boxes of a file read back for checks.
abstract final class Boxes {
  static List<BoxHeader> top(Uint8List bytes) => BoxReader.boxes(bytes, from: 0, to: bytes.length);

  static List<BoxHeader> children(Uint8List bytes, BoxHeader parent) =>
      BoxReader.boxes(bytes, from: parent.payloadStart, to: parent.end);

  /// The first box down [path] ("mdia/minf/stbl") from [parent], or null.
  static BoxHeader? find(Uint8List bytes, BoxHeader parent, String path) {
    BoxHeader? box = parent;
    for (final type in path.split('/')) {
      box = children(bytes, box!).where((child) => child.type == type).firstOrNull;
      if (box == null) return null;
    }
    return box;
  }

  static BoxHeader at(Uint8List bytes, BoxHeader parent, String path) => find(bytes, parent, path)!;

  static Uint8List raw(Uint8List bytes, BoxHeader box) => Uint8List.sublistView(bytes, box.start, box.end);
}

/// One `trak` of the plain file, its tables expanded per sample.
final class ReadTrack {
  ReadTrack(this.bytes, this.trak) : _data = ByteData.sublistView(bytes) {
    final tkhd = Boxes.at(bytes, trak, 'tkhd');
    final tkhdV1 = bytes[tkhd.payloadStart] == 1;
    trackId = _data.getUint32(tkhd.payloadStart + (tkhdV1 ? 20 : 12));
    trackDuration = _wide(tkhd.payloadStart + (tkhdV1 ? 28 : 20), tkhdV1);

    final elst = Boxes.find(bytes, trak, 'edts/elst');
    if (elst != null) {
      final v1 = bytes[elst.payloadStart] == 1;
      final count = _data.getUint32(elst.payloadStart + 4);
      for (var i = 0; i < count; i++) {
        final at = elst.payloadStart + 8 + i * (v1 ? 20 : 12);
        edits.add((_wide(at, v1), v1 ? _data.getInt64(at + 8) : _data.getInt32(at + 4)));
      }
    }

    final mdhd = Boxes.at(bytes, trak, 'mdia/mdhd');
    mdhdVersion = bytes[mdhd.payloadStart];
    mediaDuration = _wide(mdhd.payloadStart + (mdhdVersion == 1 ? 24 : 16), mdhdVersion == 1);

    final stbl = Boxes.at(bytes, trak, 'mdia/minf/stbl');
    stblTypes = [for (final box in Boxes.children(bytes, stbl)) box.type];
    stsd = Boxes.raw(bytes, Boxes.at(bytes, stbl, 'stsd'));

    for (final (count, value) in _pairs(Boxes.at(bytes, stbl, 'stts'))) {
      durations.addAll(List.filled(count, value));
    }
    final ctts = Boxes.find(bytes, stbl, 'ctts');
    if (ctts != null) {
      cttsVersion = bytes[ctts.payloadStart];
      offsets = [
        for (final (count, value) in _pairs(ctts)) ...List.filled(count, cttsVersion == 1 ? value.toSigned(32) : value),
      ];
    }
    final stss = Boxes.find(bytes, stbl, 'stss');
    if (stss != null) {
      final count = _data.getUint32(stss.payloadStart + 4);
      sync = [for (var i = 0; i < count; i++) _data.getUint32(stss.payloadStart + 8 + 4 * i)];
    }

    final stsz = Boxes.at(bytes, stbl, 'stsz');
    stszSize = _data.getUint32(stsz.payloadStart + 4);
    final sampleCount = _data.getUint32(stsz.payloadStart + 8);
    sizes = [
      for (var i = 0; i < sampleCount; i++) stszSize != 0 ? stszSize : _data.getUint32(stsz.payloadStart + 12 + 4 * i),
    ];

    final stsc = Boxes.at(bytes, stbl, 'stsc');
    final stscCount = _data.getUint32(stsc.payloadStart + 4);
    for (var i = 0; i < stscCount; i++) {
      final at = stsc.payloadStart + 8 + 12 * i;
      chunkRuns.add((_data.getUint32(at), _data.getUint32(at + 4), _data.getUint32(at + 8)));
    }
    final co64 = Boxes.at(bytes, stbl, 'co64');
    final chunkCount = _data.getUint32(co64.payloadStart + 4);
    chunkOffsets = [for (var i = 0; i < chunkCount; i++) _data.getUint64(co64.payloadStart + 8 + 8 * i)];

    var sample = 0;
    for (var chunk = 1; chunk <= chunkOffsets.length; chunk++) {
      final perChunk = chunkRuns.lastWhere((entry) => entry.$1 <= chunk).$2;
      var at = chunkOffsets[chunk - 1];
      for (var i = 0; i < perChunk; i++, sample++) {
        positions.add(at);
        at += sizes[sample];
      }
    }
  }

  final Uint8List bytes;
  final BoxHeader trak;
  final ByteData _data;

  late final int trackId;
  late final int trackDuration;
  final edits = <(int, int)>[];
  late final int mdhdVersion;
  late final int mediaDuration;
  late final List<String> stblTypes;
  late final Uint8List stsd;
  final durations = <int>[];
  int? cttsVersion;
  List<int>? offsets;

  /// Null when every sample is a sync sample.
  List<int>? sync;
  late final int stszSize;
  late final List<int> sizes;

  /// (first_chunk, samples_per_chunk, sample_description_index).
  final chunkRuns = <(int, int, int)>[];
  late final List<int> chunkOffsets;

  /// Where each sample starts in the file, from stsc, co64 and stsz.
  final positions = <int>[];

  int _wide(int at, bool v1) => v1 ? _data.getUint64(at) : _data.getUint32(at);

  List<(int, int)> _pairs(BoxHeader box) {
    final count = _data.getUint32(box.payloadStart + 4);
    return [
      for (var i = 0; i < count; i++)
        (_data.getUint32(box.payloadStart + 8 + 8 * i), _data.getUint32(box.payloadStart + 12 + 8 * i)),
    ];
  }
}

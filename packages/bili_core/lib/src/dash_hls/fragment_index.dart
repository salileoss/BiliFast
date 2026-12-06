import 'dart:typed_data';

import 'box_reader.dart';

/// One DASH segment's samples, as its `moof` lists them: what a plain MP4's sample tables need, read without the
/// segment's media.
final class FragmentSamples {
  const FragmentSamples({
    required this.durations,
    required this.sizes,
    required this.flags,
    required this.compositionOffsets,
    required this.runs,
    required this.moofEnd,
    this.baseMediaDecodeTime,
  });

  /// In the track's timescale, one per sample.
  final Uint32List durations;
  final Uint32List sizes;

  /// ISO sample flags; a sample with bit 0x10000 (sample_is_non_sync_sample) set is not a keyframe.
  final Uint32List flags;

  /// Signed, as a version 1 `trun` carries them.
  final Int32List compositionOffsets;

  /// Each `trun` in order: where its first sample's data starts, in bytes from the segment's first byte, and how many
  /// samples it holds. The counts add up to the sample count.
  final List<({int offset, int count})> runs;

  /// Where the `moof` ends, from the segment's first byte.
  final int moofEnd;

  /// The `tfdt`'s decode time of the first sample, in the track's timescale; null when the `traf` has none.
  final int? baseMediaDecodeTime;

  int get length => durations.length;
}

/// A track's `trex` box (in the init segment's `mvex`): what its samples are when neither their fragment's `tfhd` nor
/// `trun` says.
final class SampleDefaults {
  const SampleDefaults({this.duration = 0, this.size = 0, this.flags = 0});

  static const none = SampleDefaults();

  final int duration;
  final int size;
  final int flags;
}

abstract final class FragmentIndex {
  static const _beforeMoof = {'styp', 'sidx', 'prft', 'emsg', 'free'};

  /// A real segment's moof lists a few hundred samples; a `trun` with no per-sample fields could otherwise size the
  /// tables from four unchecked bytes.
  static const _maxSamples = 1 << 20;

  static const _maxInt = 0x7fffffffffffffff;

  /// The `trex` defaults in [init] (the track's `ftyp` and `moov`, anything after them ignored); [SampleDefaults.none]
  /// when it has none. Throws [FormatException] for a `trex` too short to hold them.
  static SampleDefaults defaultsOf(Uint8List init) {
    final moov = _first(BoxReader.boxes(init, from: 0, to: init.length), 'moov');
    final mvex = moov == null ? null : _first(_children(init, moov), 'mvex');
    final trex = mvex == null ? null : _first(_children(init, mvex), 'trex');
    if (trex == null) return SampleDefaults.none;
    if (trex.end - trex.payloadStart < 24) throw const FormatException('trex too short');
    final data = ByteData.sublistView(init);
    return SampleDefaults(
      duration: data.getUint32(trex.payloadStart + 12),
      size: data.getUint32(trex.payloadStart + 16),
      flags: data.getUint32(trex.payloadStart + 20),
    );
  }

  /// How many of a segment's first bytes hold its `moof` (with any `styp`, `sidx`, `prft` or `emsg` before it), read
  /// from [head], the segment's first bytes; null when [head] is too short to tell. Throws [FormatException] when the
  /// segment does not start that way.
  static int? moofEnd(Uint8List head) => _moof(head)?.end;

  /// [head] holds the segment's first bytes through at least [moofEnd]. Throws [FormatException] for a `moof` whose
  /// sample data it can't place within the segment (an explicit base offset, more than one `traf`), a version 0
  /// composition offset above 2^31 - 1, a run whose data would start inside the `moof`, or a `tfdt` too short or
  /// past 2^63 - 1.
  static FragmentSamples parse(Uint8List head, {SampleDefaults defaults = SampleDefaults.none}) {
    final moof = _moof(head);
    if (moof == null || moof.end > head.length) throw const FormatException('the head ends inside the moof');
    final trafs = _tiled(head, moof).where((box) => box.type == 'traf').toList();
    if (trafs.length != 1) throw FormatException('${trafs.length} traf boxes in one moof');
    final boxes = _tiled(head, trafs.single);
    final tfhd = _first(boxes, 'tfhd');
    if (tfhd == null) throw const FormatException('traf without tfhd');
    final data = ByteData.sublistView(head);

    if (tfhd.end - tfhd.payloadStart < 8) throw const FormatException('tfhd too short');
    final tfhdFlags = data.getUint32(tfhd.payloadStart) & 0xffffff;
    if (tfhdFlags & 0x1 != 0) throw const FormatException('tfhd with an explicit base data offset');
    var at = tfhd.payloadStart + 8;
    if (tfhdFlags & 0x2 != 0) at += 4;
    int field(int flag, int fallback) {
      if (tfhdFlags & flag == 0) return fallback;
      if (at + 4 > tfhd.end) throw const FormatException('tfhd too short');
      final value = data.getUint32(at);
      at += 4;
      return value;
    }

    final defaultDuration = field(0x8, defaults.duration);
    final defaultSize = field(0x10, defaults.size);
    final defaultFlags = field(0x20, defaults.flags);
    final baseMediaDecodeTime = _decodeTime(head, _first(boxes, 'tfdt'));

    final truns = boxes.where((box) => box.type == 'trun').toList();
    var total = 0;
    for (final trun in truns) {
      if (trun.end - trun.payloadStart < 8) throw const FormatException('trun too short');
      final flags = data.getUint32(trun.payloadStart) & 0xffffff;
      final count = data.getUint32(trun.payloadStart + 4);
      final fixed = 8 + (flags & 0x1 != 0 ? 4 : 0) + (flags & 0x4 != 0 ? 4 : 0);
      final perSample = 4 * _bits(flags & 0xf00);
      if (count > _maxSamples || fixed + count * perSample > trun.end - trun.payloadStart) {
        throw const FormatException('trun holds fewer samples than it counts');
      }
      total += count;
      if (total > _maxSamples) throw FormatException('$total samples in one moof');
    }

    final durations = Uint32List(total);
    final sizes = Uint32List(total);
    final sampleFlags = Uint32List(total);
    final offsets = Int32List(total);
    final runs = <({int offset, int count})>[];
    var sample = 0;
    // Single traf: with default-base-is-moof or neither base flag, the base is the moof's first byte.
    var cursor = moof.start;
    for (final trun in truns) {
      final version = head[trun.payloadStart];
      final flags = data.getUint32(trun.payloadStart) & 0xffffff;
      final count = data.getUint32(trun.payloadStart + 4);
      var at = trun.payloadStart + 8;
      if (flags & 0x1 != 0) {
        cursor = moof.start + data.getInt32(at);
        at += 4;
      }
      int? first;
      if (flags & 0x4 != 0) {
        first = data.getUint32(at);
        at += 4;
      }
      if (cursor < moof.end) throw const FormatException('a run starts inside the moof');
      runs.add((offset: cursor, count: count));
      for (var i = 0; i < count; i++, sample++) {
        var duration = defaultDuration;
        var size = defaultSize;
        var flagsOfSample = defaultFlags;
        var offset = 0;
        if (flags & 0x100 != 0) {
          duration = data.getUint32(at);
          at += 4;
        }
        if (flags & 0x200 != 0) {
          size = data.getUint32(at);
          at += 4;
        }
        if (flags & 0x400 != 0) {
          flagsOfSample = data.getUint32(at);
          at += 4;
        }
        if (flags & 0x800 != 0) {
          if (version == 0) {
            offset = data.getUint32(at);
            if (offset > 0x7fffffff) throw const FormatException('version 0 composition offset above 2^31 - 1');
          } else {
            offset = data.getInt32(at);
          }
          at += 4;
        }
        if (i == 0 && first != null) flagsOfSample = first;
        durations[sample] = duration;
        sizes[sample] = size;
        sampleFlags[sample] = flagsOfSample;
        offsets[sample] = offset;
        cursor += size;
      }
    }
    return FragmentSamples(
      durations: durations,
      sizes: sizes,
      flags: sampleFlags,
      compositionOffsets: offsets,
      runs: runs,
      moofEnd: moof.end,
      baseMediaDecodeTime: baseMediaDecodeTime,
    );
  }

  static int? _decodeTime(Uint8List head, BoxHeader? tfdt) {
    if (tfdt == null) return null;
    final wide = tfdt.end - tfdt.payloadStart >= 4 && head[tfdt.payloadStart] == 1;
    if (tfdt.end - tfdt.payloadStart < (wide ? 12 : 8)) throw const FormatException('tfdt too short');
    final data = ByteData.sublistView(head);
    final time = wide ? data.getUint64(tfdt.payloadStart + 4) : data.getUint32(tfdt.payloadStart + 4);
    // getUint64 reads a value past Int64 back negative.
    if (time < 0) throw const FormatException('tfdt past 2^63 - 1');
    return time;
  }

  static BoxHeader? _moof(Uint8List head) {
    final data = ByteData.sublistView(head);
    var offset = 0;
    while (true) {
      if (head.length - offset < 8) return null;
      var size = data.getUint32(offset);
      var header = 8;
      final type = BoxReader.type(head, offset + 4);
      if (type != 'moof' && !_beforeMoof.contains(type)) throw FormatException('$type before the moof');
      if (size == 1) {
        if (head.length - offset < 16) return null;
        size = data.getInt64(offset + 8);
        header = 16;
      }
      // Size 0 (to the end of the file) can't be skipped, and a 64-bit size past Int64 reads back negative.
      if (size < header || size > _maxInt - offset) throw FormatException('$type box of $size bytes');
      if (type == 'moof') return BoxHeader(type: type, start: offset, headerSize: header, end: offset + size);
      offset += size;
    }
  }

  /// [parent]'s children, which must fill it exactly: [BoxReader.boxes] stops quietly at a broken box, which here
  /// would drop samples.
  static List<BoxHeader> _tiled(Uint8List bytes, BoxHeader parent) {
    final boxes = _children(bytes, parent);
    final end = boxes.isEmpty ? parent.payloadStart : boxes.last.end;
    if (end != parent.end) throw FormatException('broken box inside ${parent.type}');
    return boxes;
  }

  static List<BoxHeader> _children(Uint8List bytes, BoxHeader parent) =>
      BoxReader.boxes(bytes, from: parent.payloadStart, to: parent.end);

  static BoxHeader? _first(List<BoxHeader> boxes, String type) => boxes.where((box) => box.type == type).firstOrNull;

  static int _bits(int value) {
    var count = 0;
    for (var rest = value; rest != 0; rest &= rest - 1) {
      count++;
    }
    return count;
  }
}

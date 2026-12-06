import 'dart:typed_data';

import '../shared/byte_range.dart';
import '../shared/media_segment.dart';
import 'box_reader.dart';
import 'fragment_index.dart';

/// One track of a fragmented DASH file, as [FlatMp4.build] needs it.
final class FlatTrack {
  const FlatTrack({required this.init, required this.segments, required this.fragments});

  /// The track's file from its first byte through at least its `moov`, as served (hev1 renamed to hvc1 where the
  /// playlists' copy was); a `sidx` after the `moov` is ignored.
  final Uint8List init;

  /// In time order, with their byte ranges in the track's own file.
  final List<MediaSegment> segments;

  /// One per segment, in the same order.
  final List<FragmentSamples> fragments;
}

/// A segment of one track, whole and unchanged, at [offset] in the plain file.
final class FlatPiece {
  const FlatPiece({required this.video, required this.segment, required this.offset});

  final bool video;
  final MediaSegment segment;
  final int offset;

  int get length => segment.range.length;

  /// Exclusive.
  int get end => offset + length;
}

final class FlatLayout {
  const FlatLayout({required this.head, required this.pieces});

  /// `ftyp`, `moov` and the `mdat` header: the file's first bytes, served from memory.
  final Uint8List head;

  /// In the order they sit in `mdat`, back to back from the end of [head].
  final List<FlatPiece> pieces;

  int get totalSize => pieces.isEmpty ? head.length : pieces.last.end;

  /// The pieces [range] covers past [head], in order, each with the bytes it needs in its own track's file.
  List<({FlatPiece piece, ByteRange source})> slices(ByteRange range) {
    final from = range.start < head.length ? head.length : range.start;
    var low = 0;
    var high = pieces.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (pieces[middle].end <= from) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    final result = <({FlatPiece piece, ByteRange source})>[];
    for (var i = low; i < pieces.length && pieces[i].offset <= range.end; i++) {
      final piece = pieces[i];
      final start = (from > piece.offset ? from : piece.offset) - piece.offset;
      final end = (range.end < piece.end ? range.end : piece.end - 1) - piece.offset;
      final base = piece.segment.range.start;
      result.add((piece: piece, source: ByteRange(base + start, base + end)));
    }
    return result;
  }
}

/// A plain (non-fragmented) MP4 over a video and an audio DASH file: AVPlayer plays it above 2.0× with every frame and
/// the sound, where it shows only keyframes from the HLS playlists. Its `moov` holds full sample tables built from the
/// init segments and each segment's `moof`; its `mdat` is the files' own segments laid end to end in time order.
abstract final class FlatMp4 {
  static final _droppedBrands = {_fourcc('dash'), _fourcc('msdh'), _fourcc('msix')};

  /// Throws [FormatException] when an init segment lacks a box the `moov` needs, a fragment's runs don't lie within
  /// its segment or its data doesn't end at the segment's end (a second `moof` would hold samples the tables miss), or
  /// a fragment's `tfdt` isn't where the track's samples before it end (the HLS playlists place fragments by it, the
  /// plain file by the durations from 0); [ArgumentError] when a track's segments and fragments don't pair up.
  static FlatLayout build({required FlatTrack video, required FlatTrack audio}) {
    final videoInit = _Init.read(video.init, 'video');
    final audioInit = _Init.read(audio.init, 'audio');
    final videoSamples = _Summary.of(video, 'video');
    final audioSamples = _Summary.of(audio, 'audio');
    final timescale = videoInit.movieTimescale;
    final videoDuration = _trackDuration(videoInit, videoSamples, timescale);
    final audioDuration = _trackDuration(audioInit, audioSamples, timescale);

    final out = _Writer(
      4096 + video.init.length + audio.init.length + videoSamples.tableBytes + audioSamples.tableBytes,
    );
    _writeFtyp(out, videoInit);
    final moov = out.begin('moov');
    final mvhd = out.length;
    out.copy(video.init, videoInit.mvhd);
    final mvhdPayload = mvhd + videoInit.mvhd.headerSize;
    final mvhdV1 = videoInit.bytes[videoInit.mvhd.payloadStart] == 1;
    out.setU32(mvhdPayload + (mvhdV1 ? 108 : 96), 3);
    if (videoInit.movieDuration == 0) {
      final longer = videoDuration > audioDuration ? videoDuration : audioDuration;
      _setDuration(out, mvhdPayload + (mvhdV1 ? 24 : 16), longer, wide: mvhdV1);
    }
    final videoChunks = _writeTrak(
      out,
      videoInit,
      video,
      videoSamples,
      trackId: 1,
      duration: videoDuration,
      timescale: timescale,
    );
    final audioChunks = _writeTrak(
      out,
      audioInit,
      audio,
      audioSamples,
      trackId: 2,
      duration: audioDuration,
      timescale: timescale,
    );
    out.end(moov);

    var media = 0;
    for (final segment in video.segments) {
      media += segment.range.length;
    }
    for (final segment in audio.segments) {
      media += segment.range.length;
    }
    out.u32(1);
    out.u32(_fourcc('mdat'));
    out.u64(16 + media);

    final videoOffsets = List<int>.filled(video.segments.length, 0);
    final audioOffsets = List<int>.filled(audio.segments.length, 0);
    final pieces = <FlatPiece>[];
    var offset = out.length;
    var v = 0;
    var a = 0;
    while (v < video.segments.length || a < audio.segments.length) {
      final isVideo =
          a == audio.segments.length ||
          (v < video.segments.length && video.segments[v].startTime <= audio.segments[a].startTime);
      final segment = isVideo ? video.segments[v] : audio.segments[a];
      if (isVideo) {
        videoOffsets[v++] = offset;
      } else {
        audioOffsets[a++] = offset;
      }
      pieces.add(FlatPiece(video: isVideo, segment: segment, offset: offset));
      offset += segment.range.length;
    }
    _fillChunks(out, videoChunks, video.fragments, videoOffsets);
    _fillChunks(out, audioChunks, audio.fragments, audioOffsets);
    return FlatLayout(head: out.take(), pieces: List.unmodifiable(pieces));
  }

  /// The track's duration in the movie's [timescale]: its `tkhd`'s, or, where that is 0, its samples' less the edit's
  /// start.
  static int _trackDuration(_Init init, _Summary samples, int timescale) {
    final own = init.trackDuration;
    if (own > 0) return _rescale(own, from: init.movieTimescale, to: timescale);
    final shown = samples.duration - init.mediaTime;
    return shown <= 0 ? 0 : _rescale(shown, from: init.mediaTimescale, to: timescale);
  }

  static int _rescale(int value, {required int from, required int to}) =>
      from == to ? value : (value * to / from).round();

  static void _setDuration(_Writer out, int at, int value, {required bool wide}) {
    if (wide) {
      out.setU64(at, value);
    } else if (value > 0xffffffff) {
      throw FormatException('duration $value does not fit a version 0 box');
    } else {
      out.setU32(at, value);
    }
  }

  static void _writeFtyp(_Writer out, _Init video) {
    final ftyp = out.begin('ftyp');
    out.u32(_fourcc('isom'));
    out.u32(512);
    final brands = [_fourcc('isom'), _fourcc('iso2'), _fourcc('mp41')];
    final own = video.ftyp;
    if (own != null) {
      final data = ByteData.sublistView(video.bytes);
      for (var at = own.payloadStart; at + 4 <= own.end; at += 4) {
        if (at == own.payloadStart + 4) continue;
        final brand = data.getUint32(at);
        if (!brands.contains(brand) && !_droppedBrands.contains(brand)) brands.add(brand);
      }
    }
    brands.forEach(out.u32);
    out.end(ftyp);
  }

  /// Writes the track's `trak` and returns where its `co64` entries start, left zero until the pieces are placed.
  static int _writeTrak(
    _Writer out,
    _Init init,
    FlatTrack track,
    _Summary samples, {
    required int trackId,
    required int duration,
    required int timescale,
  }) {
    final bytes = init.bytes;
    final trak = out.begin('trak');
    final tkhd = out.length + init.tkhd.headerSize;
    out.copy(bytes, init.tkhd);
    final tkhdV1 = bytes[init.tkhd.payloadStart] == 1;
    out.setU32(tkhd + (tkhdV1 ? 20 : 12), trackId);
    _setDuration(out, tkhd + (tkhdV1 ? 28 : 20), duration, wide: tkhdV1);

    final edts = init.edts;
    final elst = init.elst;
    if (edts != null) {
      final copied = out.length;
      out.copy(bytes, edts);
      if (elst != null) {
        _patchEdits(out, init, shift: copied - edts.start, duration: duration, timescale: timescale);
      }
    }

    final mdia = out.begin('mdia');
    _writeMdhd(out, init, samples.duration);
    out.copy(bytes, init.hdlr);
    final minf = out.begin('minf');
    for (final box in init.minfOthers) {
      out.copy(bytes, box);
    }
    final stbl = out.begin('stbl');
    out.copy(bytes, init.stsd);

    final fragments = track.fragments;
    final stts = out.full('stts', 0);
    _runLengths(out, fragments.expand((fragment) => fragment.durations));
    out.end(stts);

    if (samples.anyOffset) {
      final ctts = out.full('ctts', samples.negativeOffset ? 1 : 0);
      _runLengths(out, fragments.expand((fragment) => fragment.compositionOffsets));
      out.end(ctts);
    }

    if (samples.syncCount != samples.count) {
      final stss = out.full('stss', 0);
      out.u32(samples.syncCount);
      var number = 0;
      for (final fragment in fragments) {
        for (final flags in fragment.flags) {
          number++;
          if (flags & 0x10000 == 0) out.u32(number);
        }
      }
      out.end(stss);
    }

    final stsc = out.full('stsc', 0);
    final stscCount = out.reserve(4);
    var entries = 0;
    var chunk = 0;
    var perChunk = -1;
    for (final fragment in fragments) {
      for (final run in fragment.runs) {
        if (run.count == 0) continue;
        chunk++;
        if (run.count == perChunk) continue;
        perChunk = run.count;
        out.u32(chunk);
        out.u32(perChunk);
        out.u32(1);
        entries++;
      }
    }
    out.setU32(stscCount, entries);
    out.end(stsc);

    final stsz = out.full('stsz', 0);
    out.u32(samples.constantSize ?? 0);
    out.u32(samples.count);
    if (samples.constantSize == null) {
      for (final fragment in fragments) {
        fragment.sizes.forEach(out.u32);
      }
    }
    out.end(stsz);

    final co64 = out.full('co64', 0);
    out.u32(samples.chunks);
    final chunks = out.reserve(8 * samples.chunks);
    out.end(co64);

    out.end(stbl);
    out.end(minf);
    out.end(mdia);
    out.end(trak);
    return chunks;
  }

  /// In a fragmented file an edit of duration 0 runs to the end; in a plain one it is empty, and every timestamp
  /// collapses to 0. Such an edit gets the rest of the track's [duration]; media_time stays, as it carries the B-frame
  /// delay.
  static void _patchEdits(
    _Writer out,
    _Init init, {
    required int shift,
    required int duration,
    required int timescale,
  }) {
    final elst = init.elst!;
    final data = ByteData.sublistView(init.bytes);
    final wide = init.bytes[elst.payloadStart] == 1;
    final step = wide ? 20 : 12;
    final first = elst.payloadStart + 8;
    final count = data.getUint32(elst.payloadStart + 4);
    int read(int index) {
      final at = first + index * step;
      return _rescale(wide ? data.getUint64(at) : data.getUint32(at), from: init.movieTimescale, to: timescale);
    }

    var others = 0;
    for (var i = 0; i < count; i++) {
      others += read(i);
    }
    final rest = duration - others;
    for (var i = 0; i < count; i++) {
      final own = read(i);
      _setDuration(out, first + i * step + shift, own != 0 ? own : (rest > 0 ? rest : duration), wide: wide);
    }
  }

  static void _writeMdhd(_Writer out, _Init init, int duration) {
    final bytes = init.bytes;
    final mdhd = init.mdhd;
    final p = mdhd.payloadStart;
    final at = out.length + mdhd.headerSize;
    if (bytes[p] == 1) {
      out.copy(bytes, mdhd);
      out.setU64(at + 24, duration);
    } else if (duration <= 0xffffffff) {
      out.copy(bytes, mdhd);
      out.setU32(at + 16, duration);
    } else {
      final data = ByteData.sublistView(bytes);
      final box = out.full('mdhd', 1, data.getUint32(p) & 0xffffff);
      out.u64(data.getUint32(p + 4));
      out.u64(data.getUint32(p + 8));
      out.u32(data.getUint32(p + 12));
      out.u64(duration);
      out.add(bytes, p + 20, p + 24);
      out.end(box);
    }
  }

  /// stts and ctts entries: (count, value) for each run of equal values.
  static void _runLengths(_Writer out, Iterable<int> values) {
    final countAt = out.reserve(4);
    var entries = 0;
    var run = 0;
    var last = 0;
    for (final value in values) {
      if (run > 0 && value == last) {
        run++;
        continue;
      }
      if (run > 0) {
        out.u32(run);
        out.u32(last & 0xffffffff);
        entries++;
      }
      last = value;
      run = 1;
    }
    if (run > 0) {
      out.u32(run);
      out.u32(last & 0xffffffff);
      entries++;
    }
    out.setU32(countAt, entries);
  }

  static void _fillChunks(_Writer out, int at, List<FragmentSamples> fragments, List<int> pieceOffsets) {
    var entry = at;
    for (var i = 0; i < fragments.length; i++) {
      for (final run in fragments[i].runs) {
        if (run.count == 0) continue;
        out.setU64(entry, pieceOffsets[i] + run.offset);
        entry += 8;
      }
    }
  }
}

int _fourcc(String type) =>
    type.codeUnitAt(0) << 24 | type.codeUnitAt(1) << 16 | type.codeUnitAt(2) << 8 | type.codeUnitAt(3);

/// The boxes of one track's init segment that the plain file's `moov` is made from.
final class _Init {
  _Init._({
    required this.bytes,
    required this.ftyp,
    required this.mvhd,
    required this.tkhd,
    required this.edts,
    required this.elst,
    required this.mdhd,
    required this.hdlr,
    required this.minfOthers,
    required this.stsd,
    required this.movieTimescale,
    required this.movieDuration,
    required this.trackDuration,
    required this.mediaTimescale,
    required this.mediaTime,
  });

  final Uint8List bytes;
  final BoxHeader? ftyp;
  final BoxHeader mvhd;
  final BoxHeader tkhd;
  final BoxHeader? edts;
  final BoxHeader? elst;
  final BoxHeader mdhd;
  final BoxHeader hdlr;

  /// `minf`'s children other than `stbl`, in order.
  final List<BoxHeader> minfOthers;
  final BoxHeader stsd;
  final int movieTimescale;
  final int movieDuration;

  /// In [movieTimescale].
  final int trackDuration;
  final int mediaTimescale;

  /// The first edit's media_time that isn't an empty edit's -1, else 0.
  final int mediaTime;

  static _Init read(Uint8List bytes, String name) {
    List<BoxHeader> children(BoxHeader parent) => BoxReader.boxes(bytes, from: parent.payloadStart, to: parent.end);
    BoxHeader? find(List<BoxHeader> boxes, String type) => boxes.where((box) => box.type == type).firstOrNull;
    BoxHeader need(List<BoxHeader> boxes, String type) =>
        find(boxes, type) ?? (throw FormatException('$name init segment has no $type'));
    final data = ByteData.sublistView(bytes);
    // Reads the version, and checks the box holds the fields read from it.
    bool wide(BoxHeader box, int v0, int v1) {
      if (box.end - box.payloadStart < 4) throw FormatException('$name ${box.type} too short');
      final isV1 = bytes[box.payloadStart] == 1;
      if (box.end - box.payloadStart < (isV1 ? v1 : v0)) throw FormatException('$name ${box.type} too short');
      return isV1;
    }

    int read(int at, bool isV1) => isV1 ? data.getUint64(at) : data.getUint32(at);

    final top = BoxReader.boxes(bytes, from: 0, to: bytes.length);
    final moov = need(top, 'moov');
    final moovBoxes = children(moov);
    final mvhd = need(moovBoxes, 'mvhd');
    final trak = need(moovBoxes, 'trak');
    final trakBoxes = children(trak);
    final tkhd = need(trakBoxes, 'tkhd');
    final edts = find(trakBoxes, 'edts');
    final elst = edts == null ? null : find(children(edts), 'elst');
    final mdia = need(trakBoxes, 'mdia');
    final mdiaBoxes = children(mdia);
    final mdhd = need(mdiaBoxes, 'mdhd');
    final hdlr = need(mdiaBoxes, 'hdlr');
    final minf = need(mdiaBoxes, 'minf');
    final minfBoxes = children(minf);
    final stbl = need(minfBoxes, 'stbl');
    final stsd = need(children(stbl), 'stsd');

    final mvhdV1 = wide(mvhd, 100, 112);
    final movieTimescale = data.getUint32(mvhd.payloadStart + (mvhdV1 ? 20 : 12));
    final movieDuration = read(mvhd.payloadStart + (mvhdV1 ? 24 : 16), mvhdV1);
    final tkhdV1 = wide(tkhd, 24, 36);
    final trackDuration = read(tkhd.payloadStart + (tkhdV1 ? 28 : 20), tkhdV1);
    final mdhdV1 = wide(mdhd, 24, 36);
    final mediaTimescale = data.getUint32(mdhd.payloadStart + (mdhdV1 ? 20 : 12));
    if (movieTimescale == 0 || mediaTimescale == 0) throw FormatException('$name init segment has a timescale of 0');

    var mediaTime = 0;
    if (elst != null) {
      final elstV1 = wide(elst, 8, 8);
      final step = elstV1 ? 20 : 12;
      final count = data.getUint32(elst.payloadStart + 4);
      if (count * step > elst.end - elst.payloadStart - 8) throw FormatException('$name elst too short');
      for (var i = 0; i < count; i++) {
        final at = elst.payloadStart + 8 + i * step + (elstV1 ? 8 : 4);
        final time = elstV1 ? data.getInt64(at) : data.getInt32(at);
        if (time >= 0) {
          mediaTime = time;
          break;
        }
      }
    }

    return _Init._(
      bytes: bytes,
      ftyp: find(top, 'ftyp'),
      mvhd: mvhd,
      tkhd: tkhd,
      edts: edts,
      elst: elst,
      mdhd: mdhd,
      hdlr: hdlr,
      minfOthers: [
        for (final box in minfBoxes)
          if (box.type != 'stbl') box,
      ],
      stsd: stsd,
      movieTimescale: movieTimescale,
      movieDuration: movieDuration,
      trackDuration: trackDuration,
      mediaTimescale: mediaTimescale,
      mediaTime: mediaTime,
    );
  }
}

/// One pass over a track's fragments: what the sample tables need decided before they are written, and a check that
/// every run's bytes lie within its own segment and end it, and that the fragments' decode times follow on from each
/// other from 0.
final class _Summary {
  _Summary._({
    required this.count,
    required this.duration,
    required this.anyOffset,
    required this.negativeOffset,
    required this.syncCount,
    required this.constantSize,
    required this.chunks,
  });

  final int count;
  final int duration;
  final bool anyOffset;
  final bool negativeOffset;
  final int syncCount;

  /// Every sample's size when they are all the same, else null.
  final int? constantSize;

  /// Runs holding at least one sample: each is a chunk.
  final int chunks;

  /// About what the sample tables take, to size the writer once.
  int get tableBytes => count * 24 + chunks * 20;

  static _Summary of(FlatTrack track, String name) {
    if (track.segments.length != track.fragments.length) {
      throw ArgumentError('$name: ${track.segments.length} segments but ${track.fragments.length} fragments');
    }
    var count = 0;
    var duration = 0;
    var anyOffset = false;
    var negativeOffset = false;
    var syncCount = 0;
    int? size;
    var sameSize = true;
    var chunks = 0;
    for (var i = 0; i < track.fragments.length; i++) {
      final fragment = track.fragments[i];
      final n = fragment.length;
      if (fragment.sizes.length != n || fragment.flags.length != n || fragment.compositionOffsets.length != n) {
        throw ArgumentError('$name fragment $i: its tables differ in length');
      }
      final time = fragment.baseMediaDecodeTime;
      if (time != null && time != duration) {
        throw FormatException('$name fragment $i: tfdt $time where the samples before it end at $duration');
      }
      final length = track.segments[i].range.length;
      var sample = 0;
      var dataEnd = fragment.moofEnd;
      for (final run in fragment.runs) {
        if (run.count < 0 || run.count > n - sample) throw FormatException('$name fragment $i: runs overcount');
        var bytes = 0;
        for (var k = sample; k < sample + run.count; k++) {
          bytes += fragment.sizes[k];
        }
        if (run.offset < fragment.moofEnd || run.offset + bytes > length) {
          throw FormatException('$name fragment $i: a run lies outside its segment');
        }
        if (run.offset + bytes > dataEnd) dataEnd = run.offset + bytes;
        if (run.count > 0) chunks++;
        sample += run.count;
      }
      if (sample != n) throw FormatException('$name fragment $i: runs hold $sample of $n samples');
      if (dataEnd != length) {
        throw FormatException('$name fragment $i: its data ends at byte $dataEnd of $length');
      }
      for (var k = 0; k < n; k++) {
        duration += fragment.durations[k];
        final offset = fragment.compositionOffsets[k];
        if (offset != 0) anyOffset = true;
        if (offset < 0) negativeOffset = true;
        if (fragment.flags[k] & 0x10000 == 0) syncCount++;
        final sampleSize = fragment.sizes[k];
        if (size == null) {
          size = sampleSize;
        } else if (sampleSize != size) {
          sameSize = false;
        }
      }
      count += n;
    }
    return _Summary._(
      count: count,
      duration: duration,
      anyOffset: anyOffset,
      negativeOffset: negativeOffset,
      syncCount: syncCount,
      constantSize: sameSize ? size : null,
      chunks: chunks,
    );
  }
}

final class _Writer {
  _Writer(int capacity) : _bytes = Uint8List(capacity < 64 ? 64 : capacity) {
    _data = ByteData.sublistView(_bytes);
  }

  Uint8List _bytes;
  late ByteData _data;
  int length = 0;

  void _room(int count) {
    if (length + count <= _bytes.length) return;
    var capacity = _bytes.length * 2;
    while (capacity < length + count) {
      capacity *= 2;
    }
    final grown = Uint8List(capacity)..setRange(0, length, _bytes);
    _bytes = grown;
    _data = ByteData.sublistView(grown);
  }

  void u32(int value) {
    _room(4);
    _data.setUint32(length, value);
    length += 4;
  }

  void u64(int value) {
    _room(8);
    _data.setUint64(length, value);
    length += 8;
  }

  void add(Uint8List source, int start, int end) {
    _room(end - start);
    _bytes.setRange(length, length + end - start, source, start);
    length += end - start;
  }

  void copy(Uint8List source, BoxHeader box) => add(source, box.start, box.end);

  /// Starts a box whose size [end] fills in.
  int begin(String type) {
    final at = length;
    u32(0);
    u32(_fourcc(type));
    return at;
  }

  int full(String type, int version, [int flags = 0]) {
    final at = begin(type);
    u32(version << 24 | flags);
    return at;
  }

  void end(int box) {
    final size = length - box;
    if (size > 0xffffffff) throw StateError('box of $size bytes');
    _data.setUint32(box, size);
  }

  /// Zeroed bytes to fill in later.
  int reserve(int count) {
    _room(count);
    final at = length;
    _bytes.fillRange(at, at + count, 0);
    length += count;
    return at;
  }

  void setU32(int at, int value) => _data.setUint32(at, value);

  void setU64(int at, int value) => _data.setUint64(at, value);

  Uint8List take() => _bytes.sublist(0, length);
}

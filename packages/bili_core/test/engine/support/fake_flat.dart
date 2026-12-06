import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bili_core/dash_hls.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';

/// Stand-ins for [FragmentIndex] and [FlatMp4], so engine tests need no real `moof`: every segment's "moof" is its
/// first [fakeMoofBytes] bytes, and the file is a marker head and the segments of both tracks taken in turn.
/// Top-level, so an engine isolate can be given them ([EngineOptions.flatFormat]).
const fakeFlatFormat = FlatFormat(
  defaultsOf: fakeDefaultsOf,
  moofEnd: fakeMoofEnd,
  parse: fakeParse,
  build: fakeBuild,
  slices: fakeSlices,
);

const fakeMoofBytes = 100;

/// A segment starting with this byte has a "moof" [fakeParse] can't use.
const fakeUnusable = 0xEE;

SampleDefaults fakeDefaultsOf(Uint8List init) => SampleDefaults(duration: init.length);

int? fakeMoofEnd(Uint8List head) => head.length < 4 ? null : fakeMoofBytes;

FragmentSamples fakeParse(Uint8List head, {SampleDefaults defaults = SampleDefaults.none}) {
  if (head.first == fakeUnusable) throw const FormatException('explicit base offset');
  return FragmentSamples(
    durations: Uint32List.fromList([defaults.duration]),
    sizes: Uint32List.fromList([head.length]),
    flags: Uint32List(1),
    compositionOffsets: Int32List(1),
    runs: const [(offset: fakeMoofBytes, count: 1)],
    moofEnd: fakeMoofBytes,
  );
}

/// `FAKE`, then each track's init length and fragment count as big-endian u32s.
FlatLayout fakeBuild({required FlatTrack video, required FlatTrack audio}) {
  final head = Uint8List.fromList([
    ...ascii.encode('FAKE'),
    for (final value in [video.init.length, video.fragments.length, audio.init.length, audio.fragments.length])
      for (var shift = 24; shift >= 0; shift -= 8) (value >> shift) & 0xff,
  ]);
  final pieces = <FlatPiece>[];
  var offset = head.length;
  for (var index = 0; index < max(video.segments.length, audio.segments.length); index++) {
    for (final (isVideo, track) in [(true, video), (false, audio)]) {
      if (index >= track.segments.length) continue;
      final piece = FlatPiece(video: isVideo, segment: track.segments[index], offset: offset);
      pieces.add(piece);
      offset = piece.end;
    }
  }
  return FlatLayout(head: head, pieces: pieces);
}

List<FlatSlice> fakeSlices(FlatLayout layout, ByteRange range) => [
  for (final piece in layout.pieces)
    if (piece.end > range.start && piece.offset <= range.end)
      (
        piece: piece,
        source: ByteRange(
          piece.segment.range.start + max<int>(range.start, piece.offset) - piece.offset,
          piece.segment.range.start + min<int>(range.end, piece.end - 1) - piece.offset,
        ),
      ),
];

/// The whole plain file [layout] describes, from the tracks' own files.
Uint8List flatBytes(FlatLayout layout, {required Uint8List video, required Uint8List audio}) {
  final builder = BytesBuilder(copy: false)..add(layout.head);
  for (final piece in layout.pieces) {
    final range = piece.segment.range;
    builder.add(Uint8List.sublistView(piece.video ? video : audio, range.start, range.end + 1));
  }
  return builder.takeBytes();
}

/// [fakeBuild]'s layout over two tracks' files, as an engine builds it from their headers.
FlatLayout fakeLayoutOf({
  required Uint8List video,
  required ByteRange videoIndex,
  required Uint8List audio,
  required ByteRange audioIndex,
}) {
  FlatTrack track(Uint8List file, ByteRange index) {
    final headers = Uint8List.sublistView(file, 0, index.end + 1);
    final segments = SidxParser.parse(headers, absoluteStart: 0)!;
    return FlatTrack(
      init: headers,
      segments: segments,
      fragments: [for (final _ in segments) fakeParse(Uint8List(fakeMoofBytes))],
    );
  }

  return fakeBuild(video: track(video, videoIndex), audio: track(audio, audioIndex));
}

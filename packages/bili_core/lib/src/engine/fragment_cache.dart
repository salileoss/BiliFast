import 'dart:typed_data';

import '../dash_hls/fragment_index.dart';
import 'playback_builder.dart';
import 'playback_engine.dart';

/// One DASH file, whatever token plays it or however its address is signed: Bilibili serves a file from many hosts
/// and re-signs its query on each playurl, and its path stays.
typedef StreamKey = ({String path, int id, int size});

/// What `fast.mp4`'s index keeps of one track's file across playbacks: each segment's parsed `moof`, by the segment's
/// first byte, and the first bytes of its first segment, which every new player item of `fast.mp4` reads first.
final class KeptStream {
  final _fragments = <int, FragmentSamples>{};

  /// [FlatSource.openingBytes] of the first segment, or all of it when shorter; null until read.
  Uint8List? opening;

  int get fragments => _fragments.length;

  FragmentSamples? fragmentAt(int start) => _fragments[start];

  void keep(int start, FragmentSamples samples) => _fragments[start] = samples;
}

/// [KeptStream]s for the last [capacity] files of each track kind, the least recently used going first: a playback's
/// video and audio, and those of the two before it.
final class FragmentCache {
  FragmentCache({this.capacity = 3});

  final int capacity;
  final _streams = {for (final kind in TrackKind.values) kind: <StreamKey, KeptStream>{}};

  static StreamKey keyOf(PreparedTrack track) =>
      (path: pathOf(track.stream.baseURL), id: track.stream.id, size: track.totalSize);

  static String pathOf(String url) => Uri.tryParse(url)?.path ?? url.split('?').first;

  /// [track]'s kept file, made the most recently used; a new one when it has none.
  KeptStream of(TrackKind kind, PreparedTrack track) {
    final streams = _streams[kind]!;
    final key = keyOf(track);
    final kept = streams.remove(key) ?? KeptStream();
    streams[key] = kept;
    while (streams.length > capacity) {
      streams.remove(streams.keys.first);
    }
    return kept;
  }

  Map<TrackKind, KeptStream> forPlayback(PreparedPlayback prepared) => {
    TrackKind.video: of(TrackKind.video, prepared.video),
    TrackKind.audio: of(TrackKind.audio, prepared.audio),
  };

  /// Whether [track]'s file is kept, without making it the most recently used.
  bool holds(TrackKind kind, PreparedTrack track) => _streams[kind]!.containsKey(keyOf(track));

  int get streams => _streams.values.fold(0, (sum, streams) => sum + streams.length);
}

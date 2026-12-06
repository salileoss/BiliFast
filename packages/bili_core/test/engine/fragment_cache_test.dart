import 'dart:typed_data';

import 'package:bili_core/api.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bili_core/src/engine/fragment_cache.dart';
import 'package:test/test.dart';

PreparedTrack _track(String url, {int id = 80, int size = 1000}) => PreparedTrack(
  stream: DashStream(
    id: id,
    baseURL: url,
    backupURLs: const [],
    bandwidth: 1000000,
    mimeType: 'video/mp4',
    codecs: 'avc1.640032',
    codecid: 7,
    width: 1920,
    height: 1080,
    frameRate: '30',
    initialization: ByteRange(0, 31),
    indexRange: ByteRange(32, 63),
  ),
  mediaUrl: url,
  headers: Uint8List(64),
  totalSize: size,
  segments: const [],
);

const _path = '/upgcxcode/12/34/5678/5678-1-30080.m4s';

void main() {
  test('a file is the same across hosts and re-signed queries; another size or stream id is another file', () {
    final cache = FragmentCache();
    final kept = cache.of(TrackKind.video, _track('https://upos-sz-mirrorcos.bilivideo.com$_path?deadline=1&os=cosbv'));
    expect(
      cache.of(TrackKind.video, _track('https://cn-hk-eq-01-03.bilivideo.com$_path?deadline=2&os=bcache')),
      same(kept),
    );
    expect(
      cache.of(TrackKind.video, _track('https://upos-sz-mirrorcos.bilivideo.com$_path', size: 999)),
      isNot(same(kept)),
    );
    expect(
      cache.of(TrackKind.video, _track('https://upos-sz-mirrorcos.bilivideo.com$_path', id: 64)),
      isNot(same(kept)),
    );
  });

  test('it keeps the last three files of each kind, the least recently used going first', () {
    final cache = FragmentCache();
    PreparedTrack file(int number) => _track('https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/$number.m4s');
    final first = cache.of(TrackKind.video, file(1));
    cache
      ..of(TrackKind.video, file(2))
      ..of(TrackKind.video, file(3))
      ..of(TrackKind.audio, file(9));
    expect(cache.of(TrackKind.video, file(1)), same(first), reason: 'used again, it is the most recent');
    cache.of(TrackKind.video, file(4));
    expect(cache.holds(TrackKind.video, file(2)), isFalse);
    expect([1, 3, 4].every((number) => cache.holds(TrackKind.video, file(number))), isTrue);
    expect(cache.holds(TrackKind.audio, file(9)), isTrue, reason: 'each kind counts its own');
    expect(cache.streams, 4);
  });
}

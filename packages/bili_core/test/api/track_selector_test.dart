import 'package:bili_core/api.dart';
import 'package:test/test.dart';

import 'fake_http.dart';
import 'fixtures.dart';

void main() {
  late Dash dash;

  setUp(() {
    dash = decodeEnvelope(Fixtures.playURL, PlayURLInfo.fromJson).data!.dash!;
  });

  test('prefers requested codec at requested quality', () {
    expect(
      TrackSelector.choose(dash, quality: 120, codecOrder: [VideoCodec.hevc, VideoCodec.avc])?.video.codecs,
      'hev1.1.6.L153.90',
    );
    expect(TrackSelector.choose(dash, quality: 120, codecOrder: [VideoCodec.avc])?.video.codecs, 'avc1.640034');
  });

  test('falls to next lower quality and any codec', () {
    final choice = TrackSelector.choose(dash, quality: 116, codecOrder: [VideoCodec.hevc]);
    expect(choice?.video.id, 80);
    expect(choice?.video.codecid, 13);
  });

  test('Dolby Vision is chosen when it is the requested quality', () {
    expect(TrackSelector.choose(dash, quality: 127, codecOrder: [VideoCodec.hevc])?.video.id, 126);
  });

  test('quality below everything picks lowest', () {
    expect(TrackSelector.choose(dash, quality: 16, codecOrder: [VideoCodec.hevc])?.video.id, 80);
  });

  test('best audio and kinds', () {
    expect(TrackSelector.bestAudio(dash.audio)?.id, 30280);
    expect(TrackSelector.codecKind(dash.video[3]), 'dolby');
    expect(TrackSelector.codecKind(dash.video[0]), 'hevc');
    expect(TrackSelector.codecKind(dash.video[2]), 'av1');
    expect(TrackSelector.codecKind(dash.video[1]), 'avc');
  });

  test('requested codec at lower quality', () {
    final choice = TrackSelector.choose(dash, quality: 80, codecOrder: [VideoCodec.av1]);
    expect(choice?.video.codecid, 13);
    expect(choice?.video.id, 80);
  });

  test('best audio ignores order and non-AAC', () {
    final template = dash.audio.first;
    DashStream audio(int id, {required int bandwidth, String codecs = 'mp4a.40.2'}) => DashStream(
      id: id,
      baseURL: template.baseURL,
      backupURLs: const [],
      bandwidth: bandwidth,
      mimeType: 'audio/mp4',
      codecs: codecs,
      codecid: 0,
      width: 0,
      height: 0,
      frameRate: null,
      initialization: template.initialization,
      indexRange: template.indexRange,
    );
    final flac = audio(30251, bandwidth: 999999, codecs: 'fLaC');
    final streams = [
      audio(30232, bandwidth: 132000),
      flac,
      audio(30216, bandwidth: 67000),
      audio(30280, bandwidth: 192000),
    ];
    expect(TrackSelector.bestAudio(streams)?.id, 30280);
    expect(TrackSelector.bestAudio(streams.where((s) => s.id != 30280).toList())?.id, 30232);
    expect(TrackSelector.bestAudio(streams.reversed.where((s) => s.id == 30216 || s.id == 30251).toList())?.id, 30216);
    expect(TrackSelector.bestAudio([flac]), isNull);
  });

  test('no usable audio means no choice', () {
    final silent = Dash(duration: dash.duration, video: dash.video, audio: const []);
    expect(TrackSelector.choose(silent, quality: 120, codecOrder: [VideoCodec.hevc]), isNull);
  });

  group('优先播放HDR清晰度', () {
    late Dash hdr;

    DashStream video(int id) {
      final template = dash.video.first;
      return DashStream(
        id: id,
        baseURL: 'https://upos.example.com/upgcxcode/1/2/3/3-1-$id.m4s?deadline=1',
        backupURLs: const [],
        bandwidth: id * 100000,
        mimeType: 'video/mp4',
        codecs: id == 126 ? 'dvh1.08.07' : 'hvc1.2.4.L153.90',
        codecid: 12,
        width: 3840,
        height: 2160,
        frameRate: null,
        initialization: template.initialization,
        indexRange: template.indexRange,
      );
    }

    Dash offering(List<int> ids) =>
        Dash(duration: dash.duration, video: [for (final id in ids) video(id)], audio: dash.audio);

    int? picked(Dash dash, int quality, {required bool preferHdr}) =>
        TrackSelector.choose(dash, quality: quality, codecOrder: [VideoCodec.hevc], preferHdr: preferHdr)?.video.id;

    setUp(() => hdr = offering([126, 125, 120, 80]));

    test('only 真彩 HDR and 杜比视界 count as HDR', () {
      expect(
        [
          for (final qn in [127, 126, 125, 120, 116]) TrackSelector.isHdr(qn),
        ],
        [false, true, true, false, false],
      );
    });

    test('off, the best below HDR plays', () {
      expect(picked(hdr, 127, preferHdr: false), 120);
      expect(picked(dash, 127, preferHdr: false), 120, reason: 'the fixture offers 杜比视界 over 4K');
      expect(picked(offering([127, 126, 125, 120]), 127, preferHdr: false), 127, reason: '8K is not HDR');
    });

    test('on, as before: HDR when the ceiling reaches it', () {
      expect(picked(hdr, 127, preferHdr: true), 126);
      expect(picked(dash, 127, preferHdr: true), 126);
      expect(
        TrackSelector.choose(hdr, quality: 127, codecOrder: [VideoCodec.hevc])?.video.id,
        126,
        reason: 'on unless asked',
      );
    });

    test('a hand pick of 125 or 126 still wins with it off', () {
      expect(picked(hdr, 125, preferHdr: false), 125);
      expect(picked(hdr, 126, preferHdr: false), 126);
      expect(picked(offering([125, 120]), 126, preferHdr: false), 125, reason: '杜比视界 asked, 真彩 HDR offered');
    });

    test('a video offering only HDR still plays', () {
      final only = offering([126, 125]);
      expect(picked(only, 127, preferHdr: false), 126);
      expect(picked(only, 120, preferHdr: false), 125, reason: 'the lowest offered, as below everything');
    });

    test('below every HDR quality nothing changes', () {
      expect(picked(hdr, 120, preferHdr: false), 120);
      expect(picked(hdr, 116, preferHdr: false), 80);
      expect(picked(hdr, 16, preferHdr: false), 80);
    });
  });

  group('Hi-Res', () {
    late DashStream flac;
    late Dash lossless;

    setUp(() {
      final template = dash.audio.first;
      flac = DashStream(
        id: 30251,
        baseURL: 'https://upos.example.com/upgcxcode/1/2/3/3-1-30251.m4s?deadline=1',
        backupURLs: const [],
        bandwidth: 1600000,
        mimeType: 'audio/mp4',
        codecs: 'fLaC',
        codecid: 0,
        width: 0,
        height: 0,
        frameRate: null,
        initialization: template.initialization,
        indexRange: template.indexRange,
      );
      lossless = Dash(duration: dash.duration, video: dash.video, audio: dash.audio, flac: flac);
    });

    test('hiRes takes the FLAC track when the answer offers one', () {
      final choice = TrackSelector.choose(lossless, quality: 120, codecOrder: [VideoCodec.hevc], hiRes: true);
      expect(choice?.audio, flac);
      expect(choice?.video.codecs, 'hev1.1.6.L153.90', reason: 'the video is chosen as without it');
    });

    test('without hiRes the best AAC plays, FLAC offered or not', () {
      expect(TrackSelector.choose(lossless, quality: 120, codecOrder: [VideoCodec.hevc])?.audio.id, 30280);
      expect(TrackSelector.bestAudio(lossless.audio)?.id, 30280);
    });

    test('hiRes without a FLAC track falls back to the best AAC', () {
      expect(TrackSelector.choose(dash, quality: 120, codecOrder: [VideoCodec.hevc], hiRes: true)?.audio.id, 30280);
    });

    test('hiRes plays FLAC even when no AAC track decoded', () {
      final flacOnly = Dash(duration: dash.duration, video: dash.video, audio: const [], flac: flac);
      expect(TrackSelector.choose(flacOnly, quality: 120, codecOrder: [VideoCodec.hevc], hiRes: true)?.audio, flac);
      expect(TrackSelector.choose(flacOnly, quality: 120, codecOrder: [VideoCodec.hevc]), isNull);
    });
  });
}

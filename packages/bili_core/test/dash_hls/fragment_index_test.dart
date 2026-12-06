import 'dart:convert';
import 'dart:typed_data';

import 'package:bili_core/dash_hls.dart';
import 'package:test/test.dart';

import 'fmp4_fixture.dart';
import 'mp4_builder.dart';

const _sync = 0x02000000;
const _nonSync = 0x01010000;

final _isFormat = throwsA(isA<FormatException>());

List<Smp> _sizes(List<int> sizes) => [for (final size in sizes) Smp(1024, size, flags: _sync)];

Uint8List _patchedTrunCount(Fragment fragment, int count) {
  final bytes = Uint8List.fromList(fragment.bytes);
  final at = ascii.decode(bytes, allowInvalid: true).indexOf('trun');
  ByteData.sublistView(bytes).setUint32(at + 8, count);
  return bytes;
}

void main() {
  group('moofEnd', () {
    test('a moof at the start', () {
      final segment = fragment([
        Run(_sizes([10, 20])),
      ]);
      expect(segment.moofStart, 0);
      expect(FragmentIndex.moofEnd(segment.bytes), segment.moofEnd);
    });

    test('after styp and sidx', () {
      final segment = fragment(
        [
          Run(_sizes([10])),
        ],
        before: [...stypBox(), ...sidxBox()],
      );
      expect(segment.moofStart, stypBox().length + sidxBox().length);
      expect(FragmentIndex.moofEnd(segment.bytes), segment.moofEnd);
    });

    test('after prft, emsg and free', () {
      final before = [
        ...MP4Builder.box('prft', MP4Builder.zeros(16)),
        ...MP4Builder.box('emsg', MP4Builder.zeros(20)),
        ...MP4Builder.box('free', []),
      ];
      final segment = fragment([
        Run(_sizes([10])),
      ], before: before);
      expect(FragmentIndex.moofEnd(segment.bytes), segment.moofEnd);
    });

    test('64-bit sizes', () {
      final head = bytesOf([
        ...MP4Builder.be32(1), ...ascii.encode('sidx'), ...MP4Builder.be64(20), 0, 0, 0, 0, //
        ...MP4Builder.be32(1), ...ascii.encode('moof'), ...MP4Builder.be64(5000),
      ]);
      expect(FragmentIndex.moofEnd(head), 20 + 5000);
    });

    test('the moof header alone is enough', () {
      final segment = fragment([
        Run(_sizes([10])),
      ], before: stypBox());
      final head = Uint8List.sublistView(segment.bytes, 0, segment.moofStart + 8);
      expect(FragmentIndex.moofEnd(head), segment.moofEnd);
    });

    test('null while the head is too short to read the next header', () {
      final segment = fragment(
        [
          Run(_sizes([10])),
        ],
        before: [...stypBox(), ...sidxBox()],
      );
      for (final length in [0, 7, stypBox().length + 4, segment.moofStart - 1, segment.moofStart + 7]) {
        expect(FragmentIndex.moofEnd(Uint8List.sublistView(segment.bytes, 0, length)), isNull, reason: '$length');
      }
      final wide = bytesOf([...MP4Builder.be32(1), ...ascii.encode('moof'), 0, 0, 0, 0]);
      expect(FragmentIndex.moofEnd(wide), isNull);
    });

    test('refuses an mdat, ftyp or anything else before the moof', () {
      for (final type in ['mdat', 'ftyp', 'moov', 'abcd']) {
        expect(() => FragmentIndex.moofEnd(bytesOf(MP4Builder.box(type, MP4Builder.zeros(8)))), _isFormat);
      }
      final afterStyp = bytesOf([
        ...stypBox(),
        ...MP4Builder.box('mdat', [1, 2, 3]),
      ]);
      expect(() => FragmentIndex.moofEnd(afterStyp), _isFormat);
    });

    test('refuses boxes too small to hold their header', () {
      expect(() => FragmentIndex.moofEnd(bytesOf([...MP4Builder.be32(0), ...ascii.encode('moof')])), _isFormat);
      expect(() => FragmentIndex.moofEnd(bytesOf([...MP4Builder.be32(4), ...ascii.encode('styp')])), _isFormat);
      final huge = bytesOf([...MP4Builder.be32(1), ...ascii.encode('sidx'), ...MP4Builder.be64(-1)]);
      expect(() => FragmentIndex.moofEnd(huge), _isFormat);
    });
  });

  group('defaultsOf', () {
    test('reads the trex', () {
      final init = initSegment(
        handler: 'soun',
        timescale: 44100,
        trex: const SampleDefaults(duration: 1024, size: 371, flags: _sync),
      );
      final defaults = FragmentIndex.defaultsOf(init);
      expect((defaults.duration, defaults.size, defaults.flags), (1024, 371, _sync));
    });

    test('with a sidx after the moov', () {
      final init = initSegment(
        handler: 'vide',
        timescale: 16000,
        trex: const SampleDefaults(duration: 640, flags: _nonSync),
        after: sidxBox(),
      );
      final defaults = FragmentIndex.defaultsOf(init);
      expect((defaults.duration, defaults.size, defaults.flags), (640, 0, _nonSync));
    });

    test('none without an mvex', () {
      expect(FragmentIndex.defaultsOf(initSegment(handler: 'vide', timescale: 16000, trex: null)), SampleDefaults.none);
      expect(FragmentIndex.defaultsOf(Uint8List(0)), SampleDefaults.none);
    });

    test('refuses a trex too short', () {
      final init = bytesOf(
        MP4Builder.box(
          'moov',
          MP4Builder.box('mvex', MP4Builder.box('trex', [0, 0, 0, 0, ...MP4Builder.be32(1), ...MP4Builder.be32(1)])),
        ),
      );
      expect(() => FragmentIndex.defaultsOf(init), _isFormat);
    });
  });

  group('parse', () {
    test("the tfhd's defaults win over the trex", () {
      final segment = fragment(
        [
          Run(_sizes([300, 310, 290]), flags: 0x201),
        ],
        tfhdFlags: 0x020038,
        defaultDuration: 1024,
        defaultSize: 999,
        defaultFlags: _sync,
      );
      final samples = FragmentIndex.parse(
        segment.bytes,
        defaults: const SampleDefaults(duration: 1, size: 2, flags: _nonSync),
      );
      expect(samples.durations, [1024, 1024, 1024]);
      expect(samples.sizes, [300, 310, 290]);
      expect(samples.flags, [_sync, _sync, _sync]);
      expect(samples.compositionOffsets, [0, 0, 0]);
      expect(samples.runs, [(offset: segment.moofEnd + 8, count: 3)]);
      expect(samples.moofEnd, segment.moofEnd);
      expect(samples.length, 3);
    });

    test('the trex defaults when the tfhd names none', () {
      final segment = fragment([
        Run([for (var i = 0; i < 4; i++) const Smp(512, 100)], flags: 0x001),
      ]);
      final samples = FragmentIndex.parse(
        segment.bytes,
        defaults: const SampleDefaults(duration: 512, size: 100, flags: _nonSync),
      );
      expect(samples.durations, [512, 512, 512, 512]);
      expect(samples.sizes, [100, 100, 100, 100]);
      expect(samples.flags, [_nonSync, _nonSync, _nonSync, _nonSync]);
    });

    test('per-sample values win over both', () {
      final segment = fragment(
        [
          Run([
            const Smp(640, 50, flags: _sync, cto: 1280),
            const Smp(1280, 60, flags: _nonSync, cto: 0),
          ], flags: 0xf01),
        ],
        tfhdFlags: 0x020038,
        defaultDuration: 9,
        defaultSize: 9,
        defaultFlags: 9,
      );
      final samples = FragmentIndex.parse(
        segment.bytes,
        defaults: const SampleDefaults(duration: 7, size: 7, flags: 7),
      );
      expect(samples.durations, [640, 1280]);
      expect(samples.sizes, [50, 60]);
      expect(samples.flags, [_sync, _nonSync]);
      expect(samples.compositionOffsets, [1280, 0]);
    });

    test("first-sample-flags set only the first sample's", () {
      final segment = fragment(
        [
          Run([const Smp(640, 40), const Smp(640, 30), const Smp(640, 20)], flags: 0x305, firstSampleFlags: _sync),
        ],
        tfhdFlags: 0x020038,
        defaultDuration: 640,
        defaultFlags: _nonSync,
      );
      final samples = FragmentIndex.parse(segment.bytes);
      expect(samples.flags, [_sync, _nonSync, _nonSync]);
    });

    test('version 1 composition offsets are signed', () {
      final segment = fragment([
        Run(
          [const Smp(640, 10, cto: -1280), const Smp(640, 10, cto: 0), const Smp(640, 10, cto: 640)],
          version: 1,
          flags: 0xb01,
        ),
      ]);
      expect(FragmentIndex.parse(segment.bytes).compositionOffsets, [-1280, 0, 640]);
    });

    test('version 0 composition offsets are unsigned', () {
      final segment = fragment([
        Run([const Smp(640, 10, cto: 3000), const Smp(640, 10, cto: 0x7fffffff)], flags: 0xb01),
      ]);
      expect(FragmentIndex.parse(segment.bytes).compositionOffsets, [3000, 0x7fffffff]);
      final negativeIfSigned = fragment([
        Run([const Smp(640, 10, cto: -16)], flags: 0xb01),
      ]);
      expect(() => FragmentIndex.parse(negativeIfSigned.bytes), _isFormat);
    });

    test("a trun without a data offset starts where the previous run's data ended", () {
      final segment = fragment(
        [
          Run(_sizes([100, 200]), flags: 0x201),
          Run(_sizes([50, 60, 70]), flags: 0x200),
        ],
        tfhdFlags: 0x020038,
        defaultDuration: 1024,
        defaultFlags: _sync,
      );
      final samples = FragmentIndex.parse(segment.bytes);
      final first = segment.moofEnd + 8;
      expect(samples.runs, [(offset: first, count: 2), (offset: first + 300, count: 3)]);
      expect(samples.sizes, [100, 200, 50, 60, 70]);
    });

    test('a second trun with its own data offset', () {
      final segment = fragment(
        [
          Run(_sizes([100]), flags: 0x201),
          Run(_sizes([50]), flags: 0x201),
        ],
        tfhdFlags: 0x020038,
        defaultDuration: 1024,
        defaultFlags: _sync,
      );
      final samples = FragmentIndex.parse(segment.bytes);
      expect(samples.runs.map((run) => run.offset), [segment.moofEnd + 8, segment.moofEnd + 108]);
    });

    test("offsets count from the segment's first byte", () {
      final segment = fragment(
        [
          Run(_sizes([10, 20]), flags: 0x201),
        ],
        before: [...stypBox(), ...sidxBox()],
        tfhdFlags: 0x020038,
        defaultDuration: 1024,
        defaultFlags: _sync,
      );
      final samples = FragmentIndex.parse(segment.bytes);
      expect(samples.moofEnd, segment.moofEnd);
      expect(samples.runs.single.offset, segment.moofEnd + 8);
      final data = samples.runs.single.offset;
      expect(segment.bytes.sublist(data, data + 10), segment.samples[0]);
    });

    test('a sample description index is skipped', () {
      final segment = fragment(
        [
          Run(_sizes([10]), flags: 0x201),
        ],
        tfhdFlags: 0x02003a,
        descriptionIndex: 7,
        defaultDuration: 1024,
        defaultFlags: _sync,
      );
      final samples = FragmentIndex.parse(segment.bytes);
      expect((samples.durations.single, samples.flags.single), (1024, _sync));
    });

    test('a moof with neither base flag counts from the moof', () {
      final segment = fragment(
        [
          Run(_sizes([10]), flags: 0x201),
        ],
        tfhdFlags: 0x38,
        defaultDuration: 1024,
      );
      expect(FragmentIndex.parse(segment.bytes).runs.single.offset, segment.moofEnd + 8);
    });

    test('refuses an explicit base data offset', () {
      final segment = fragment(
        [
          Run(_sizes([10]), flags: 0x201),
        ],
        tfhdFlags: 0x39,
        baseDataOffset: 0,
      );
      expect(() => FragmentIndex.parse(segment.bytes), _isFormat);
    });

    test('refuses two trafs', () {
      final segment = fragment(
        [
          Run(_sizes([10]), flags: 0x201),
        ],
        tfhdFlags: 0x020000,
        trafCount: 2,
      );
      expect(() => FragmentIndex.parse(segment.bytes), _isFormat);
    });

    test('refuses a run whose data would start inside the moof', () {
      final noOffset = fragment([
        Run(_sizes([10]), flags: 0x200),
      ]);
      expect(() => FragmentIndex.parse(noOffset.bytes), _isFormat);
      final backwards = fragment([
        Run(_sizes([10]), flags: 0x201, dataOffset: -4),
      ]);
      expect(() => FragmentIndex.parse(backwards.bytes), _isFormat);
      final inside = fragment([
        Run(_sizes([10]), flags: 0x201, dataOffset: 16),
      ]);
      expect(() => FragmentIndex.parse(inside.bytes), _isFormat);
    });

    test('refuses a trun counting more samples than it holds', () {
      final segment = fragment([
        Run(_sizes([10, 20]), flags: 0x201),
      ]);
      expect(() => FragmentIndex.parse(_patchedTrunCount(segment, 3)), _isFormat);
      final defaultsOnly = fragment(
        [
          Run(_sizes([10]), flags: 0x001),
        ],
        tfhdFlags: 0x020038,
        defaultSize: 10,
      );
      expect(() => FragmentIndex.parse(_patchedTrunCount(defaultsOnly, 0xffffffff)), _isFormat);
    });

    test('refuses a head that ends inside the moof', () {
      final segment = fragment([
        Run(_sizes([10]), flags: 0x201),
      ]);
      expect(() => FragmentIndex.parse(Uint8List.sublistView(segment.bytes, 0, segment.moofEnd - 1)), _isFormat);
      expect(FragmentIndex.parse(Uint8List.sublistView(segment.bytes, 0, segment.moofEnd)).sizes, [10]);
    });

    test("the tfdt's decode time, version 1 and 0; null without one", () {
      Run run() => Run(_sizes([10]), flags: 0x201);
      expect(FragmentIndex.parse(fragment([run()], tfdt: 0x123456789).bytes).baseMediaDecodeTime, 0x123456789);
      expect(
        FragmentIndex.parse(fragment([run()], tfdt: 0xfedcba98, tfdtVersion: 0).bytes).baseMediaDecodeTime,
        0xfedcba98,
      );
      expect(FragmentIndex.parse(fragment([run()], tfdt: null).bytes).baseMediaDecodeTime, isNull);
    });

    test('refuses a tfdt too short or past 2^63 - 1', () {
      final segment = fragment([
        Run(_sizes([10]), flags: 0x201),
      ]);
      final bytes = Uint8List.fromList(segment.bytes);
      final at = ascii.decode(bytes, allowInvalid: true).indexOf('tfdt');
      ByteData.sublistView(bytes).setUint64(at + 8, 0xffffffffffffffff);
      expect(() => FragmentIndex.parse(bytes), _isFormat);

      Uint8List withTfdt(List<int> payload) => bytesOf(
        MP4Builder.box('moof', [
          ...MP4Builder.box('mfhd', MP4Builder.zeros(8)),
          ...MP4Builder.box('traf', [
            ...MP4Builder.box('tfhd', [0, 0x02, 0, 0, ...MP4Builder.be32(1)]),
            ...MP4Builder.box('tfdt', payload),
            ...MP4Builder.box('trun', [0, 0, 0, 1, ...MP4Builder.be32(0), ...MP4Builder.be32(1000)]),
          ]),
        ]),
      );
      expect(FragmentIndex.parse(withTfdt([0, 0, 0, 0, ...MP4Builder.be32(7)])).baseMediaDecodeTime, 7);
      expect(() => FragmentIndex.parse(withTfdt([1, 0, 0, 0, ...MP4Builder.be32(7)])), _isFormat);
      expect(() => FragmentIndex.parse(withTfdt([0, 0, 0])), _isFormat);
    });

    test('refuses a traf without tfhd', () {
      final head = bytesOf(
        MP4Builder.box('moof', [
          ...MP4Builder.box('mfhd', MP4Builder.zeros(8)),
          ...MP4Builder.box('traf', MP4Builder.box('trun', [0, 0, 0, 0, ...MP4Builder.be32(0)])),
        ]),
      );
      expect(() => FragmentIndex.parse(head), _isFormat);
    });
  });
}

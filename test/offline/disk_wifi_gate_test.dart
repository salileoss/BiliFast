import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';
import 'package:bili_core/shared.dart';
import 'package:bilifast/offline/disk/wifi_gate.dart';
import 'package:bilifast/offline/offline_library.dart';
import 'package:bilifast/offline/offline_models.dart';
import 'package:bilifast/offline/offline_prefs.dart';
import 'package:bilifast/settings/autoplay_policy.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'disk_test_support.dart';

const manualCid = 1;
const autoCid = 2;
const mib = 1 << 20;

/// 仅Wi-Fi下自动缓存 holding the parts 收藏后自动缓存 queued: off Wi-Fi and away from the app they wait.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Rig rig;
  late OfflinePrefs prefs;
  late AutoplayPolicy network;
  bool? cellular;
  Object? unread;

  Future<void> reading(bool? value) async {
    cellular = value;
    await network.refresh();
  }

  setUp(() async {
    rig = Rig();
    prefs = OfflinePrefs.memory();
    unread = null;
    network = AutoplayPolicy(
      prefs: () => PlayerPrefs.shared,
      onCellular: () async {
        if (unread case final error?) throw error;
        return cellular;
      },
    );
    await reading(false);
    rig.wifiGate = OfflineWifiGate.settings(prefs: prefs, network: network);
  });

  tearDown(() {
    rig.dispose();
    network.dispose();
    if (TestWidgetsFlutterBinding.instance.lifecycleState case final state? when state != AppLifecycleState.resumed) {
      lifecycle(toForeground);
    }
  });

  OfflineRequest auto({int cid = autoCid, bool inFolder = true}) {
    final request = offlineRequest(cid: cid, title: '收藏的视频');
    return OfflineRequest(
      bvid: request.bvid,
      aid: request.aid,
      cid: request.cid,
      title: request.title,
      duration: request.duration,
      cover: request.cover,
      ownerMid: request.ownerMid,
      ownerName: request.ownerName,
      ownerFace: request.ownerFace,
      favFolder: inFolder ? const OfflineFavFolder(id: 5001, title: '默认收藏夹') : null,
      autoCached: !inFolder,
    );
  }

  Iterable<LogEvent> logged(String msg) => rig.logs.events.where((event) => event.msg == msg);

  Map<String, Object?> fields(LogEvent event) => {
    for (final MapEntry(:key, :value) in event.f.entries) key: value.toJson(),
  };

  int starts(int cid) => rig.engine.downloadsStarted.where((request) => request.id == '$cid').length;

  void progress(int cid, int bytes) => rig.engine.downloadController.add(
    DownloadProgress('$cid', videoBytes: bytes, audioBytes: 0, videoTotal: 40 * mib, audioTotal: mib, bps: 0),
  );

  DownloadGaps gaps(int cid) => DownloadGaps(
    id: '$cid',
    video: [ByteRange(0, 40 * mib - 1)],
    audio: [ByteRange(0, mib - 1)],
    videoTotal: 40 * mib,
    audioTotal: mib,
  );

  void expectNoFailure(DiskOfflineLibrary library, int cid) {
    expect(library.item(cid)?.failure, isNull);
    expect(logged('offline failed'), isEmpty);
    expect(rig.entry(cid)['state'], isNot('failed'));
  }

  test('an auto-cached part waits off Wi-Fi, at launch too, and starts on a Wi-Fi reading', () async {
    await reading(true);
    var library = await rig.started();
    await library.enqueue([auto()]);
    await library.settled();

    expect(library.item(autoCid)?.state, OfflineState.waiting);
    expect(starts(autoCid), 0);
    expect(fields(logged('offline enqueued').single)['waitForWifi'], 1);

    rig.close(library);
    await reading(null);
    library = await rig.started();
    expect(library.item(autoCid)?.state, OfflineState.waiting, reason: 'an unknown network may be mobile data');
    expect(starts(autoCid), 0);
    expect(fields(logged('offline wifi gate').single), {
      'open': false,
      'wifiOnly': true,
      'wifi': false,
      'away': false,
      'stopped': 0,
      'waiting': 1,
    });

    await reading(false);
    await library.settled();

    expect(library.item(autoCid)?.state, OfflineState.downloading);
    expect(starts(autoCid), 1);
    expect(fields(logged('offline wifi gate').last), containsPair('open', true));
    expectNoFailure(library, autoCid);
  });

  test('a part auto-cached to join a video cached elsewhere, with no folder, waits off Wi-Fi too', () async {
    await reading(true);
    final library = await rig.started();
    await library.enqueue([auto(inFolder: false)]);
    await library.settled();
    expect(library.item(autoCid)?.state, OfflineState.waiting);
    expect(starts(autoCid), 0);

    await reading(false);
    await library.settled();
    expect(library.item(autoCid)?.state, OfflineState.downloading);
    expect((rig.entry(autoCid)['request']! as Map)['autoCached'], isTrue, reason: 'kept across launches');
  });

  for (final value in [true, null]) {
    final name = value == null ? 'an unknown' : 'a mobile data';
    test('a running auto-cached part stops back to waiting on $name reading, its bytes kept', () async {
      final library = await rig.started();
      await library.enqueue([auto()]);
      await library.settled();
      progress(autoCid, 0);
      progress(autoCid, 5 * mib);
      expect(library.item(autoCid)?.bytes, 5 * mib);

      await reading(value);
      await library.settled();

      final item = library.item(autoCid)!;
      expect(item.state, OfflineState.waiting);
      expect(item.bytes, 5 * mib);
      expect(item.bps, 0);
      expect(rig.engine.downloadsStopped, ['$autoCid']);
      expect(rig.entry(autoCid)['state'], 'waiting');
      expect(fields(logged('offline wifi gate').single), containsPair('stopped', 1));

      progress(autoCid, 6 * mib);
      expect(library.item(autoCid)?.bytes, 5 * mib, reason: 'a late event of the stopped download is not progress');

      await reading(false);
      await library.settled();

      expect(library.item(autoCid)?.state, OfflineState.downloading);
      expect(starts(autoCid), 2);
      expect(fields(logged('offline download started').last), containsPair('resumed', true));
      expectNoFailure(library, autoCid);
    });
  }

  test('a failed read after Wi-Fi stops a running auto-cached part; Wi-Fi read again starts it', () async {
    final library = await rig.started();
    await library.enqueue([auto()]);
    await library.settled();
    expect(library.item(autoCid)?.state, OfflineState.downloading);

    unread = StateError('channel');
    await network.refresh();
    await library.settled();
    expect(library.item(autoCid)?.state, OfflineState.waiting, reason: 'the last reading no longer holds');
    expect(rig.engine.downloadsStopped, ['$autoCid']);

    unread = null;
    await reading(false);
    await library.settled();
    expect(library.item(autoCid)?.state, OfflineState.downloading);
    expectNoFailure(library, autoCid);
  });

  test('a manual part downloads off Wi-Fi as before, beside an auto-cached one that waits', () async {
    await reading(true);
    final library = await rig.started();
    library.setConcurrency(2);
    await library.enqueue([auto(), offlineRequest(cid: manualCid)]);
    await library.settled();

    expect(library.item(manualCid)?.state, OfflineState.downloading);
    expect(starts(manualCid), 1);
    expect(library.item(autoCid)?.state, OfflineState.waiting);
    expect(starts(autoCid), 0);

    await reading(null);
    await library.settled();
    expect(library.item(manualCid)?.state, OfflineState.downloading);
    expect(rig.engine.downloadsStopped, isEmpty);
  });

  test('turning 仅Wi-Fi下自动缓存 off starts what waits; turning it on again stops it off Wi-Fi', () async {
    await reading(true);
    final library = await rig.started();
    await library.enqueue([auto()]);
    await library.settled();
    expect(library.item(autoCid)?.state, OfflineState.waiting);

    await prefs.setAutoCacheWifiOnly(false);
    await library.settled();
    expect(library.item(autoCid)?.state, OfflineState.downloading);
    expect(starts(autoCid), 1);
    expect(fields(logged('offline wifi gate').last), containsPair('wifiOnly', false));

    await prefs.setAutoCacheWifiOnly(true);
    await library.settled();
    expect(library.item(autoCid)?.state, OfflineState.waiting);
    expect(rig.engine.downloadsStopped, ['$autoCid']);
    expectNoFailure(library, autoCid);
  });

  test('stopped by the gate again and again, an auto-cached part never fails for it', () async {
    final library = await rig.started();
    await library.enqueue([auto()]);
    await library.settled();

    for (var round = 0; round < DiskOfflineLibrary.maxStrikes + 2; round++) {
      await reading(true);
      await library.settled();
      await reading(false);
      await library.settled();
    }

    expect(library.item(autoCid)?.state, OfflineState.downloading);
    expect(starts(autoCid), DiskOfflineLibrary.maxStrikes + 3);
    expectNoFailure(library, autoCid);

    // The queue isn't held as a failure would hold it.
    await reading(true);
    await library.enqueue([offlineRequest(cid: manualCid)]);
    await library.settled();
    expect(library.item(manualCid)?.state, OfflineState.downloading);
  });

  test('going away hands off no auto-cached part while 仅Wi-Fi下自动缓存 is on; the return starts it again', () async {
    final library = await rig.started();
    library.setConcurrency(2);
    await library.enqueue([offlineRequest(cid: manualCid), auto()]);
    await library.settled();
    expect(starts(autoCid), 1);
    rig.engine.gaps['$manualCid'] = gaps(manualCid);
    rig.engine.gaps['$autoCid'] = gaps(autoCid);
    progress(autoCid, 0);
    progress(autoCid, 3 * mib);

    lifecycle(toBackground);
    await library.settled();

    expect(rig.host.handedOff.single.map((range) => range.id).toSet(), {'$manualCid'});
    expect(library.item(autoCid)?.state, OfflineState.waiting);
    expect(library.item(autoCid)?.bytes, 3 * mib);
    expect(fields(logged('offline away').single), containsPair('parts', 1));
    expect(fields(logged('offline wifi gate').single), containsPair('away', true));

    lifecycle(toForeground);
    await library.settled();

    expect(library.item(autoCid)?.state, OfflineState.downloading);
    expect(starts(autoCid), 2);
    expectNoFailure(library, autoCid);
  });

  test('with 仅Wi-Fi下自动缓存 off an auto-cached part is handed off as any other', () async {
    await prefs.setAutoCacheWifiOnly(false);
    final library = await rig.started();
    await library.enqueue([auto()]);
    await library.settled();
    rig.engine.gaps['$autoCid'] = gaps(autoCid);

    lifecycle(toBackground);
    await library.settled();

    expect(rig.host.handedOff.single.map((range) => range.id).toSet(), {'$autoCid'});
    expect(logged('offline wifi gate'), isEmpty);
  });

  test('continued processing is neither asked for auto-cached parts nor kept running them away', () async {
    rig.host.continuedProcessing = true;
    final library = await rig.started();
    library.setConcurrency(2);
    await library.enqueue([auto()]);
    await library.settled();
    expect(library.item(autoCid)?.state, OfflineState.downloading);
    expect(rig.host.calls, isNot(contains('beginContinued')));

    await library.enqueue([offlineRequest(cid: manualCid, title: '手动缓存')]);
    await library.settled();
    expect(rig.host.continuedBegun.single.subtitle, '手动缓存', reason: 'the task counts only what goes on away');
    rig.host.continuedStarted!();
    await library.settled();

    lifecycle(toBackground);
    await library.settled();

    expect(fields(logged('offline away').single), containsPair('arm', 'continued'));
    expect(library.item(manualCid)?.state, OfflineState.downloading);
    expect(library.item(autoCid)?.state, OfflineState.waiting);
    expect(rig.engine.downloadsStopped, ['$autoCid']);
    expect(starts(autoCid), 1);
    expect(rig.host.handedOff, isEmpty);
  });

  test('a continued task left with only auto-cached parts ends when 仅Wi-Fi下自动缓存 goes on', () async {
    rig.host.continuedProcessing = true;
    await prefs.setAutoCacheWifiOnly(false);
    final library = await rig.started();
    await library.enqueue([auto()]);
    await library.settled();
    rig.host.continuedStarted!();
    await library.settled();

    await prefs.setAutoCacheWifiOnly(true);
    await library.settled();

    expect(rig.host.calls, contains('endContinued true'));
    expect(library.item(autoCid)?.state, OfflineState.downloading, reason: 'on Wi-Fi in the foreground it goes on');
  });
}

import 'package:bili_core/api.dart';
import 'package:bilifast/offline/offline_models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../playback/fakes.dart';
import 'disk_test_support.dart';

const _riskControl = '{"code":-352,"message":"-352","ttl":1}';

/// The queue's hold after a refusal: what lifts it, and what 收藏后自动缓存's enqueue leaves as it is.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Rig rig;

  setUp(() => rig = Rig());
  tearDown(() => rig.dispose());

  int playUrls() => rig.http.to(Canned.playUrlPath).length;

  Map<String, Object?> lastEnqueued() => {
    for (final MapEntry(:key, :value)
        in rig.logs.events.lastWhere((event) => event.msg == 'offline enqueued').f.entries)
      key: value.toJson(),
  };

  test('risk control holds the queue; an enqueue that doesn\'t resume leaves it held and asks no playurl', () async {
    final library = await rig.started();
    rig.http.routes[Canned.playUrlPath] = (200, _riskControl);
    await library.enqueue([offlineRequest(cid: 1)]);
    await library.settled();
    expect(library.item(1)!.failure, OfflineFailure.network);
    expect(library.heldForRiskControl, isTrue);
    final asked = playUrls();

    rig.http.routes[Canned.playUrlPath] = (200, Canned.playUrl());
    await library.enqueue([offlineRequest(cid: 2), offlineRequest(cid: 3)], resume: false);
    await library.settled();
    expect(playUrls(), asked);
    expect([library.item(2)!.state, library.item(3)!.state], [OfflineState.waiting, OfflineState.waiting]);
    expect(library.heldForRiskControl, isTrue);
    expect(lastEnqueued(), containsPair('held', true));

    await library.enqueue([offlineRequest(cid: 4)]);
    await library.settled();
    expect(library.heldForRiskControl, isFalse);
    expect(playUrls(), greaterThan(asked), reason: 'the sheet\'s tap lifts it');
    expect(library.item(2)!.state, OfflineState.downloading);
  });

  test('an enqueue that doesn\'t resume into a queue nothing holds starts as any other', () async {
    final library = await rig.started();
    await library.enqueue([offlineRequest(cid: 1)], resume: false);
    await library.settled();
    expect(library.item(1)!.state, OfflineState.downloading);
    expect(lastEnqueued(), isNot(contains('held')));
  });

  test('a lost connection holds the queue, but not as risk control', () async {
    final library = await rig.started();
    rig.http.errors[Canned.playUrlPath] = const BiliError.network('SocketException');
    await library.enqueue([offlineRequest(cid: 1), offlineRequest(cid: 2)]);
    await library.settled();
    expect(library.item(1)!.failure, OfflineFailure.network);
    expect(library.item(2)!.state, OfflineState.waiting, reason: 'held');
    expect(library.heldForRiskControl, isFalse);
  });

  test('the return lifts the hold for risk control', () async {
    final library = await rig.started();
    rig.http.routes[Canned.playUrlPath] = (200, _riskControl);
    await library.enqueue([offlineRequest(cid: 1)]);
    await library.settled();
    expect(library.heldForRiskControl, isTrue);

    lifecycle(toBackground);
    await library.settled();
    lifecycle(toForeground);
    await library.settled();
    expect(library.heldForRiskControl, isFalse);
  });
}

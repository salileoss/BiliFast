import 'package:bili_core/devlog.dart';
import 'package:bilifast/player/keep_awake.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('sends only when the first hold starts and the last one ends', () async {
    final sent = <bool>[];
    final awake = KeepAwake((on) async => sent.add(on));
    final page = Object(), test = Object();
    awake.hold(page, false);
    awake.hold(page, true);
    awake.hold(page, true);
    awake.hold(test, true);
    awake.hold(page, false);
    expect(awake.on, isTrue);
    awake.hold(test, false);
    awake.hold(test, false);
    await Future<void>.delayed(Duration.zero);
    expect(sent, [true, false]);
    expect(awake.on, isFalse);
  });

  test('a send that failed is sent again by the next hold', () async {
    final sent = <bool>[];
    var fails = true;
    final logs = MemorySink();
    final awake = KeepAwake((on) async {
      sent.add(on);
      if (fails) throw StateError('no host');
    }, logger: Logger(session: 'test')..add(logs));
    final page = Object(), card = Object();
    awake.hold(page, true);
    await Future<void>.delayed(Duration.zero);
    expect(logs.events.where((event) => event.msg == 'keep awake failed'), hasLength(1));
    fails = false;
    awake.hold(card, true);
    await Future<void>.delayed(Duration.zero);
    expect(sent, [true, true]);
    awake.hold(page, true);
    await Future<void>.delayed(Duration.zero);
    expect(sent, [true, true], reason: 'once through, a hold that changes nothing sends nothing');
  });
}

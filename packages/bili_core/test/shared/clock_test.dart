import 'package:bili_core/shared.dart';
import 'package:test/test.dart';

void main() {
  test('manual clock', () {
    final manual = ManualClock(100);
    expect(manual.clock.nowMs(), 100);
    manual.advance(50);
    expect(manual.clock.nowMs(), 150);
    manual.set(10);
    expect(manual.clock.nowMs(), 10);
  });
}

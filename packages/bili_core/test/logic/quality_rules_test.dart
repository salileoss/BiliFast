import 'package:bili_core/api.dart' show TrackSelector;
import 'package:bili_core/logic.dart';
import 'package:test/test.dart';

void main() {
  test('needs VIP from 112', () {
    expect(QualityRules.needsVip(80), isFalse);
    expect(QualityRules.needsVip(111), isFalse);
    expect(QualityRules.needsVip(112), isTrue);
    expect(QualityRules.needsVip(127), isTrue);
  });

  test('auto quality respects VIP', () {
    expect(QualityRules.auto(offered: [120, 116, 80, 64], isVip: false), 80);
    expect(QualityRules.auto(offered: [120, 80], isVip: true), 120);
  });

  test('auto quality picks the highest whatever the order', () {
    expect(QualityRules.auto(offered: [32, 80, 64, 116], isVip: false), 80);
    expect(QualityRules.auto(offered: [32, 80, 64, 116], isVip: true), 116);
  });

  test('auto quality is null when nothing is playable', () {
    expect(QualityRules.auto(offered: [], isVip: true), isNull);
    expect(QualityRules.auto(offered: [120, 116], isVip: false), isNull);
  });

  group("自动's ceiling", () {
    test('the top of what the account may play, never 真彩 HDR or 杜比视界 so it never counts as a hand pick', () {
      expect(QualityRules.autoCeiling(isVip: true), 127);
      expect(QualityRules.autoCeiling(isVip: false), 80);
      expect(QualityRules.needsVip(QualityRules.autoCeiling(isVip: false)), isFalse);
      for (final isVip in [true, false]) {
        expect(TrackSelector.isHdr(QualityRules.autoCeiling(isVip: isVip)), isFalse);
      }
    });

    test('the best each account may play of every quality Bilibili names', () {
      const offered = [127, 126, 125, 120, 116, 112, 80, 74, 64, 32, 16];
      for (final isVip in [true, false]) {
        expect(QualityRules.autoCeiling(isVip: isVip), QualityRules.auto(offered: offered, isVip: isVip));
      }
    });
  });
}

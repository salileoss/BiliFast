abstract final class QualityRules {
  /// Bilibili's qn values from 112 (1080P+) up are paid-member only.
  static bool needsVip(int qn) => qn >= 112;

  /// The best quality offered that the account may play.
  static int? auto({required List<int> offered, required bool isVip}) {
    int? best;
    for (final qn in offered) {
      if ((isVip || !needsVip(qn)) && (best == null || qn > best)) best = qn;
    }
    return best;
  }

  /// What 清晰度's 自动 saves: the top of what the account may play (8K, else 1080P), a ceiling rather than the quality
  /// one video landed on, so each open takes the best its own video offers under 优先播放HDR清晰度 as it stands then.
  static int autoCeiling({required bool isVip}) => isVip ? 127 : 80;
}

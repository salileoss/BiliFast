import 'package:flutter/widgets.dart';

import '../shared/theme.dart';

/// The supplied account-switch reference: an instruction band, 80 pt rows and round 48 pt faces.
abstract final class AccountSwitchTheme {
  static const barHeight = 44.0;
  static const titleSize = 17.0;
  static const actionSize = 16.0;
  static const hintSize = 12.0;
  static const hintHeight = 33.0;
  static const rowHeight = 80.0;
  static const inset = 12.0;
  static const avatar = 48.0;
  static const avatarGap = 12.0;
  static const nameSize = 15.0;
  static const noteSize = 12.0;
  static const noteGap = 4.0;
  static const sectionGap = 12.0;
  static const check = 22.0;
  static const checkGlyph = 17.0;
  static const plus = 26.0;
  static const actionWidth = 64.0;
  static const rule = 1 / 3;

  static Color get page => tone(0xFFF1F2F3, 0xFF101010);
  static Color get surface => BiliColors.card;
  static Color get addFill => tone(0xFFF6F7F8, 0xFF242628);
  static Color get ruleColor => tone(0xFFE3E5E7, 0xFF242628);
  static Color get checkInk => BiliColors.card;
  static Color get icon => tone(0xFF61666D, 0xFFA2A7AE);
}

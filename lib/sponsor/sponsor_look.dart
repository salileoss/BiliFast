import 'dart:ui' show Color;

import 'package:bili_core/api.dart' show SponsorCategory;

import '../shared/theme.dart';

/// What the player does with a category's segments: [auto] skips (mutes, or jumps to a point) by itself and says so
/// in a note with 撤销 (取消 for a mute); [manual] offers it in a note; [mark] only marks the bar; [off] ignores them.
enum SkipMode { auto, manual, mark, off }

/// Each category's name, colour, the modes it offers and its default, as 空降助手 settings show them.
extension SponsorLook on SponsorCategory {
  String get label => switch (this) {
    SponsorCategory.sponsor => '恰饭广告',
    SponsorCategory.selfpromo => '自我推广',
    SponsorCategory.interaction => '三连提醒',
    SponsorCategory.intro => '片头',
    SponsorCategory.outro => '片尾',
    SponsorCategory.preview => '回顾预告',
    SponsorCategory.padding => '前后黑屏',
    SponsorCategory.musicOfftopic => '非音乐部分',
    SponsorCategory.filler => '闲聊离题',
    SponsorCategory.jumpscare => '惊吓片段',
    SponsorCategory.poiHighlight => '精彩时刻',
  };

  Color get color => switch (this) {
    SponsorCategory.sponsor => SponsorTheme.sponsor,
    SponsorCategory.selfpromo => SponsorTheme.selfpromo,
    SponsorCategory.interaction => SponsorTheme.interaction,
    SponsorCategory.intro => SponsorTheme.intro,
    SponsorCategory.outro => SponsorTheme.outro,
    SponsorCategory.preview => SponsorTheme.preview,
    SponsorCategory.padding => SponsorTheme.padding,
    SponsorCategory.musicOfftopic => SponsorTheme.musicOfftopic,
    SponsorCategory.filler => SponsorTheme.filler,
    SponsorCategory.jumpscare => SponsorTheme.jumpscare,
    SponsorCategory.poiHighlight => SponsorTheme.poiHighlight,
  };

  /// 惊吓片段 is only ever muted, and an offer to mute it would come with the scare itself, so it has no manual mode.
  List<SkipMode> get modes =>
      this == SponsorCategory.jumpscare ? const [SkipMode.auto, SkipMode.mark, SkipMode.off] : SkipMode.values;

  /// The browser plugin's defaults.
  SkipMode get defaultMode => switch (this) {
    SponsorCategory.sponsor ||
    SponsorCategory.padding ||
    SponsorCategory.musicOfftopic ||
    SponsorCategory.jumpscare => SkipMode.auto,
    SponsorCategory.selfpromo ||
    SponsorCategory.interaction ||
    SponsorCategory.intro ||
    SponsorCategory.outro ||
    SponsorCategory.poiHighlight => SkipMode.manual,
    SponsorCategory.preview => SkipMode.mark,
    SponsorCategory.filler => SkipMode.off,
  };

  /// The mode's words: its label in this category's row and on its choice page, and the note under it there.
  ({String label, String? note}) modeWords(SkipMode mode) => switch ((this, mode)) {
    (SponsorCategory.jumpscare, SkipMode.auto) => (label: '自动静音', note: '片段内静音'),
    (SponsorCategory.poiHighlight, SkipMode.auto) => (label: '自动跳转', note: '打开时直接跳到精彩时刻'),
    (SponsorCategory.poiHighlight, SkipMode.manual) => (label: '提示跳转', note: '提示后点按跳转'),
    (_, SkipMode.auto) => (label: '自动跳过', note: '跳过后可撤销'),
    (_, SkipMode.manual) => (label: '手动跳过', note: '提示后点按跳过'),
    (_, SkipMode.mark) => (label: '仅标记', note: '只在进度条标出'),
    (_, SkipMode.off) => (label: '关闭', note: null),
  };
}

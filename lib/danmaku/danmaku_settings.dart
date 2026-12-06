import 'package:bili_core/danmaku.dart';
import 'package:flutter/foundation.dart';

import '../app/form_factor.dart';
import '../device/orientation.dart';
import 'danmaku_scene.dart';

/// The 弹幕设置 panel's values, kept for every video (BiliNative `DanmakuSettings.swift`). Whether danmaku show at all
/// is the 弹 switch in `PlayerPrefs`, not part of these.
@immutable
final class DanmakuSettings {
  const DanmakuSettings({
    this.area = 0.5,
    this.opacity = 1,
    this.scale = 1,
    double? scaleLandscape,
    double? scaleVertical,
    this.speed = 2,
    this.filter = const DanmakuFilterOptions(),
    this.peopleShield = true,
  }) : scaleLandscape = scaleLandscape ?? scale,
       scaleVertical = scaleVertical ?? scale;

  /// 显示区域's five stops: the share of the video's height the lanes may use.
  static const areas = [0.1, 0.25, 0.5, 0.75, 1.0];

  /// 不透明度's range, read off 40 (70% sits at 62% of the track).
  static const minOpacity = 0.2;
  static const maxOpacity = 1.0;

  /// 字体大小's range, read off 24 and 40 (100% sits a third of the way along).
  static const minScale = 0.5;
  static const maxScale = 2.0;

  /// Seconds a scrolling danmaku takes to cross the screen, 极慢 to 极快.
  static const scrollDurations = [11.0, 9.0, 7.0, 5.5, 4.0];
  static const speedNames = ['极慢', '较慢', '适中', '较快', '极快'];

  final double area;
  final double opacity;

  /// 字体大小 is kept for each presentation (GitHub issue 5; the official app keeps one): [scale] is the small
  /// player's, and full screen's two start from it.
  final double scale;
  final double scaleLandscape;
  final double scaleVertical;

  /// Index into [scrollDurations].
  final int speed;
  final DanmakuFilterOptions filter;

  /// 人像防挡: danmaku pass behind the people in the picture, on videos Bilibili made a mask for.
  final bool peopleShield;

  double get scrollDuration => scrollDurations[speed.clamp(0, scrollDurations.length - 1)];

  String get speedName => speedNames[speed.clamp(0, speedNames.length - 1)];

  double scaleIn(Presentation presentation) => switch (presentation) {
    Presentation.inline => scale,
    Presentation.landscape => scaleLandscape,
    Presentation.vertical => scaleVertical,
  };

  DanmakuSettings withScaleIn(Presentation presentation, double value) => switch (presentation) {
    Presentation.inline => copyWith(scale: value),
    Presentation.landscape => copyWith(scaleLandscape: value),
    Presentation.vertical => copyWith(scaleVertical: value),
  };

  DanmakuOptions display({required Presentation presentation, FormFactor formFactor = FormFactor.phone}) =>
      DanmakuOptions(
        area: area,
        opacity: opacity,
        scale: scaleIn(presentation),
        scrollDuration: scrollDuration,
        presentation: presentation,
        formFactor: formFactor,
      );

  DanmakuSettings copyWith({
    double? area,
    double? opacity,
    double? scale,
    double? scaleLandscape,
    double? scaleVertical,
    int? speed,
    DanmakuFilterOptions? filter,
    bool? peopleShield,
  }) => DanmakuSettings(
    area: area ?? this.area,
    opacity: opacity ?? this.opacity,
    scale: scale ?? this.scale,
    scaleLandscape: scaleLandscape ?? this.scaleLandscape,
    scaleVertical: scaleVertical ?? this.scaleVertical,
    speed: speed ?? this.speed,
    filter: filter ?? this.filter,
    peopleShield: peopleShield ?? this.peopleShield,
  );

  /// Settings saved by an older build lack newer keys; they take the defaults instead of failing, as does a value of the
  /// wrong type, alone.
  factory DanmakuSettings.fromJson(Map<String, Object?> json) {
    const fallback = DanmakuSettings();
    double number(String key, double value, double low, double high) => (switch (json[key]) {
      final num n => n.toDouble(),
      _ => value,
    }).clamp(low, high);
    // Saved before 字体大小 was kept per presentation: full screen takes the one size there was.
    final scale = number('scale', fallback.scale, minScale, maxScale);
    return DanmakuSettings(
      area: number('area', fallback.area, areas.first, areas.last),
      opacity: number('opacity', fallback.opacity, minOpacity, maxOpacity),
      scale: scale,
      scaleLandscape: number('scaleLandscape', scale, minScale, maxScale),
      scaleVertical: number('scaleVertical', scale, minScale, maxScale),
      speed: (switch (json['speed']) {
        final num n => n.toInt(),
        _ => fallback.speed,
      }).clamp(0, scrollDurations.length - 1),
      filter: switch (json['filter']) {
        final Map<String, Object?> filter => DanmakuFilterOptions.fromJson(filter),
        _ => fallback.filter,
      },
      peopleShield: switch (json['peopleShield']) {
        final bool on => on,
        _ => fallback.peopleShield,
      },
    );
  }

  Map<String, Object?> toJson() => {
    'area': area,
    'opacity': opacity,
    'scale': scale,
    'scaleLandscape': scaleLandscape,
    'scaleVertical': scaleVertical,
    'speed': speed,
    'filter': filter.toJson(),
    'peopleShield': peopleShield,
  };

  @override
  bool operator ==(Object other) =>
      other is DanmakuSettings &&
      other.area == area &&
      other.opacity == opacity &&
      other.scale == scale &&
      other.scaleLandscape == scaleLandscape &&
      other.scaleVertical == scaleVertical &&
      other.speed == speed &&
      other.filter == filter &&
      other.peopleShield == peopleShield;

  @override
  int get hashCode => Object.hash(area, opacity, scale, scaleLandscape, scaleVertical, speed, filter, peopleShield);

  @override
  String toString() => 'DanmakuSettings(${toJson()})';
}

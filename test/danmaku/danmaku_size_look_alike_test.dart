import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bili_core/danmaku.dart';
import 'package:bilifast/danmaku/danmaku_scene.dart';
import 'package:bilifast/danmaku/danmaku_sprites.dart';
import 'package:bilifast/device/orientation.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shared/text_lines.dart';

/// Flutter draws PingFang 2% wider than its size on the phone (differences 33, 35 and 37: 67.3, 38.2 and 45.9 px at
/// 22, 12.5 and 15 pt; differences 36's 14 pt 不透明度 against the official 293's), which the stand-in doesn't: an advance measured here
/// times this is the phone's.
const phoneWidening = 1.02;

/// One of KaiC's pairs at 字体大小 100% and 显示区域 25%, measured on the official shot at 3×: the CJK advance (the
/// period of a 哈 run, or @毕导 scaled against 289's), the lane pitch (the same glyph on two lanes), the lanes it
/// shows, and the outline past the glyph edges.
final class _Pair {
  const _Pair(this.name, this.presentation, this.area, this.advance, this.pitch, this.lanes, this.outline);

  final String name;
  final Presentation presentation;
  final Size area;
  final double advance;
  final double pitch;
  final int? lanes;
  final double? outline;
}

const _pairs = [
  _Pair('289 landscape', Presentation.landscape, Size(956, 440), 65.1, 96.4, 3, 2.9),
  _Pair('290 small player', Presentation.inline, Size(440, 247.5), 45.0, 72.3, 2, 1.9),
  // 291's 8 lanes are a share of more than this box (danmaku_options_test's 竖屏 group); its outline is black on black.
  _Pair('291 竖屏', Presentation.vertical, Size(440, 425), 45.35, 69.0, null, null),
];

DisplayDanmaku _top(String text) => DisplayDanmaku(
  elem: DanmakuElem(progressMs: 4500, mode: 5, content: text),
  text: text,
  isOwn: false,
);

DanmakuScene _laidOut(_Pair pair, List<String> texts) {
  final scene = DanmakuScene()..size = pair.area;
  addTearDown(scene.dispose);
  scene.step(
    5,
    timeline: DanmakuTimeline()..add([for (final text in texts) _top(text)]),
    options: DanmakuOptions(area: 0.25, opacity: 0.7, presentation: pair.presentation),
  );
  return scene;
}

/// [draw] at 3×, premultiplied RGBA; saved as [shot] under BILIFAST_SHOTS when that is set.
Future<(ByteData, int)> _render(WidgetTester tester, Size size, void Function(Canvas) draw, {String? shot}) async {
  final width = (size.width * 3).ceil(), height = (size.height * 3).ceil();
  final recorder = ui.PictureRecorder();
  draw(Canvas(recorder)..scale(3));
  final picture = recorder.endRecording();
  final bytes = await tester.runAsync(() async {
    final image = await picture.toImage(width, height);
    final folder = Platform.environment['BILIFAST_SHOTS'];
    if (folder != null && shot != null) {
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      File('$folder/$shot.png')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(png!.buffer.asUint8List());
    }
    final raw = await image.toByteData();
    image.dispose();
    return raw;
  });
  picture.dispose();
  return (bytes!, width);
}

/// Ink down column [x], in pixels' worth of alpha.
double _inkDown((ByteData, int) image, int x) {
  final (bytes, width) = image;
  final height = bytes.lengthInBytes ~/ 4 ~/ width;
  return [for (var y = 0; y < height; y++) bytes.getUint8((y * width + x) * 4 + 3) / 255].fold(0.0, (a, b) => a + b);
}

double _fontOf(Presentation presentation) => switch (presentation) {
  Presentation.inline => BiliMetrics.danmakuFont,
  Presentation.landscape => BiliMetrics.danmakuFontFullScreen,
  Presentation.vertical => BiliMetrics.danmakuFontVertical,
};

void main() {
  for (final pair in _pairs) {
    testWidgets('${pair.name}: the official advance and lane pitch', (tester) async {
      await useSystemFont(tester);
      final short = '哈' * 5, long = '哈' * 25;
      final scene = _laidOut(pair, [short, long, '@毕导', '《没那么多》']);
      final shown = {for (final danmaku in scene.visible) danmaku.text: danmaku.rect};
      if (pair.lanes case final lanes?) expect(shown, hasLength(lanes), reason: 'the lanes 25% holds');

      final advance = (shown[long]!.width - shown[short]!.width) / 20 * 3;
      expect(advance * phoneWidening, closeTo(pair.advance, 1), reason: '$advance px here');
      final pitch = (shown[long]!.center.dy - shown[short]!.center.dy) * 3;
      expect(pitch, closeTo(pair.pitch, 1));

      await _render(tester, scene.size, (canvas) {
        canvas.drawColor(const Color(0xFF6E6E6E), BlendMode.src);
        scene.paint(canvas);
      }, shot: 'danmaku-${pair.presentation.name}-ours');
    });
  }

  for (final pair in _pairs.where((pair) => pair.outline != null)) {
    testWidgets('${pair.name}: the outline reaches as far past the glyphs as the official one', (tester) async {
      await useSystemFont(tester);
      final scene = _laidOut(pair, ['一一一']);
      final drawn = await _render(tester, scene.size, scene.paint);
      // The test's rasteriser thickens the fill's edges, so the reach is read against a sprite with a known outline:
      // down a column of the bar, fill and outline together grow by twice the outline.
      final known = DanmakuSprites().of(_top('一一一'), pointSize: _fontOf(pair.presentation), outline: 1 / 3);
      final reference = await _render(tester, known.size, (canvas) => canvas.drawPicture(known.picture));
      final grown =
          _inkDown(drawn, (scene.visible.single.rect.center.dx * 3).round()) -
          _inkDown(reference, (known.size.width * 1.5).round());
      expect(1 + grown / 2, closeTo(pair.outline!, 0.3));
    });
  }
}

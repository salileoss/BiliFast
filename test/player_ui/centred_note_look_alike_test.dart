import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bilifast/player_ui/player_notes.dart';
import 'package:bilifast/player_ui/player_notes_view.dart';
import 'package:bilifast/player_ui/portrait_controls.dart';
import 'package:bilifast/player_ui/seek_bar.dart';
import 'package:bilifast/player_ui/vertical_chrome.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/video_player_area.dart' show verticalBand;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player_session.dart';
import '../support/look_alike.dart';
import '../support/stand_in_fonts.dart';
import '../video/mixed_lines.dart' show appTheme;
import 'portrait_controls_test.dart' as small;
import 'vertical_chrome_test.dart' as vertical;

/// 307: 竖屏 with a wide video and 已成功切换至720P 准高清 centred over the video's bottom, as an iPhone 17 Pro Max draws
/// it at 3×, the video a flat grey so the box shows; then a note with its pink word in 竖屏 and in the small player, and
/// the pink word after a full-width mark in either look. With BILIFAST_SHOTS naming a folder outside the repo, the shots are saved there.
void main() {
  const grey = Color(0xFF808080);
  const videoHeight = 440 / BiliMetrics.videoAspect;
  // 竖屏's 16:9 picture in its band, in px; 307's ends at 1564.
  final verticalBottom = (956 * verticalBand(upright: false) / 2 + videoHeight / 2) * 3;
  // The small player under the island.
  const smallTop = 62.0;

  Future<_Shot> render(WidgetTester tester, String name, FakePlayerSession session, Widget chrome) async {
    final saved = BiliFonts.family;
    addTearDown(() => BiliFonts.family = saved);
    await tester.runAsync(loadSystemFontStandIns);
    await tester.runAsync(SeekBar.precache);
    showAsPhone(tester);
    BiliFonts.family = BiliFonts.system;
    session
      ..title = '你归骰叔叔最阴了'
      ..duration.value = 300
      ..videoShape = (width: 1920, height: 1080);
    final videoTop = chrome is VerticalChrome ? verticalBottom / 3 - videoHeight : smallTop;
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        builder: (context, child) => RepaintBoundary(key: const ValueKey('screen'), child: child!),
        home: Material(
          color: BiliColors.videoBackground,
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned(
                left: 0,
                right: 0,
                top: videoTop,
                height: videoHeight,
                child: const ColoredBox(color: grey),
              ),
              if (chrome is VerticalChrome)
                chrome
              else
                Positioned(left: 0, right: 0, top: smallTop, height: videoHeight, child: chrome),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return _Shot.take(tester, name);
  }

  Future<_Shot> renderVertical(WidgetTester tester, String name, String text, {NoteAction? action}) async {
    final rig = vertical.Rig();
    addTearDown(() {
      rig.chrome.dispose();
      rig.panels.dispose();
      rig.orientation.dispose();
      rig.session.dispose();
    });
    rig.session.notes.add(text, action: action, stay: true);
    return render(tester, name, rig.session, VerticalChrome(ui: rig.ui));
  }

  Future<_Shot> renderSmall(WidgetTester tester, String name, String text, {NoteAction? action}) async {
    final rig = small.Rig();
    addTearDown(() {
      rig.chrome.dispose();
      rig.panels.dispose();
      rig.orientation.dispose();
      rig.session.dispose();
    });
    rig.session.notes.add(text, action: action, stay: true);
    return render(tester, name, rig.session, PortraitControls(ui: rig.ui));
  }

  bool dark(Color c) => c.r < 60 / 255;
  bool white(Color c) => c.r > 160 / 255 && c.b > 160 / 255;
  bool pink(Color c) => c.r > 0.7 && c.g < 0.6;

  /// The note's box over the grey between rows [y0] and [y1]: its columns, then its rows down a column clear of the
  /// corners and the words.
  ((int, int), (int, int)) boxIn(_Shot shot, int y0, int y1) {
    final across = shot.runs(0, 1320, y0, y1, dark).single;
    final down = shot.column(across.left + 28, y0, y1, dark).single;
    return ((across.left, across.right), down);
  }

  testWidgets("307: the box's rows and columns, its corners and its words centred in it", (tester) async {
    final shot = await renderVertical(tester, '307', '已成功切换至720P 准高清');
    // Down the column 370 px in, clear of the words and the corners. 307's box covers rows 1369-1498, 65 px above
    // its video's bottom at 1564; our band puts the video's bottom at verticalBottom.
    final shift = verticalBottom - 1564;
    final box = shot.column(370, 1200, 1600, dark).where((run) => run.$2 < verticalBottom).single;
    expect(box.$1, closeTo(1369 + shift, 2));
    expect(box.$2, closeTo(1498 + shift, 2));
    // Across the box clear of the words and the corners: 307's 344 to 975.
    final columns = shot.row(box.$1 + 28, 200, 1120, dark).single;
    expect(columns.$1, closeTo(344, 2));
    expect(columns.$2, closeTo(975, 2));
    // 8 pt corners: 11 px under its top, 307's edge is at 347.
    expect(shot.row(box.$1 + 11, 330, 370, dark).first.$1, closeTo(347, 1.5));
    expect(shot.pixel(500, box.$1 + 10).r * 255, closeTo(_over(grey, CentredNoteTheme.fill).r * 255, 1));
    // The words: 307's ink 384-935 across, 44 to 86 px under the box's top.
    final words = shot.runs(344, 976, box.$1, box.$2 + 1, white, merge: 40).single;
    expect(words.left, closeTo(384, 2));
    expect(words.right, closeTo(935, 3));
    expect(words.top - box.$1, closeTo(1413 - 1369, 2));
    expect(words.bottom - box.$1, closeTo(1455 - 1369, 2));
  });

  testWidgets("竖屏: a note's pink word 12 pt after its words, the box centred around both", (tester) async {
    final shot = await renderVertical(tester, 'vertical-action', '已跳过恰饭广告', action: NoteAction('撤销', () {}));
    final (columns, rows) = boxIn(shot, 1200, verticalBottom.floor() - 6);
    expect(verticalBottom - (rows.$2 + 1), closeTo(CentredNoteTheme.overVideo * 3, 1.5));
    expect((columns.$1 + columns.$2) / 2, closeTo(660, 1.5));
    final words = shot.runs(columns.$1, columns.$2, rows.$1, rows.$2 + 1, white, merge: 40).single;
    final label = shot.runs(columns.$1, columns.$2, rows.$1, rows.$2 + 1, pink, merge: 40).single;
    // 12 pt between the words and the pink word and 12 pt in at either end, ink to ink within the glyphs' own sides.
    expect(label.left - words.right - 1, closeTo(SponsorTheme.noteActionGap * 3, 6));
    expect(words.left - columns.$1, closeTo(CentredNoteTheme.inset * 3, 6));
    expect(columns.$2 - label.right, closeTo(CentredNoteTheme.inset * 3, 6));
    expect(label.top, closeTo(words.top, 2));
    expect(label.bottom, closeTo(words.bottom, 2));
  });

  testWidgets('the small player: the same note centred, 8 pt over its bottom row', (tester) async {
    final shot = await renderSmall(tester, 'small-action', '已跳过恰饭广告', action: NoteAction('撤销', () {}));
    const playerBottom = (smallTop + videoHeight) * 3;
    final (columns, rows) = boxIn(shot, 600, 790);
    expect(playerBottom - (rows.$2 + 1), closeTo(CentredNoteTheme.smallRows * 3, 1.5));
    expect(rows.$2 - rows.$1 + 1, closeTo(CentredNoteTheme.height * 3, 1.5));
    expect((columns.$1 + columns.$2) / 2, closeTo(660, 1.5));
    expect(shot.runs(columns.$1, columns.$2, rows.$1, rows.$2 + 1, pink, merge: 40), hasLength(1));
  });

  testWidgets('after a full-width mark the pink word stands as far from the ink as after a character, in either look', (
    tester,
  ) async {
    var shots = 0;

    /// In px, from the words' ink to the pink word's.
    Future<int> inkGap(NoteLook look, String text, String label) async {
      final session = FakePlayerSession();
      addTearDown(session.dispose);
      session.notes.add(text, action: NoteAction(label, () {}), stay: true);
      final column = Center(
        child: PlayerNoteColumn(notes: session.notes, look: look),
      );
      final shot = await render(tester, 'mark-${look.name}-${shots++}', session, column);
      final (columns, rows) = boxIn(shot, 190, 920);
      final words = shot.runs(columns.$1, columns.$2, rows.$1, rows.$2 + 1, white, merge: 40).single;
      final word = shot.runs(columns.$1, columns.$2, rows.$1, rows.$2 + 1, pink, merge: 40).single;
      return word.left - words.right - 1;
    }

    for (final look in NoteLook.values) {
      final character = await inkGap(look, '已跳过恰饭广告', '撤销');
      for (final text in ['跳过恰饭广告？', '跳到精彩时刻？', '静音片头？', '跳过片头！', '跳过片头，', '跳过片头。']) {
        expect(await inkGap(look, text, '跳过'), closeTo(character, 2), reason: '${look.name}: $text');
      }
    }
  });
}

/// [top] drawn over [ground].
Color _over(Color ground, Color top) => Color.alphaBlend(top, ground);

final class _Run {
  const _Run(this.left, this.right, this.top, this.bottom);

  final int left;
  final int right;
  final int top;
  final int bottom;

  @override
  String toString() => '[$left-$right, $top-$bottom]';
}

/// A 3× shot's pixels.
final class _Shot {
  _Shot(this._rgba, this._width);

  final ByteData _rgba;
  final int _width;

  static Future<_Shot> take(WidgetTester tester, String name) async {
    final render = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('screen')));
    final shot = await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 3);
      final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      final shot = _Shot(rgba!, image.width);
      image.dispose();
      final shots = Platform.environment['BILIFAST_SHOTS'];
      if (shots != null) {
        File('$shots/centred-note-$name.png')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(png!.buffer.asUint8List());
      }
      return shot;
    });
    return shot!;
  }

  Color pixel(int x, int y) {
    final i = (y * _width + x) * 4;
    return Color.fromARGB(255, _rgba.getUint8(i), _rgba.getUint8(i + 1), _rgba.getUint8(i + 2));
  }

  /// The columns in [x0, x1) where any pixel in rows [y0, y1) passes [lit], joined across gaps of up to [merge].
  List<_Run> runs(int x0, int x1, int y0, int y1, bool Function(Color) lit, {int merge = 0}) {
    final out = <_Run>[];
    int? left, right, top, bottom;
    for (var x = x0; x < x1; x++) {
      final ys = [
        for (var y = y0; y < y1; y++)
          if (lit(pixel(x, y))) y,
      ];
      if (ys.isEmpty) continue;
      if (left != null && x - right! <= merge + 1) {
        right = x;
        top = ys.first < top! ? ys.first : top;
        bottom = ys.last > bottom! ? ys.last : bottom;
      } else {
        if (left != null) out.add(_Run(left, right!, top!, bottom!));
        (left, right, top, bottom) = (x, x, ys.first, ys.last);
      }
    }
    if (left != null) out.add(_Run(left, right!, top!, bottom!));
    return out;
  }

  /// The stretches of rows [y0, y1) in column [x] that pass [lit], ends inclusive.
  List<(int, int)> column(int x, int y0, int y1, bool Function(Color) lit) =>
      _stretches(y0, y1, (y) => lit(pixel(x, y)));

  /// The stretches of columns [x0, x1) in row [y] that pass [lit], ends inclusive.
  List<(int, int)> row(int y, int x0, int x1, bool Function(Color) lit) => _stretches(x0, x1, (x) => lit(pixel(x, y)));

  static List<(int, int)> _stretches(int from, int to, bool Function(int) lit) {
    final out = <(int, int)>[];
    int? start;
    for (var i = from; i < to; i++) {
      if (lit(i)) {
        start ??= i;
      } else if (start != null) {
        out.add((start, i - 1));
        start = null;
      }
    }
    if (start != null) out.add((start, to - 1));
    return out;
  }
}

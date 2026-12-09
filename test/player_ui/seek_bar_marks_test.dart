import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bili_core/api.dart' show Chapter;
import 'package:bilifast/device/orientation.dart';
import 'package:bilifast/player_ui/bar_marks.dart';
import 'package:bilifast/player_ui/chrome_state.dart';
import 'package:bilifast/player_ui/landscape_chrome.dart';
import 'package:bilifast/player_ui/panels/panel_controller.dart';
import 'package:bilifast/player_ui/player_ui.dart';
import 'package:bilifast/player_ui/seek_bar.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_player_session.dart';
import '../support/look_alike.dart';
import '../support/stand_in_fonts.dart';
import '../video/mixed_lines.dart' show appTheme;

const _black = Color(0xFF000000);
const _green = SponsorTheme.sponsor;
const _shotKey = ValueKey('shot');

/// 空降助手's marks on a lone bar, 218 pt wide over black, read in px at 3×. The TV's bar maps second s of 100 to
/// 9 + 2s pt; at rest it is rows 33-38, held rows 30-41; 竖屏's held bar keeps its bottom edge, rows 21-38.
void main() {
  testWidgets("a mark fills its seconds at the bar's height in its colour, the track just outside", (tester) async {
    final bar = _Bar();
    await bar.mount(tester, marks: _marks([const BarMark(30, 50, _green)]));
    final shot = await bar.shoot(tester);
    // 69 to 109 pt.
    for (var y = 33; y <= 38; y++) {
      expect(shot.row(y, _green), [(207, 326)], reason: 'row $y');
      expect(shot.pixel(206, y), _near(_track));
      expect(shot.pixel(327, y), _near(_track));
    }
    expect(shot.pixel(260, 32), _black);
    expect(shot.pixel(260, 39), _black);
  });

  testWidgets("seconds map as the played part's do: with the playhead on a mark's start, the pink ends there", (
    tester,
  ) async {
    final bar = _Bar()..position = 30;
    await bar.mount(tester, marks: _marks([const BarMark(30, 50, _green)]));
    expect(
      bar.painter(tester),
      paints
        ..rrect()
        ..rrect()
        ..rrect(color: BiliColors.videoPink, rrect: RRect.fromLTRBR(0, 11, 69, 13, const Radius.circular(1)))
        ..rect(color: _green, rect: const Rect.fromLTRB(69, 11, 109, 13)),
    );
  });

  testWidgets('a point is pointWidth wide, centred on its second', (tester) async {
    final bar = _Bar();
    // 109.5 pt, so its 3 pt fall on whole px: 324-332.
    await bar.mount(tester, marks: _marks([const BarMark(50.25, 50.25, SponsorTheme.poiHighlight)]));
    final shot = await bar.shoot(tester);
    expect(SponsorTheme.pointWidth * 3, 9);
    expect(shot.row(35, SponsorTheme.poiHighlight), [(324, 332)]);
    expect(shot.pixel(323, 35), _near(_track));
    expect(shot.pixel(333, 35), _near(_track));
  });

  testWidgets("a short segment's mark is rangeMinWidth wide, centred on its seconds", (tester) async {
    // A second of an hour is 0.06 pt; centred on 109 pt, its 2 pt fall on whole px: 324-329.
    final bar = _Bar()..duration = 3600;
    await bar.mount(tester, marks: _marks([const BarMark(1799.5, 1800.5, _green)]));
    final shot = await bar.shoot(tester);
    expect(SponsorTheme.rangeMinWidth * 3, 6);
    for (var y = 33; y <= 38; y++) {
      expect(shot.row(y, _green), [(324, 329)], reason: 'row $y');
      expect(shot.pixel(323, y), _near(_track));
      expect(shot.pixel(330, y), _near(_track));
    }
  });

  testWidgets('a segment just under rangeMinWidth grows evenly both ways; one over it keeps its seconds', (
    tester,
  ) async {
    final bar = _Bar();
    await bar.mount(
      tester,
      marks: _marks([const BarMark(50.4, 50.6, _green), const BarMark(70, 71.5, SponsorTheme.intro)]),
    );
    final shot = await bar.shoot(tester);
    // 109.8 to 110.2 pt grows to 109-111.
    expect(shot.row(35, _green), [(327, 332)]);
    // 149 to 152 pt, already 3 pt.
    expect(shot.row(35, SponsorTheme.intro), [(447, 455)]);
  });

  testWidgets("竖屏's short mark at the bar's start stays inside the capsule's round end", (tester) async {
    final bar = _Bar()
      ..style = SeekBarStyle.dot
      ..position = 50;
    // Centred on 0.11 pt, so its 2 pt run from -0.89 to 1.11 pt and are cut at the bar's start.
    await bar.mount(tester, marks: _marks([const BarMark(0, 0.1, _green)]));
    final shot = await bar.shoot(tester);
    expect(shot.pixel(0, 33), isNot(_green));
    expect(shot.pixel(0, 38), isNot(_green));
    expect(shot.pixel(2, 35), _green);
    expect(shot.pixel(2, 36), _green);
    final played = Color.alphaBlend(BiliColors.verticalPlayed, Color.alphaBlend(BiliColors.verticalTrack, _black));
    expect(shot.pixel(4, 35), _near(played));
  });

  testWidgets("the TV is drawn over a short segment's mark", (tester) async {
    final bar = _Bar()..position = 50.5;
    await bar.mount(tester, marks: _marks([const BarMark(50.4, 50.6, _green)]));
    expect(
      bar.painter(tester),
      paints
        ..rrect()
        ..rrect()
        ..rrect(color: BiliColors.videoPink)
        ..rect(color: _green),
    );
    expect((await bar.shoot(tester)).count(_green), 0, reason: 'the TV, centred on 110 pt, covers all of it');
  });

  testWidgets('marks cover the played and buffered parts', (tester) async {
    final bar = _Bar()
      ..position = 80
      ..buffered = 95;
    await bar.mount(
      tester,
      marks: _marks([const BarMark(30, 50, _green), const BarMark(85, 88, SponsorTheme.selfpromo)]),
    );
    final shot = await bar.shoot(tester);
    expect(shot.row(35, _green), [(207, 326)]);
    expect(shot.pixel(200, 35), BiliColors.videoPink);
    expect(shot.pixel(400, 35), BiliColors.videoPink);
    // 179 to 185 pt, in the buffered stretch from 169 pt.
    expect(shot.row(35, SponsorTheme.selfpromo), [(537, 554)]);
    expect(shot.pixel(580, 35), _near(Color.alphaBlend(BiliColors.chromeBuffered, _track)));
  });

  testWidgets("the TV is drawn over a mark, the mark showing either side of it", (tester) async {
    final bar = _Bar()..position = 40;
    await bar.mount(tester, marks: _marks([const BarMark(30, 50, _green)]));
    final shot = await bar.shoot(tester);
    // The TV's centre is 89 pt; its screen spans 12.5 pt.
    for (var y = 33; y <= 38; y++) {
      for (var x = (89 - 5) * 3; x <= (89 + 5) * 3; x++) {
        expect(shot.pixel(x, y), isNot(_green), reason: '($x, $y)');
      }
      expect(shot.pixel(77 * 3, y), _green);
      expect(shot.pixel(101 * 3, y), _green);
    }
  });

  testWidgets("a chapter's dot is drawn over a mark", (tester) async {
    final bar = _Bar();
    const chapters = [Chapter(from: 0, to: 40, title: '一'), Chapter(from: 40, to: 100, title: '二')];
    await bar.mount(tester, marks: _marks([const BarMark(30, 50, _green)]), chapters: chapters);
    expect(
      bar.painter(tester),
      paints
        ..rrect()
        ..rrect()
        ..rrect(color: BiliColors.videoPink)
        ..rect(color: _green)
        ..circle(color: ChapterDotTheme.color),
    );
    // The phone's dot sits at 40% of the whole bar, 87.2 pt.
    final shot = await bar.shoot(tester);
    expect(shot.pixel(261, 35), ChapterDotTheme.color);
    expect(shot.pixel(240, 35), _green);
  });

  testWidgets("the iPad's tick is drawn over a mark", (tester) async {
    final bar = _Bar()..pad = true;
    const chapters = [Chapter(from: 0, to: 40, title: '一'), Chapter(from: 40, to: 100, title: '二')];
    await bar.mount(tester, marks: _marks([const BarMark(30, 50, _green)]), chapters: chapters);
    expect(
      bar.painter(tester),
      paints
        ..rect(color: _green)
        ..rect(color: BiliColors.chromeTick),
    );
    // The tick is the bar's square at 89 pt.
    final shot = await bar.shoot(tester);
    expect(shot.pixel(266, 35), _near(Color.alphaBlend(BiliColors.chromeTick, _green)));
    expect(shot.pixel(240, 35), _green);
  });

  for (final style in SeekBarStyle.values) {
    testWidgets('a mark grows with the held bar: $style', (tester) async {
      final bar = _Bar()..style = style;
      await bar.mount(tester, marks: _marks([const BarMark(60, 90, _green)]));
      // 160 pt, inside the mark in either mapping, away from the thumb.
      expect((await bar.shoot(tester)).column(480, _green), [(33, 38)]);

      final thumb = style == SeekBarStyle.tv ? 9.0 : 0.0;
      final finger = await tester.startGesture(Offset(thumb + 1, 12));
      await finger.moveBy(const Offset(20, 0));
      await tester.pump();
      await finger.moveBy(const Offset(4, 0));
      await tester.pumpAndSettle();
      final held = await bar.shoot(tester);
      expect(held.column(480, _green), style == SeekBarStyle.tv ? [(30, 41)] : [(21, 38)]);
      expect(held.row(style == SeekBarStyle.tv ? 30 : 21, _green).single.$2, greaterThan(500));
      await finger.up();
      await tester.pumpAndSettle();
    });
  }

  testWidgets("竖屏's mark at the bar's start keeps the capsule's round end", (tester) async {
    // The dot away from the start.
    final bar = _Bar()
      ..style = SeekBarStyle.dot
      ..position = 50;
    await bar.mount(tester, marks: _marks([const BarMark(0, 10, _green)]));
    final shot = await bar.shoot(tester);
    expect(shot.pixel(0, 33), isNot(_green));
    expect(shot.pixel(9, 33), _green);
    expect(shot.pixel(9, 38), _green);
  });

  testWidgets("a mark running past the part's end stops at the thumb's last centre", (tester) async {
    final bar = _Bar();
    await bar.mount(tester, marks: _marks([const BarMark(90, 130, _green)]));
    final shot = await bar.shoot(tester);
    // 189 to 209 pt.
    expect(shot.row(35, _green), [(567, 626)]);
    expect(shot.pixel(628, 35), _near(_track));
  });

  group('nothing is drawn', () {
    Future<void> expectNone(WidgetTester tester, _Bar bar, ValueListenable<List<BarMark>>? marks) async {
      await bar.mount(tester, marks: marks);
      expect(bar.painter(tester), paintsExactlyCountTimes(#drawRect, 0));
      expect((await bar.shoot(tester)).count(_green), 0);
    }

    testWidgets('without marks', (tester) => expectNone(tester, _Bar(), null));

    testWidgets('with none', (tester) => expectNone(tester, _Bar(), _marks(const [])));

    testWidgets('before the duration is known', (tester) async {
      await expectNone(tester, _Bar()..duration = 0, _marks([const BarMark(30, 50, _green)]));
    });

    testWidgets("for marks wholly past the part's end, or a NaN", (tester) async {
      await expectNone(
        tester,
        _Bar(),
        _marks([
          const BarMark(120, 130, _green),
          const BarMark(101, 101, _green),
          const BarMark(double.nan, 20, _green),
        ]),
      );
    });
  });

  testWidgets('a change of marks repaints the bar; so does a new listenable', (tester) async {
    final bar = _Bar();
    final marks = _marks(const []);
    await bar.mount(tester, marks: marks);
    expect((await bar.shoot(tester)).count(_green), 0);

    marks.value = [const BarMark(30, 50, _green)];
    await tester.pump();
    expect((await bar.shoot(tester)).row(35, _green), [(207, 326)]);

    await bar.mount(tester, marks: _marks([const BarMark(60, 70, SponsorTheme.intro)]));
    final swapped = await bar.shoot(tester);
    expect(swapped.count(_green), 0);
    expect(swapped.row(35, SponsorTheme.intro), [(387, 446)]);
  });

  testWidgets("the hidden controls' line draws no marks", (tester) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 218,
            child: HiddenProgressLine(position: () => 40, duration: () => 100, repaint: ValueNotifier(0)),
          ),
        ),
      ),
    );
    final line = tester.renderObject(
      find.descendant(of: find.byType(HiddenProgressLine), matching: find.byType(CustomPaint)),
    );
    expect(line, paintsExactlyCountTimes(#drawRect, 0));
    expect(line, paints..rrect(color: BiliColors.videoPink));
  });

  testWidgets('landscape at 956×440: the marks along 04\'s bar, under the chapter dot and the TV', (tester) async {
    final session = FakePlayerSession()
      ..duration.value = 241
      ..chapters = const [Chapter(from: 0, to: 108, title: '1'), Chapter(from: 108, to: 241, title: '2.3')];
    final chrome = ChromeState();
    final panels = PanelController();
    final orientation = OrientationController()..enterLandscape();
    addTearDown(() {
      session.dispose();
      chrome.dispose();
      panels.dispose();
      orientation.dispose();
    });
    final saved = BiliFonts.family;
    addTearDown(() => BiliFonts.family = saved);
    await tester.runAsync(loadSystemFontStandIns);
    await tester.runAsync(SeekBar.precache);
    showAsPhone(tester, landscape: true);
    BiliFonts.family = BiliFonts.system;
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        builder: (context, child) => RepaintBoundary(key: _shotKey, child: child!),
        home: ColoredBox(
          color: BiliColors.videoBackground,
          child: LandscapeChrome(
            ui: PlayerUi(
              session: session,
              chrome: chrome,
              panels: panels,
              orientation: orientation,
              device: orientation.controls,
              onBack: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    session.readout.seconds.value = 140;
    session.barMarks.value = const [
      BarMark(0, 6, SponsorTheme.intro),
      BarMark(40, 70, SponsorTheme.sponsor),
      BarMark(100, 115, SponsorTheme.selfpromo),
      BarMark(138, 146, SponsorTheme.interaction),
      BarMark(190, 190, SponsorTheme.poiHighlight),
      BarMark(226, 241, SponsorTheme.outro),
    ];
    await tester.pumpAndSettle();
    final shot = await _Shot.take(tester, 'seek-bar-marks-landscape');

    // 04's bar: 832 pt from 62 pt, centred on 359 pt, so second s of 241 is at 71 + 814s/241 pt.
    int x(double seconds) => ((71 + 814 * seconds / 241) * 3).round();
    for (final y in [1074, 1079]) {
      expect(shot.pixel(x(55), y), SponsorTheme.sponsor);
      expect(shot.pixel(x(107), y), SponsorTheme.selfpromo);
      expect(shot.pixel(x(190), y), SponsorTheme.poiHighlight);
      expect(shot.pixel(x(233), y), SponsorTheme.outro);
    }
    expect(shot.pixel(x(55), 1073), isNot(SponsorTheme.sponsor));
    expect(shot.pixel(x(55), 1080), isNot(SponsorTheme.sponsor));
    expect(shot.pixel(x(120), 1077), BiliColors.videoPink);
    // The chapter's dot over 自我推广 at 108 s, along the whole bar.
    expect(shot.pixel(((62 + 832 * 108 / 241) * 3).floor(), 1076), ChapterDotTheme.color);
    // The TV over 三连提醒 at the playhead.
    expect(shot.pixel(x(140), 1076), isNot(SponsorTheme.interaction));
    // 片尾 stops at the thumb's last centre, 885 pt.
    expect(shot.pixel(885 * 3 - 1, 1077), SponsorTheme.outro);
    expect(shot.pixel(885 * 3 + 1, 1077), isNot(SponsorTheme.outro));
  });
}

final _track = Color.alphaBlend(BiliColors.chromeTrack, _black);

ValueNotifier<List<BarMark>> _marks(List<BarMark> marks) => ValueNotifier(marks);

/// Within 2 of [color] in every channel, for colours blended on the GPU.
Matcher _near(Color color) => predicate<Color>((c) {
  int at(double channel) => (channel * 255).round();
  return (at(c.r) - at(color.r)).abs() <= 2 && (at(c.g) - at(color.g)).abs() <= 2 && (at(c.b) - at(color.b)).abs() <= 2;
}, 'within 2 of $color');

final class _Bar {
  double position = 0;
  double duration = 100;
  double buffered = 0;
  SeekBarStyle style = SeekBarStyle.tv;
  bool pad = false;
  final repaint = ValueNotifier(0);

  Future<void> mount(
    WidgetTester tester, {
    required ValueListenable<List<BarMark>>? marks,
    List<Chapter> chapters = const [],
  }) async {
    await tester.runAsync(SeekBar.precache);
    await tester.pumpWidget(
      MediaQuery(
        data: MediaQueryData(size: pad ? const Size(1194, 834) : const Size(440, 956)),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(
              key: _shotKey,
              child: ColoredBox(
                color: _black,
                child: SizedBox(
                  width: 218,
                  child: SeekBar(
                    position: () => position,
                    duration: () => duration,
                    buffered: () => buffered,
                    repaint: repaint,
                    chapters: chapters,
                    marks: marks,
                    style: style,
                    onScrub: (seconds) {
                      position = seconds;
                      repaint.value++;
                    },
                    onCommit: (_) {},
                    onCancel: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  RenderObject painter(WidgetTester tester) =>
      tester.renderObject(find.descendant(of: find.byType(SeekBar), matching: find.byType(CustomPaint)).first);

  Future<_Shot> shoot(WidgetTester tester) => _Shot.take(tester, null);
}

/// A 3× shot's pixels. With BILIFAST_SHOTS naming a folder outside the repo, a named shot is saved there.
final class _Shot {
  _Shot(this._rgba, this._width, this._height);

  final ByteData _rgba;
  final int _width;
  final int _height;

  static Future<_Shot> take(WidgetTester tester, String? name) async {
    final render = tester.renderObject<RenderRepaintBoundary>(find.byKey(_shotKey));
    final shot = await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 3);
      final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final shots = Platform.environment['BILIFAST_SHOTS'];
      if (name != null && shots != null) {
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$shots/$name.png')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(png!.buffer.asUint8List());
      }
      final shot = _Shot(rgba!, image.width, image.height);
      image.dispose();
      return shot;
    });
    return shot!;
  }

  Color pixel(int x, int y) {
    final i = (y * _width + x) * 4;
    return Color.fromARGB(255, _rgba.getUint8(i), _rgba.getUint8(i + 1), _rgba.getUint8(i + 2));
  }

  /// The stretches of row [y] exactly [color], ends inclusive.
  List<(int, int)> row(int y, Color color) => _stretches(_width, (x) => pixel(x, y) == color);

  /// The stretches of column [x] exactly [color], ends inclusive.
  List<(int, int)> column(int x, Color color) => _stretches(_height, (y) => pixel(x, y) == color);

  int count(Color color) {
    var n = 0;
    for (var y = 0; y < _height; y++) {
      for (var x = 0; x < _width; x++) {
        if (pixel(x, y) == color) n++;
      }
    }
    return n;
  }

  static List<(int, int)> _stretches(int length, bool Function(int) lit) {
    final out = <(int, int)>[];
    int? start;
    for (var i = 0; i < length; i++) {
      if (lit(i)) {
        start ??= i;
      } else if (start != null) {
        out.add((start, i - 1));
        start = null;
      }
    }
    if (start != null) out.add((start, length - 1));
    return out;
  }
}

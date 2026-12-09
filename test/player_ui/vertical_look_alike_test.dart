import 'dart:io';

import 'package:bili_core/api.dart' show UploaderCard, VideoDetail;
import 'package:bili_core/danmaku.dart';
import 'package:bilifast/danmaku/danmaku_layer.dart';
import 'package:bilifast/danmaku/danmaku_settings_store.dart';
import 'package:bilifast/device/orientation.dart';
import 'package:bilifast/player/bili_player.dart' show PlayerStatus, StatusChanged;
import 'package:bilifast/player/playback_clock.dart';
import 'package:bilifast/player_ui/seek_bar.dart';
import 'package:bilifast/player_ui/vertical_chrome.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/player_session.dart' show Episode;
import 'package:bilifast/video/video_player_area.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_video_actions.dart';
import '../support/look_alike.dart';
import '../support/stand_in_fonts.dart';
import '../video/mixed_lines.dart' show appTheme;
import 'vertical_chrome_test.dart' show Rig;
import 'vertical_clean_test.dart' show storyRig;

/// 竖屏 paused as an iPhone 17 Pro Max draws it, against 118 (00:05 / 01:02, 合集 · 第18集) and 16 (a 3:4 video), at 3×. With
/// BILIFAST_SHOTS naming a folder outside the repo, the shots are saved there for tools/screen_diff.py.
void main() {
  // 118's video: 16:9 across the width, centred at the 竖屏 line.
  const videoTop = 956 * BiliMetrics.verticalVideoCentre - 440 / BiliMetrics.videoAspect / 2;
  const videoBottom = 956 * BiliMetrics.verticalVideoCentre + 440 / BiliMetrics.videoAspect / 2;
  // Under the top row, as VideoPlayerArea lays 竖屏's danmaku out.
  const danmakuTop = 62 - BiliMetrics.verticalTopLift + BiliMetrics.chromeButton + BiliMetrics.verticalDanmakuDrop;

  Rig rig118() => Rig()
    ..session.title = '“没错，你触发保底了”'
    ..session.duration.value = 62
    ..session.detail = VideoDetail.fromJson({
      'bvid': 'BV18',
      'title': '“没错，你触发保底了”',
      'owner': {'mid': 1, 'name': '小小小小小小小流萤', 'face': ''},
      'stat': {'view': 34000, 'reply': 108, 'like': 5064, 'coin': 813, 'favorite': 1946, 'share': 122},
      'ugc_season': {'id': 1, 'title': '合集', 'sections': <Object>[]},
    })
    ..session.episodesAreParts = false
    ..session.episodes = [for (var i = 1; i <= 20; i++) Episode(bvid: 'BV$i', cid: i, title: '第$i集', current: i == 18)]
    ..details = FakePageDetails(
      actions: FakeVideoActions(likeCount: 5064, coinCount: 813, favCount: 1946, shareCount: 122),
      uploader: const UploaderCard(
        mid: 1,
        name: '小小小小小小小流萤',
        face: '',
        fans: 30000,
        videos: 10,
        isVip: false,
        following: false,
      ),
      online: '1',
    );

  DisplayDanmaku danmaku(String text, int ms, int color) => DisplayDanmaku(
    elem: DanmakuElem(progressMs: ms, content: text, color: color),
    text: text,
    isOwn: false,
  );

  testWidgets('118: the ▶, the time, the TV on the bar, the 合集 line and the danmaku where 118 has them', (
    tester,
  ) async {
    final saved = BiliFonts.family;
    addTearDown(() => BiliFonts.family = saved);
    await tester.runAsync(loadSystemFontStandIns);
    await tester.runAsync(SeekBar.precache);
    showAsPhone(tester);
    BiliFonts.family = BiliFonts.system;

    final rig = rig118();
    addTearDown(() {
      rig.chrome.dispose();
      rig.panels.dispose();
      rig.orientation.dispose();
      rig.session.dispose();
      rig.details?.dispose();
    });
    final clock = PlaybackClock()..jump(10);
    final store = DanmakuSettingsStore.memory();
    // Placed so they fly where 118 caught them: 今夕是何年 at 47 pt, the other three at 191 pt.
    final timeline = DanmakuTimeline()
      ..add([
        danmaku('今夕是何年', 4680, 0xFFFFFF),
        danmaku('快带上耳机', 6630, 0xE33C3C),
        danmaku('快带上耳机', 6630, 0xE33C3C),
        danmaku('首页通知书', 6630, 0xD9A7C7),
      ]);
    rig.session.clock.jump(5.4);
    rig.session.readout.refresh();
    rig.session.player.emit(const StatusChanged(PlayerStatus.paused));

    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        builder: (context, child) => RepaintBoundary(key: const ValueKey('screen'), child: child!),
        home: Stack(
          fit: StackFit.expand,
          children: [
            const ColoredBox(color: BiliColors.videoBackground),
            // A flat stand-in for the picture, so the ▶'s quarter white shows as on 118's board.
            const Positioned(
              left: 0,
              right: 0,
              top: videoTop,
              height: videoBottom - videoTop,
              child: ColoredBox(color: Color(0xFF707E95)),
            ),
            Positioned(
              left: 0,
              right: 0,
              top: danmakuTop,
              bottom: 956 - videoBottom,
              child: DanmakuLayer(
                clock: clock,
                timeline: timeline,
                settings: store,
                presentation: Presentation.vertical,
              ),
            ),
            VerticalChrome(ui: rig.ui),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(VerticalChrome));
    await tester.runAsync(() => precacheImage(const AssetImage(VerticalActionTheme.pausedPlayAsset), context));
    await tester.pumpAndSettle();

    final shots = Platform.environment['BILIFAST_SHOTS'];
    if (shots != null) await saveShot(tester, find.byKey(const ValueKey('screen')), '$shots/vertical-118.png');

    // 118: the ▶'s body spans 557.5-761.5 px, its file's top at 1192 px (397.3 pt).
    final glyph = tester.getRect(
      find.descendant(of: find.byKey(const ValueKey('vertical-paused-play')), matching: find.byType(Image)),
    );
    expect(glyph.left * 3 + 18, closeTo(557.5, 1.5));
    expect(glyph.top * 3, closeTo(1192, 2));

    // 118: the time's digits from 506 to 811 px, their tops at 1469 px and bottoms at 1501.
    final time = tester.getRect(find.byKey(const ValueKey('vertical-paused-time')));
    expect(time.center.dx, closeTo(220, 0.5));

    // 118's lanes: identical lines 69 px apart, the first's ink top at 311 px.
    final layer = tester.state<DanmakuLayerState>(find.byType(DanmakuLayer));
    final lanes = [for (final shown in layer.scene.visible) shown.rect.center.dy + danmakuTop]..sort();
    expect(lanes.toSet(), hasLength(3));
    expect(lanes.last - lanes.first, closeTo(2 * BiliMetrics.danmakuLaneVertical, 0.01));
    expect(lanes.first * 3, closeTo(331.5, 3), reason: '118: the first lane centred about 331.5 px down');

    // 118 has a search row: its room keeps the avatar's ring at 2265-2372 px.
    final avatar = tester.getRect(find.byKey(const ValueKey('vertical-avatar')));
    expect(avatar.top * 3, closeTo(2265, 1.5));
    expect(avatar.bottom * 3, closeTo(2373, 1.5));
  });

  testWidgets('16: a 3:4 video paused sits on the uploader row, with the ▶ and the time where 118 has them', (
    tester,
  ) async {
    final saved = BiliFonts.family;
    addTearDown(() => BiliFonts.family = saved);
    await tester.runAsync(loadSystemFontStandIns);
    await tester.runAsync(SeekBar.precache);
    showAsPhone(tester);
    BiliFonts.family = BiliFonts.system;

    final rig = Rig()
      ..session.title = '被低估的织光季斗篷｜染色真的超美❗'
      ..session.duration.value = 31
      ..session.isVertical = true
      ..session.videoShape = (width: 1080, height: 1440)
      ..session.detail = VideoDetail.fromJson({
        'bvid': 'BV16',
        'title': '被低估的织光季斗篷｜染色真的超美❗',
        'owner': {'mid': 1, 'name': 'sky白城理纱', 'face': ''},
        'stat': {'view': 100000, 'reply': 321, 'like': 3748, 'coin': 33, 'favorite': 1281, 'share': 493},
      })
      ..details = FakePageDetails(
        actions: FakeVideoActions(likeCount: 3748, coinCount: 33, favCount: 1281, shareCount: 493),
        uploader: const UploaderCard(
          mid: 1,
          name: 'sky白城理纱',
          face: '',
          fans: 7315,
          videos: 10,
          isVip: false,
          following: false,
        ),
        online: '1',
      );
    addTearDown(() {
      rig.chrome.dispose();
      rig.panels.dispose();
      rig.orientation.dispose();
      rig.session.dispose();
      rig.details?.dispose();
    });
    rig.session.clock.jump(1.2);
    rig.session.readout.refresh();
    rig.session.player.emit(const StatusChanged(PlayerStatus.paused));

    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        builder: (context, child) => RepaintBoundary(key: const ValueKey('screen'), child: child!),
        home: VideoPlayerArea(
          presentation: Presentation.vertical,
          onBack: () {},
          ui: rig.ui,
          // The native view letterboxes the picture into its band; a flat stand-in for the picture.
          video: const Center(
            child: AspectRatio(
              aspectRatio: 3 / 4,
              child: ColoredBox(key: ValueKey('picture'), color: Color(0xFF9C8F84)),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(VerticalChrome));
    await tester.runAsync(() async {
      await precacheImage(const AssetImage(VerticalActionTheme.pausedPlayAsset), context);
      await precacheImage(const AssetImage(VerticalActionTheme.screenModeAsset), context);
    });
    await tester.pumpAndSettle();

    final shots = Platform.environment['BILIFAST_SHOTS'];
    if (shots != null) await saveShot(tester, find.byKey(const ValueKey('screen')), '$shots/vertical-16.png');

    // 16: the picture spans 509-2269 px; the avatar's ring starts at 2265 px, just over its bottom.
    final picture = tester.getRect(find.byKey(const ValueKey('picture')));
    expect(picture.top * 3, closeTo(509, 1));
    expect(picture.bottom * 3, closeTo(2269, 1));
    expect(tester.getTopLeft(find.byKey(const ValueKey('vertical-avatar'))).dy * 3, closeTo(2265, 1.5));
    // The ▶ and the time where 118 has them for its 16:9 video.
    final glyph = tester.getRect(
      find.descendant(of: find.byKey(const ValueKey('vertical-paused-play')), matching: find.byType(Image)),
    );
    expect(glyph.top * 3, closeTo(1192, 2));
    expect(find.text('00:01 / 00:31'), findsOneWidget);
  });

  group('清屏 and the last bottom button (180, 184, 185, 186)', () {
    /// Mounts [rig]'s chrome as the phone draws it, over black with a flat stand-in for the picture from [pictureTop]
    /// to [pictureBottom] pt, and saves the shot as [name] under BILIFAST_SHOTS.
    Future<void> shoot(WidgetTester tester, Rig rig, String name, double pictureTop, double pictureBottom) async {
      addTearDown(() {
        rig.chrome.dispose();
        rig.panels.dispose();
        rig.orientation.dispose();
        rig.session.dispose();
        rig.details?.dispose();
        rig.clean?.dispose();
        rig.storyDrag?.dispose();
        rig.speedLock?.dispose();
        rig.story?.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          builder: (context, child) => RepaintBoundary(key: const ValueKey('screen'), child: child!),
          home: Stack(
            fit: StackFit.expand,
            children: [
              const ColoredBox(color: BiliColors.videoBackground),
              Positioned(
                left: 0,
                right: 0,
                top: pictureTop,
                height: pictureBottom - pictureTop,
                child: const ColoredBox(color: Color(0xFF6B6658)),
              ),
              VerticalChrome(ui: rig.ui),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(VerticalChrome));
      await tester.runAsync(() async {
        for (final asset in [VerticalActionTheme.screenModeAsset, VerticalCleanTheme.screenModeCleanAsset]) {
          await precacheImage(AssetImage(asset), context);
        }
      });
      await tester.pumpAndSettle();
      final shots = Platform.environment['BILIFAST_SHOTS'];
      if (shots != null) await saveShot(tester, find.byKey(const ValueKey('screen')), '$shots/$name.png');
    }

    Future<void> asPhone(WidgetTester tester) async {
      final saved = BiliFonts.family;
      addTearDown(() => BiliFonts.family = saved);
      await tester.runAsync(loadSystemFontStandIns);
      await tester.runAsync(SeekBar.precache);
      showAsPhone(tester);
      BiliFonts.family = BiliFonts.system;
    }

    Rig at(Rig rig, {required String online, required double position, required double duration}) {
      rig.details!.online.value = online;
      rig.session.duration.value = duration;
      rig.session.clock.jump(position);
      rig.session.readout.refresh();
      return rig;
    }

    testWidgets('180: paused in 清屏, ▶ 00:07 / 01:18 over the bar, 34人正在看 dimmed at the left', (tester) async {
      await asPhone(tester);
      final rig = at(storyRig()..clean!.value = true, online: '34', position: 7.3, duration: 78);
      rig.session.player.emit(const StatusChanged(PlayerStatus.paused));
      await shoot(tester, rig, 'vertical-180', 700 / 3, 1966 / 3);

      // 180: the ▶'s ink 49-104 × 2496-2557 px; 00:07 from 131 px, centred on the ▶'s line.
      final glyph = tester.getRect(
        find.descendant(of: find.byKey(const ValueKey('vertical-clean-play')), matching: find.byType(CustomPaint)).last,
      );
      expect(glyph.left * 3, closeTo(49, 1.5));
      expect(glyph.top * 3, closeTo(2496, 1.5));
      expect(glyph.bottom * 3, closeTo(2557, 1.5));
      expect(find.text('00:07 / 01:18', findRichText: true), findsOneWidget);
      expect(tester.getCenter(find.byKey(const ValueKey('vertical-clean-time'))).dy * 3, closeTo(2526.5, 3));
      // 180: the clean glyph's ink 1205-1272 × 2673-2734 px.
      expect(tester.getRect(find.byKey(const ValueKey('vertical-screen-mode'))).left * 3, closeTo(1203, 3));
      expect(find.byKey(const ValueKey('vertical-paused-play')), findsNothing);
    });

    testWidgets('186: playing in 清屏, ❚❚ 00:01 / 01:21', (tester) async {
      await asPhone(tester);
      final rig = at(storyRig()..clean!.value = true, online: '27', position: 1.4, duration: 81);
      rig.session.player.emit(const StatusChanged(PlayerStatus.playing));
      await shoot(tester, rig, 'vertical-186', 62, 870);
      expect(find.text('00:01 / 01:21', findRichText: true), findsOneWidget);
      expect(find.bySemanticsLabel('暂停'), findsOneWidget);
    });

    testWidgets("185 at 9.0 s: an upright video's bottom row ends in the phone and half screen", (tester) async {
      await asPhone(tester);
      final rig = at(storyRig(), online: '1', position: 9, duration: 300);
      rig.session.player.emit(const StatusChanged(PlayerStatus.playing));
      await shoot(tester, rig, 'vertical-185', 62, 870);
      expect(find.byKey(const ValueKey('vertical-screen-mode')), findsOneWidget);
    });

    testWidgets("184: a wide video's bottom row ends in 横屏全屏's corners", (tester) async {
      await asPhone(tester);
      final rig = at(storyRig(upright: false), online: '1', position: 20, duration: 266)
        ..session.videoShape = (width: 1920, height: 1080);
      rig.session.player.emit(const StatusChanged(PlayerStatus.playing));
      await shoot(tester, rig, 'vertical-184', 818 / 3, 1559 / 3);
      expect(find.byKey(const ValueKey('vertical-screen-mode')), findsNothing);
    });
  });
}

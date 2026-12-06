import 'dart:async';
import 'dart:io';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/settings/playback/autoplay_settings_page.dart';
import 'package:bilifast/settings/playback/danmaku_subtitle_settings_page.dart';
import 'package:bilifast/settings/playback/home_feed_settings_page.dart';
import 'package:bilifast/settings/playback/other_settings_page.dart';
import 'package:bilifast/settings/playback/playback_settings_page.dart';
import 'package:bilifast/settings/playback/quality_settings_page.dart';
import 'package:bilifast/settings/settings_page.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'settings_fakes.dart';

void main() {
  late SettingsWorld world;
  late PlayerPrefs prefs;

  setUp(() => prefs = PlayerPrefs.memory());

  Future<void> show(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(440, 956) * 3
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    world = await SettingsWorld.create();
    addTearDown(world.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => AppScope(services: world.services, child: child!),
        home: SettingsPage(prefs: prefs, version: '1.3.0 (9)'),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder row(String key) => find.byKey(ValueKey(key));
  Finder checkOf(String key) => find.descendant(of: row(key), matching: find.byKey(const ValueKey('settings-check')));
  final toast = find.text('暂未开放');

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.ensureVisible(row(key));
    await tester.pumpAndSettle();
    await tester.tap(row(key));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> back(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('settings-back')).last);
    await tester.pumpAndSettle();
  }

  /// Lets a toast run out, so no timer is left when the test ends.
  Future<void> runOut(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  }

  Future<void> expectToast(WidgetTester tester) async {
    expect(toast, findsOneWidget);
    await runOut(tester);
  }

  void expectValue(String key, String value) =>
      expect(find.descendant(of: row(key), matching: find.text(value)), findsOneWidget);

  testWidgets('设置 has 首页推荐设置 and 播放设置 in their own section', (tester) async {
    await show(tester);
    expectValue('settings-home-feed', '双列/Wi-Fi/免流/移动网络下自动播放');
    final feed = tester.getRect(row('settings-home-feed'));
    final playback = tester.getRect(row('settings-playback'));
    final btr = tester.getRect(row('settings-btr'));
    expect(playback.top, closeTo(feed.bottom + 1 / 3, 0.01));
    expect(btr.top, greaterThan(playback.bottom + 10));
    expect(tester.takeException(), isNull);
  });

  group('首页推荐设置', () {
    Future<void> open(WidgetTester tester) async {
      await show(tester);
      await tap(tester, 'settings-home-feed');
      await tester.pumpAndSettle();
      expect(find.byType(HomeFeedSettingsPage), findsOneWidget);
    }

    testWidgets('首页自动播放 saves each choice, moves the ✓, and 设置 shows it on return', (tester) async {
      await open(tester);
      expect(checkOf('home-feed-autoplay-always'), findsOneWidget);
      for (final choice in [AutoplayChoice.wifiOnly, AutoplayChoice.off, AutoplayChoice.always]) {
        await tap(tester, 'home-feed-autoplay-${choice.name}');
        expect(prefs.homeAutoplay, choice);
        for (final other in AutoplayChoice.values) {
          expect(checkOf('home-feed-autoplay-${other.name}'), other == choice ? findsOneWidget : findsNothing);
        }
      }
      await tap(tester, 'home-feed-autoplay-wifiOnly');
      await back(tester);
      expectValue('settings-home-feed', '双列/仅Wi-Fi下自动播放');
    });

    testWidgets('大卡默认声音 starts muted and saves both choices', (tester) async {
      await open(tester);
      expect(checkOf('home-feed-sound-muted'), findsOneWidget);
      await tap(tester, 'home-feed-sound-on');
      expect(prefs.bigCardSound, isTrue);
      expect(checkOf('home-feed-sound-on'), findsOneWidget);
      expect(checkOf('home-feed-sound-muted'), findsNothing);
      await tap(tester, 'home-feed-sound-muted');
      expect(prefs.bigCardSound, isFalse);
      expect(checkOf('home-feed-sound-muted'), findsOneWidget);
    });

    testWidgets('每次刷新数量 starts at 约7条, moves the ✓ and saves each choice', (tester) async {
      await open(tester);
      final sections = [
        tester.getRect(find.text('大卡默认声音（重启后生效）')).top,
        tester.getRect(find.text('每次刷新数量')).top,
        tester.getRect(find.text('首页推荐自动刷新')).top,
      ];
      expect(sections, orderedEquals([...sections]..sort()), reason: 'between 大卡默认声音 and 首页推荐自动刷新');
      for (final size in FeedRefreshSize.values) {
        expect(
          find.descendant(of: row('home-feed-refresh-size-${size.name}'), matching: find.text(size.label)),
          findsOneWidget,
        );
      }
      expect(checkOf('home-feed-refresh-size-one'), findsOneWidget);
      for (final size in [FeedRefreshSize.three, FeedRefreshSize.two, FeedRefreshSize.one, FeedRefreshSize.three]) {
        await tap(tester, 'home-feed-refresh-size-${size.name}');
        expect(prefs.feedRefreshSize, size);
        for (final other in FeedRefreshSize.values) {
          expect(checkOf('home-feed-refresh-size-${other.name}'), other == size ? findsOneWidget : findsNothing);
        }
      }
      expect(toast, findsNothing);
      expect(prefs.toJson()['feedRefreshSize'], 'three', reason: 'what the file keeps');
    });

    testWidgets('自动模式 and 关闭 are what 首页 does; 竖屏模式, 开启 and 首页单双列切换 toast and change nothing', (tester) async {
      await open(tester);
      expect(checkOf('home-feed-mode-auto'), findsOneWidget);
      expect(checkOf('home-feed-refresh-off'), findsOneWidget);
      for (final key in ['home-feed-mode-vertical', 'home-feed-refresh-on', 'home-feed-columns']) {
        await tap(tester, key);
        await expectToast(tester);
      }
      expect(checkOf('home-feed-mode-auto'), findsOneWidget);
      expect(checkOf('home-feed-mode-vertical'), findsNothing);
      expect(checkOf('home-feed-refresh-off'), findsOneWidget);
      expect(checkOf('home-feed-refresh-on'), findsNothing);
      expect(find.byType(HomeFeedSettingsPage), findsOneWidget);
      for (final key in ['home-feed-mode-auto', 'home-feed-refresh-off']) {
        await tap(tester, key);
        expect(toast, findsNothing);
      }
    });
  });

  group('播放设置', () {
    Future<void> open(WidgetTester tester) async {
      await show(tester);
      await tap(tester, 'settings-playback');
      await tester.pumpAndSettle();
      expect(find.byType(PlaybackSettingsPage), findsOneWidget);
    }

    testWidgets('every row opens its page, and back returns to 播放设置', (tester) async {
      await open(tester);
      for (final (key, page) in [
        ('playback-autoplay', AutoplaySettingsPage),
        ('playback-vertical', VerticalModeSettingsPage),
        ('playback-pip', PipSettingsPage),
        ('playback-danmaku', DanmakuSubtitleSettingsPage),
        ('playback-quality', QualitySettingsPage),
        ('playback-other', OtherSettingsPage),
      ]) {
        await tap(tester, key);
        await tester.pumpAndSettle();
        expect(find.byType(page), findsOneWidget);
        await back(tester);
        expect(find.byType(page), findsNothing);
        expect(find.byType(PlaybackSettingsPage), findsOneWidget);
      }
      expect(toast, findsNothing);
    });

    testWidgets('自动播放设置\'s switches save both ways', (tester) async {
      await open(tester);
      await tap(tester, 'playback-autoplay');
      await tester.pumpAndSettle();
      final switches = <String, bool Function()>{
        'autoplay-cellular': () => prefs.cellularAutoplay,
        'autoplay-detail': () => prefs.detailAutoplay,
        'autoplay-detail-full-screen': () => prefs.detailFullScreen,
      };
      expect([for (final read in switches.values) read()], [true, true, false]);
      for (final MapEntry(key: key, value: read) in switches.entries) {
        final before = read();
        await tap(tester, key);
        expect(read(), !before, reason: key);
        await tap(tester, key);
        expect(read(), before, reason: key);
      }
    });

    testWidgets('自动播放设置\'s 动态 row opens 178, whose picks save and show on return', (tester) async {
      await open(tester);
      await tap(tester, 'playback-autoplay');
      await tester.pumpAndSettle();
      expectValue('autoplay-list', '开启自动播放');
      await tap(tester, 'autoplay-list');
      await tester.pumpAndSettle();
      expect(find.text('动态视频是否自动播放'), findsOneWidget);
      expect(find.text('选择后，将影响所有列表场景下的视频播放'), findsOneWidget);
      expect(checkOf('list-autoplay-always'), findsOneWidget);
      await tap(tester, 'list-autoplay-off');
      expect(prefs.listAutoplay, AutoplayChoice.off);
      await tap(tester, 'list-autoplay-wifiOnly');
      expect(prefs.listAutoplay, AutoplayChoice.wifiOnly);
      expect(checkOf('list-autoplay-wifiOnly'), findsOneWidget);
      expect(checkOf('list-autoplay-always'), findsNothing);
      await back(tester);
      expectValue('autoplay-list', '仅WiFi/免流下自动播放');
      expect(prefs.homeAutoplay, AutoplayChoice.always);
    });

    testWidgets('自动播放设置\'s 首页自动播放 opens 179, whose picks save and show back in 自动播放设置 and 设置', (tester) async {
      await open(tester);
      await tap(tester, 'playback-autoplay');
      await tester.pumpAndSettle();
      expectValue('autoplay-home', 'Wi-Fi/免流/移动网络下自动播放');
      await tap(tester, 'autoplay-home');
      await tester.pumpAndSettle();
      expect(find.byType(AutoplayChoicePage), findsOneWidget);
      await tap(tester, 'home-autoplay-off');
      expect(prefs.homeAutoplay, AutoplayChoice.off);
      expect(checkOf('home-autoplay-off'), findsOneWidget);
      await back(tester);
      expectValue('autoplay-home', '关闭自动播放');
      expect(prefs.listAutoplay, AutoplayChoice.always);
      await back(tester);
      await back(tester);
      expectValue('settings-home-feed', '双列/关闭自动播放');
    });

    testWidgets('179 spells 仅Wi–Fi with an en dash; 172 and 设置 keep the hyphen', (tester) async {
      await open(tester);
      await tap(tester, 'playback-autoplay');
      await tester.pumpAndSettle();
      await tap(tester, 'autoplay-home');
      await tester.pumpAndSettle();
      expect(find.text('Wi-Fi/免流/移动网络下自动播放'), findsOneWidget);
      expect(find.text('仅Wi–Fi下自动播放'), findsOneWidget);
      expect(find.text('仅Wi-Fi下自动播放'), findsNothing);
      await tap(tester, 'home-autoplay-wifiOnly');
      expect(prefs.homeAutoplay, AutoplayChoice.wifiOnly);
      await back(tester);
      expectValue('autoplay-home', '仅Wi-Fi下自动播放');
      await back(tester);
      await back(tester);
      expectValue('settings-home-feed', '双列/仅Wi-Fi下自动播放');
    });

    testWidgets('竖屏模式设置\'s switch saves both ways', (tester) async {
      await open(tester);
      await tap(tester, 'playback-vertical');
      await tester.pumpAndSettle();
      expect(prefs.verticalFullScreen, isTrue);
      await tap(tester, 'vertical-full-screen');
      expect(prefs.verticalFullScreen, isFalse);
      await tap(tester, 'vertical-full-screen');
      expect(prefs.verticalFullScreen, isTrue);
    });

    bool shownOn(WidgetTester tester, String key) {
      final drawn = tester.widget<AnimatedContainer>(
        find.descendant(of: row(key), matching: find.byKey(const ValueKey('settings-switch'))),
      );
      return (drawn.decoration! as BoxDecoration).color == SettingsListTheme.switchOn;
    }

    testWidgets('小窗播放/后台听视频设置: 应用外自动小窗播放 and both 后台听视频 rows save both ways', (tester) async {
      await open(tester);
      await tap(tester, 'playback-pip');
      await tester.pumpAndSettle();
      final switches = <String, bool Function()>{
        'pip-outside': () => prefs.autoPip,
        'pip-background': () => prefs.backgroundListen,
        'pip-background-next': () => prefs.backgroundNext,
      };
      for (final MapEntry(key: key, value: read) in switches.entries) {
        expect(read(), isTrue, reason: key);
        expect(shownOn(tester, key), isTrue, reason: key);
        await tap(tester, key);
        expect(read(), isFalse, reason: key);
        expect(shownOn(tester, key), isFalse, reason: key);
        await tap(tester, key);
        expect(read(), isTrue, reason: key);
        expect(shownOn(tester, key), isTrue, reason: key);
      }
      expect(toast, findsNothing);
    });

    testWidgets('后台听视频 and its 自动连播 open showing what was saved', (tester) async {
      prefs
        ..backgroundListen = false
        ..backgroundNext = false;
      await open(tester);
      await tap(tester, 'playback-pip');
      await tester.pumpAndSettle();
      expect(shownOn(tester, 'pip-background'), isFalse);
      expect(shownOn(tester, 'pip-background-next'), isFalse);
      expect(shownOn(tester, 'pip-outside'), isTrue);
    });

    testWidgets('应用内自动小窗播放 is off, toasts and stays off', (tester) async {
      await open(tester);
      await tap(tester, 'playback-pip');
      await tester.pumpAndSettle();
      expect(shownOn(tester, 'pip-inside'), isFalse);
      await tap(tester, 'pip-inside');
      await expectToast(tester);
      expect(shownOn(tester, 'pip-inside'), isFalse);
    });

    Future<void> openPage(WidgetTester tester, String key) async {
      await tap(tester, key);
      await tester.pumpAndSettle();
    }

    List<String> logged(MemorySink logs) => [
      for (final event in logs.events.where((event) => event.msg == 'settings playback'))
        '${event.f['key']?.toJson()}=${event.f['value']?.toJson()}',
    ];

    final real = {
      'other-viewers': ('playback-other', 'showViewers', () => prefs.showViewers),
      'danmaku-remember': ('playback-danmaku', 'rememberDanmaku', () => prefs.rememberDanmaku),
      'quality-prefer-hdr': ('playback-quality', 'preferHdr', () => prefs.preferHdr),
    };

    testWidgets('同时在看人数, 记忆弹幕开关状态 and 优先播放HDR清晰度 start as their defaults, save both ways and log their names', (
      tester,
    ) async {
      final logs = MemorySink();
      Logger.shared.add(logs);
      addTearDown(() => Logger.shared.remove(logs));
      await open(tester);
      final defaults = {'other-viewers': true, 'danmaku-remember': false, 'quality-prefer-hdr': true};
      final expected = <String>[];
      for (final MapEntry(key: key, value: (page, name, read)) in real.entries) {
        final start = defaults[key]!;
        await openPage(tester, page);
        expect(read(), start, reason: key);
        expect(shownOn(tester, key), start, reason: key);
        await tap(tester, key);
        expect(read(), !start, reason: key);
        expect(shownOn(tester, key), !start, reason: key);
        await tap(tester, key);
        expect(read(), start, reason: key);
        expect(shownOn(tester, key), start, reason: key);
        await back(tester);
        expected.addAll(['$name=${!start}', '$name=$start']);
      }
      expect(logged(logs), expected);
      expect(toast, findsNothing);
    });

    /// Lets the prefs' file writes, started in the test's fake zone, finish on the real event loop.
    Future<void> settleWrites(WidgetTester tester) async {
      var done = false;
      unawaited(prefs.settle().then((_) => done = true));
      for (var turn = 0; turn < 200 && !done; turn++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(done, isTrue, reason: 'the writes finished');
    }

    testWidgets('the three are kept in player_prefs.json, and their pages open on them after a reload', (tester) async {
      final folder = Directory.systemTemp.createTempSync('playback_prefs');
      addTearDown(() => folder.deleteSync(recursive: true));
      final path = '${folder.path}${Platform.pathSeparator}player_prefs.json';
      prefs = (await tester.runAsync(() => PlayerPrefs.load(path)))!;
      await open(tester);
      for (final MapEntry(key: key, value: (page, _, _)) in real.entries) {
        await openPage(tester, page);
        await tap(tester, key);
        await back(tester);
      }
      await settleWrites(tester);

      prefs = (await tester.runAsync(() => PlayerPrefs.load(path)))!;
      expect([prefs.showViewers, prefs.rememberDanmaku, prefs.preferHdr], [false, true, false]);
      await tester.pumpWidget(const SizedBox());
      await open(tester);
      for (final MapEntry(key: key, value: (page, _, read)) in real.entries) {
        await openPage(tester, page);
        expect(shownOn(tester, key), read(), reason: key);
        await back(tester);
      }
    });

    testWidgets('其它设置: 音量均衡, its modes, 护眼模式, 色觉辅助 and 启用https播放 toast and stay as 279 draws them', (tester) async {
      await open(tester);
      await openPage(tester, 'playback-other');
      void expectDrawn() {
        expect(shownOn(tester, 'other-volume'), isTrue);
        expect(checkOf('other-volume-standard'), findsOneWidget);
        expect(checkOf('other-volume-dynamic'), findsNothing);
        for (final key in ['other-eye-care', 'other-colour-assist', 'other-https']) {
          expect(shownOn(tester, key), isFalse, reason: key);
        }
      }

      expectDrawn();
      for (final key in [
        'other-volume',
        'other-volume-standard',
        'other-volume-dynamic',
        'other-eye-care',
        'other-colour-assist',
        'other-https',
      ]) {
        await tap(tester, key);
        await expectToast(tester);
        expectDrawn();
      }
      expect(prefs.toJson(), PlayerPrefs.memory().toJson(), reason: 'nothing saved');
      expect(find.byType(OtherSettingsPage), findsOneWidget);
    });

    testWidgets('弹幕/字幕设置: 弹幕快捷选择功能 and both 字幕 rows toast and stay as 282 draws them', (tester) async {
      await open(tester);
      await openPage(tester, 'playback-danmaku');
      final drawn = {'danmaku-quick-select': true, 'subtitle-feedback': false, 'subtitle-drag': false};
      for (final MapEntry(key: key, value: on) in drawn.entries) {
        expect(shownOn(tester, key), on, reason: key);
        await tap(tester, key);
        await expectToast(tester);
        expect(shownOn(tester, key), on, reason: key);
      }
      expect(find.text('弹幕设置'), findsOneWidget);
      expect(find.text('字幕设置'), findsOneWidget);
      expect(prefs.toJson(), PlayerPrefs.memory().toJson(), reason: 'nothing saved');
    });
  });

  testWidgets('every new row presses through accessibility, as the Windows test driver does', (tester) async {
    final semantics = tester.ensureSemantics();
    await show(tester);
    tester.semantics.tap(find.semantics.byLabel(RegExp('^首页推荐设置\n')));
    await tester.pumpAndSettle();
    tester.semantics.tap(find.semantics.byLabel('仅Wi-Fi下自动播放'));
    await tester.pumpAndSettle();
    expect(prefs.homeAutoplay, AutoplayChoice.wifiOnly);
    tester.semantics.tap(find.semantics.byLabel('默认打开'));
    await tester.pumpAndSettle();
    expect(prefs.bigCardSound, isTrue);
    tester.semantics.tap(find.semantics.byLabel('约14条'));
    await tester.pumpAndSettle();
    expect(prefs.feedRefreshSize, FeedRefreshSize.two);
    tester.semantics.tap(find.semantics.byLabel('返回').last);
    await tester.pumpAndSettle();

    tester.semantics.tap(find.semantics.byLabel('播放设置'));
    await tester.pumpAndSettle();
    tester.semantics.tap(find.semantics.byLabel('自动播放设置'));
    await tester.pumpAndSettle();
    tester.semantics.tap(find.semantics.byLabel('详情页直接全屏播放\n进入视频详情页后自动全屏播放视频'));
    await tester.pumpAndSettle();
    expect(prefs.detailFullScreen, isTrue);
    tester.semantics.tap(find.semantics.byLabel(RegExp('^动态/活动页单列视频是否自动播放')));
    await tester.pumpAndSettle();
    tester.semantics.tap(find.semantics.byLabel('关闭自动播放'));
    await tester.pumpAndSettle();
    expect(prefs.listAutoplay, AutoplayChoice.off);
    tester.semantics.tap(find.semantics.byLabel('返回').last);
    await tester.pumpAndSettle();
    tester.semantics.tap(find.semantics.byLabel('返回').last);
    await tester.pumpAndSettle();

    tester.semantics.tap(find.semantics.byLabel('小窗播放/后台听视频设置'));
    await tester.pumpAndSettle();
    tester.semantics.tap(find.semantics.byLabel(RegExp('^应用外自动小窗播放')));
    await tester.pumpAndSettle();
    expect(prefs.autoPip, isFalse);
    tester.semantics.tap(find.semantics.byLabel(RegExp('^后台听视频\n')));
    await tester.pumpAndSettle();
    expect(prefs.backgroundListen, isFalse);
    tester.semantics.tap(find.semantics.byLabel(RegExp('^后台听视频时')));
    await tester.pumpAndSettle();
    expect(prefs.backgroundNext, isFalse);
    expect(toast, findsNothing);
    tester.semantics.tap(find.semantics.byLabel(RegExp('^应用内自动小窗播放')));
    await tester.pump();
    await expectToast(tester);
    semantics.dispose();
  });

  testWidgets('弹幕/字幕设置, 清晰度设置 and 其它设置 press through accessibility, every row of them', (tester) async {
    final semantics = tester.ensureSemantics();
    await show(tester);
    tester.semantics.tap(find.semantics.byLabel('播放设置'));
    await tester.pumpAndSettle();
    Future<void> press(String label) async {
      tester.semantics.tap(find.semantics.byLabel(RegExp('^$label')));
      await tester.pumpAndSettle();
    }

    Future<void> pressToast(String label) async {
      tester.semantics.tap(find.semantics.byLabel(RegExp('^$label')));
      await tester.pump();
      await expectToast(tester);
    }

    Future<void> pressBack() async {
      tester.semantics.tap(find.semantics.byLabel('返回').last);
      await tester.pumpAndSettle();
    }

    await press('弹幕/字幕设置');
    await press('记忆弹幕开关状态');
    expect(prefs.rememberDanmaku, isTrue);
    for (final label in ['弹幕快捷选择功能', '字幕反馈模式', '字幕拖拽']) {
      await pressToast(label);
    }
    await pressBack();

    await press('清晰度设置');
    await press('优先播放HDR清晰度');
    expect(prefs.preferHdr, isFalse);
    await pressBack();

    await press('其它设置');
    await press('全屏播放面板展示同时在看人数');
    expect(prefs.showViewers, isFalse);
    for (final label in ['音量均衡', '标准模式', '高动态模式', '护眼模式', '色觉辅助', '启用https播放']) {
      await pressToast(label);
    }
    expect(find.byType(OtherSettingsPage), findsOneWidget);
    semantics.dispose();
  });
}

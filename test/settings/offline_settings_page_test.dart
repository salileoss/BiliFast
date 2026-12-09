import 'dart:io';

import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/offline/offline_prefs.dart';
import 'package:bilifast/settings/offline_settings_page.dart';
import 'package:bilifast/settings/playback/playback_settings_page.dart';
import 'package:bilifast/settings/settings_page.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/video/intro/collection_row.dart' show Chevron;
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/look_alike.dart';
import '../support/stand_in_fonts.dart';
import '../video/mixed_lines.dart' show appTheme;
import 'settings_fakes.dart';

/// Prefs on a disk that refuses every write: each value shows, then the old one comes back as its save throws, as
/// [OfflinePrefs]'s.
class _UnsavedPrefs extends ChangeNotifier implements OfflinePrefs {
  @override
  bool autoCacheFavourites = false;

  @override
  bool autoCacheWifiOnly = true;

  @override
  Future<void> setAutoCacheFavourites(bool value) => _refused((on) => autoCacheFavourites = on, value);

  @override
  Future<void> setAutoCacheWifiOnly(bool value) => _refused((on) => autoCacheWifiOnly = on, value);

  Future<void> _refused(void Function(bool on) set, bool value) async {
    set(value);
    notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    set(!value);
    notifyListeners();
    throw const FileSystemException('No space left on device');
  }

  @override
  Future<void> settle() async {}
}

/// 设置 → 离线缓存设置: the row under 播放设置, and the page's two switches on [OfflinePrefs], drawn as 174.
void main() {
  Finder row(String key) => find.byKey(ValueKey(key));
  final page = find.byType(OfflineSettingsPage);
  final toast = find.text('设置失败，请稍后重试');

  Rect switchIn(WidgetTester tester, String key) =>
      tester.getRect(find.descendant(of: row(key), matching: find.byKey(const ValueKey('settings-switch'))));

  bool shownOn(WidgetTester tester, String key) {
    final drawn = tester.widget<AnimatedContainer>(
      find.descendant(of: row(key), matching: find.byKey(const ValueKey('settings-switch'))),
    );
    return (drawn.decoration! as BoxDecoration).color == SettingsListTheme.switchOn;
  }

  Future<void> showPage(WidgetTester tester, OfflinePrefs prefs) async {
    tester.view
      ..physicalSize = const Size(440, 956) * 3
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: OfflineSettingsPage(prefs: prefs)));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(row(key));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  testWidgets('离线缓存设置 sits right after 播放设置 in its section, with a ›, and opens the page on AppScope\'s prefs', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(440, 956) * 3
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    final world = await SettingsWorld.create();
    addTearDown(world.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => AppScope(services: world.services, child: child!),
        home: SettingsPage(prefs: PlayerPrefs.memory(), version: '1.5.0 (2)'),
      ),
    );
    await tester.pumpAndSettle();

    final playback = tester.getRect(row('settings-playback'));
    final offline = tester.getRect(row('settings-offline'));
    final push = tester.getRect(row('settings-push'));
    expect(offline.top, closeTo(playback.bottom + SettingsTheme.hairline, 0.01), reason: 'under 播放设置\'s hairline');
    expect(offline.height, closeTo(playback.height, 0.01));
    expect(push.top, greaterThan(offline.bottom + 10), reason: '推送设置 keeps its own section');
    expect(find.descendant(of: row('settings-offline'), matching: find.text('离线缓存设置')), findsOneWidget);
    expect(find.descendant(of: row('settings-offline'), matching: find.byType(Chevron)), findsOneWidget);

    await tester.tap(row('settings-offline'));
    await tester.pumpAndSettle();
    expect(page, findsOneWidget);
    expect(tester.widget<OfflineSettingsPage>(page).prefs, same(world.services.offlinePrefs));
    expect(
      find.descendant(of: page, matching: find.text('离线缓存设置')),
      findsOneWidget,
      reason: 'its title',
    );

    await tester.tap(find.byKey(const ValueKey('settings-back')).last);
    await tester.pumpAndSettle();
    expect(page, findsNothing);
  });

  testWidgets('收藏自动缓存 over both switches: 收藏后自动缓存 off and 仅Wi-Fi下自动缓存 on by default', (tester) async {
    await showPage(tester, OfflinePrefs.memory());
    final label = tester.getRect(find.text('收藏自动缓存'));
    final auto = tester.getRect(row('offline-auto-cache'));
    final wifi = tester.getRect(row('offline-wifi-only'));
    expect(label.bottom, lessThan(auto.top));
    expect(wifi.top, closeTo(auto.bottom + SettingsListTheme.switchTallRule, 0.01));
    for (final text in ['收藏后自动缓存', '收藏的视频会自动缓存到本地，按收藏夹分组']) {
      expect(find.descendant(of: row('offline-auto-cache'), matching: find.text(text)), findsOneWidget);
    }
    for (final text in ['仅Wi-Fi下自动缓存', '使用流量时，连上Wi-Fi后再缓存']) {
      expect(find.descendant(of: row('offline-wifi-only'), matching: find.text(text)), findsOneWidget);
    }
    expect(shownOn(tester, 'offline-auto-cache'), isFalse);
    expect(shownOn(tester, 'offline-wifi-only'), isTrue);
  });

  testWidgets('each switch flips its own pref both ways and shows it', (tester) async {
    final prefs = OfflinePrefs.memory();
    await showPage(tester, prefs);
    final switches = <String, bool Function()>{
      'offline-auto-cache': () => prefs.autoCacheFavourites,
      'offline-wifi-only': () => prefs.autoCacheWifiOnly,
    };
    for (final MapEntry(key: key, value: read) in switches.entries) {
      final before = {for (final entry in switches.entries) entry.key: entry.value()};
      await tap(tester, key);
      expect(read(), !before[key]!, reason: key);
      expect(shownOn(tester, key), !before[key]!, reason: key);
      for (final other in switches.keys.where((other) => other != key)) {
        expect(switches[other]!(), before[other], reason: '$key leaves $other alone');
      }
      await tap(tester, key);
      expect(read(), before[key], reason: key);
      expect(shownOn(tester, key), before[key], reason: key);
    }
    expect(toast, findsNothing);
  });

  testWidgets('a refused save shows the old value again and says so', (tester) async {
    final prefs = _UnsavedPrefs();
    await showPage(tester, prefs);
    await tester.tap(row('offline-auto-cache'));
    await tester.pump();
    expect(prefs.autoCacheFavourites, isTrue, reason: 'shown at once, before the save answers');
    expect(toast, findsNothing);
    await tester.pump(const Duration(milliseconds: 400));
    expect(prefs.autoCacheFavourites, isFalse);
    expect(shownOn(tester, 'offline-auto-cache'), isFalse);
    expect(toast, findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    await tap(tester, 'offline-wifi-only');
    expect(prefs.autoCacheWifiOnly, isTrue);
    expect(shownOn(tester, 'offline-wifi-only'), isTrue);
    expect(toast, findsOneWidget);
    for (var second = 0; second < 4; second++) {
      await tester.pump(const Duration(seconds: 1));
    }
    await tester.pumpAndSettle();
    expect(toast, findsNothing);
  });

  testWidgets('each switch tells VoiceOver its state and takes its press', (tester) async {
    final semantics = tester.ensureSemantics();
    final prefs = OfflinePrefs.memory();
    await showPage(tester, prefs);
    expect(
      tester.getSemantics(row('offline-auto-cache')),
      isSemantics(label: '收藏后自动缓存\n收藏的视频会自动缓存到本地，按收藏夹分组', hasToggledState: true, isToggled: false, hasTapAction: true),
    );
    expect(
      tester.getSemantics(row('offline-wifi-only')),
      isSemantics(label: '仅Wi-Fi下自动缓存\n使用流量时，连上Wi-Fi后再缓存', hasToggledState: true, isToggled: true, hasTapAction: true),
    );
    tester.semantics.tap(find.semantics.byLabel(RegExp('^收藏后自动缓存')));
    await tester.pumpAndSettle();
    expect(prefs.autoCacheFavourites, isTrue);
    tester.semantics.tap(find.semantics.byLabel(RegExp('^仅Wi-Fi下自动缓存')));
    await tester.pumpAndSettle();
    expect(prefs.autoCacheWifiOnly, isFalse);
    expect(tester.getSemantics(row('offline-wifi-only')), isSemantics(isToggled: false));
    semantics.dispose();
  });

  testWidgets('on the iPad, the iPhone page at the iPad\'s width', (tester) async {
    showAsPad(tester);
    await tester.pumpWidget(MaterialApp(home: OfflineSettingsPage(prefs: OfflinePrefs.memory())));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final auto = tester.getRect(row('offline-auto-cache'));
    expect(auto.width, 834);
    expect(auto.height, closeTo(SettingsListTheme.switchTallHeight, 0.01));
    expect(switchIn(tester, 'offline-auto-cache').right, closeTo(834 - SettingsListTheme.switchRight, 0.01));
  });

  /// Under the system font at an iPhone 17 Pro Max's size; with BILIFAST_SHOTS naming a folder outside the repo, the 3×
  /// shots are saved there to look at beside 174.
  group('drawn as 174', () {
    Future<void> shoot(WidgetTester tester, String name, Widget page, {bool dark = false}) async {
      final saved = BiliFonts.family;
      addTearDown(() => BiliFonts.family = saved);
      BiliFonts.family = BiliFonts.system;
      await tester.runAsync(loadSystemFontStandIns);
      showAsPhone(tester, dark: dark);
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme(),
          debugShowCheckedModeBanner: false,
          home: RepaintBoundary(key: const ValueKey('shot'), child: page),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'nothing overflows');
      final shots = Platform.environment['BILIFAST_SHOTS'];
      if (shots != null) await saveShot(tester, find.byKey(const ValueKey('shot')), '$shots/$name.png');
    }

    testWidgets('its label, rows and switches land where 174\'s first section does', (tester) async {
      await shoot(tester, '174-pip', PipSettingsPage(prefs: PlayerPrefs.memory()));
      final label = tester.getRect(find.text('小窗播放设置'));
      final rows = [
        for (final key in ['pip-outside', 'pip-inside']) tester.getRect(row(key)),
      ];
      final switches = [
        for (final key in ['pip-outside', 'pip-inside']) switchIn(tester, key),
      ];
      final titles = [
        for (final text in ['应用外自动小窗播放', '应用内自动小窗播放']) tester.getRect(find.text(text)),
      ];
      final subtitle = tester.getRect(find.text('切出APP时自动出小窗，继续播放视频/直播'));

      await shoot(tester, 'offline-settings', OfflineSettingsPage(prefs: OfflinePrefs.memory()));
      expect(tester.getRect(find.text('收藏自动缓存')), rectMoreOrLessEquals(label, epsilon: 0.01));
      for (final (index, key) in ['offline-auto-cache', 'offline-wifi-only'].indexed) {
        expect(tester.getRect(row(key)), rectMoreOrLessEquals(rows[index], epsilon: 0.01), reason: key);
        expect(switchIn(tester, key), rectMoreOrLessEquals(switches[index], epsilon: 0.01), reason: key);
      }
      for (final (index, text) in ['收藏后自动缓存', '仅Wi-Fi下自动缓存'].indexed) {
        final title = tester.getRect(find.text(text));
        expect(title.left, closeTo(titles[index].left, 0.01), reason: text);
        expect(title.center.dy, closeTo(titles[index].center.dy, 0.01), reason: text);
      }
      final ours = tester.getRect(find.text('收藏的视频会自动缓存到本地，按收藏夹分组'));
      expect(ours.left, closeTo(subtitle.left, 0.01));
      expect(ours.center.dy, closeTo(subtitle.center.dy, 0.01));
    });

    testWidgets('in light, on the grey page with white rows', (tester) async {
      await shoot(tester, 'offline-settings-light', OfflineSettingsPage(prefs: OfflinePrefs.memory()));
      expect(tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor, const Color(0xFFF1F2F3));
    });

    testWidgets('in 深色模式, on the night palette', (tester) async {
      await shoot(
        tester,
        'offline-settings-dark',
        OfflineSettingsPage(prefs: OfflinePrefs.memory(autoCacheFavourites: true)),
        dark: true,
      );
      expect(BiliTheme.dark, isTrue);
      expect(tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor, const Color(0xFF0A0B0C));
      expect(shownOn(tester, 'offline-auto-cache'), isTrue);
      expect(shownOn(tester, 'offline-wifi-only'), isTrue);
      final title = tester.widget<Text>(find.text('收藏后自动缓存'));
      expect(title.style?.color, SettingsTheme.rowTitle, reason: 'the night token, read where it draws');
    });
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/app/interface_prefs.dart';
import 'package:bilifast/settings/interface_settings_page.dart';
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

/// 设置 → 界面设置: the row after 深色设置 (the iPhone's only), and the page's 液态玻璃底栏 on [InterfacePrefs].
void main() {
  late Directory folder;
  late String path;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('interface_settings');
    path = '${folder.path}${Platform.pathSeparator}interface_prefs.json';
  });

  tearDown(() => folder.deleteSync(recursive: true));

  Finder row(String key) => find.byKey(ValueKey(key));
  final page = find.byType(InterfaceSettingsPage);
  final glass = row('interface-glass-bar');
  final toast = find.text('设置失败，请稍后重试');
  const sectionStep = BiliMetrics.settingsSectionGap + 2 * SettingsTheme.hairline;

  bool shownOn(WidgetTester tester) {
    final drawn = tester.widget<AnimatedContainer>(
      find.descendant(of: glass, matching: find.byKey(const ValueKey('settings-switch'))),
    );
    return (drawn.decoration! as BoxDecoration).color == SettingsListTheme.switchOn;
  }

  Future<InterfacePrefs> load(WidgetTester tester, [String? at]) async =>
      (await tester.runAsync(() => InterfacePrefs.load(at ?? path)))!;

  /// Lets the prefs' file writes, started in the test's fake zone, finish on the real event loop.
  Future<void> settleWrites(WidgetTester tester, InterfacePrefs prefs) async {
    var done = false;
    unawaited(prefs.settle().then((_) => done = true));
    for (var turn = 0; turn < 200 && !done; turn++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(done, isTrue, reason: 'the writes finished');
  }

  Future<SettingsWorld> showSettings(WidgetTester tester) async {
    final world = await SettingsWorld.create();
    addTearDown(world.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => AppScope(services: world.services, child: child!),
        home: SettingsPage(prefs: PlayerPrefs.memory(), version: '1.5.0 (4)'),
      ),
    );
    await tester.pumpAndSettle();
    return world;
  }

  Future<void> showPage(WidgetTester tester, InterfacePrefs prefs) async {
    showAsPhone(tester);
    await tester.pumpWidget(MaterialApp(home: InterfaceSettingsPage(prefs: prefs)));
    await tester.pumpAndSettle();
  }

  testWidgets('界面设置 has its own section right after 深色设置\'s, with a ›, and opens the page on AppScope\'s prefs', (
    tester,
  ) async {
    showAsPhone(tester);
    final world = await showSettings(tester);
    final dark = tester.getRect(row('settings-dark-mode'));
    final ours = tester.getRect(row('settings-interface'));
    final btr = tester.getRect(row('settings-btr'));
    expect(ours.top - dark.bottom, closeTo(sectionStep, 0.01));
    expect(btr.top - ours.bottom, closeTo(sectionStep, 0.01), reason: 'BTR keeps its own section after it');
    expect(ours.height, closeTo(dark.height, 0.01));
    expect(find.descendant(of: row('settings-interface'), matching: find.text('界面设置')), findsOneWidget);
    expect(find.descendant(of: row('settings-interface'), matching: find.byType(Chevron)), findsOneWidget);

    await tester.tap(row('settings-interface'));
    await tester.pumpAndSettle();
    expect(page, findsOneWidget);
    expect(tester.widget<InterfaceSettingsPage>(page).prefs, same(world.services.interfacePrefs));

    await tester.tap(find.byKey(const ValueKey('settings-back')).last);
    await tester.pumpAndSettle();
    expect(page, findsNothing);
  });

  testWidgets('on the iPad neither the row nor its section is there', (tester) async {
    showAsPad(tester);
    await showSettings(tester);
    expect(row('settings-interface'), findsNothing);
    expect(find.text('界面设置', skipOffstage: false), findsNothing);
    final dark = tester.getRect(row('settings-dark-mode'));
    final btr = tester.getRect(row('settings-btr'));
    expect(btr.top - dark.bottom, closeTo(sectionStep, 0.01), reason: 'BTR\'s section straight after 深色设置\'s');
  });

  testWidgets('the page: 界面设置 in the bar, 液态玻璃底栏 over its line, and BiliFast 独有 under the row', (tester) async {
    await showPage(tester, InterfacePrefs.memory());
    final switchRow = tester.getRect(glass);
    expect(tester.getRect(find.text('界面设置')).bottom, lessThan(switchRow.top), reason: 'the bar\'s title');
    expect(switchRow.height, closeTo(SettingsListTheme.switchTallHeight, 0.01));
    final title = tester.getRect(find.descendant(of: glass, matching: find.text('液态玻璃底栏')));
    final subtitle = tester.getRect(find.descendant(of: glass, matching: find.text('开启后替换装扮底栏')));
    expect(subtitle.top, greaterThan(title.bottom));
    final footer = find.text('BiliFast 独有');
    expect(tester.getRect(footer).top, greaterThan(switchRow.bottom));
    expect(tester.widget<Text>(footer).style?.color, SettingsTheme.footer);
  });

  testWidgets('液态玻璃底栏 starts off, and tells VoiceOver so', (tester) async {
    final semantics = tester.ensureSemantics();
    await showPage(tester, await load(tester));
    expect(tester.widget<SettingsSwitchRow>(glass).value, isFalse);
    expect(shownOn(tester), isFalse);
    expect(
      tester.getSemantics(glass),
      isSemantics(label: '液态玻璃底栏\n开启后替换装扮底栏', hasToggledState: true, isToggled: false, hasTapAction: true),
    );
    semantics.dispose();
  });

  final presses = <String, Future<void> Function(WidgetTester tester)>{
    'a tap': (tester) => tester.tap(glass),
    'accessibility': (tester) async => tester.semantics.tap(find.semantics.byLabel(RegExp('^液态玻璃底栏'))),
  };

  for (final MapEntry(key: how, value: press) in presses.entries) {
    testWidgets('pressed by $how it turns on, and is on after a reload from the same file', (tester) async {
      final semantics = tester.ensureSemantics();
      final prefs = await load(tester);
      await showPage(tester, prefs);
      await press(tester);
      await tester.pumpAndSettle();
      expect(prefs.glassBar, isTrue);
      expect(shownOn(tester), isTrue);
      expect(tester.getSemantics(glass), isSemantics(isToggled: true));
      await settleWrites(tester, prefs);
      expect(toast, findsNothing);

      final reloaded = await load(tester);
      expect(reloaded.glassBar, isTrue);
      await tester.pumpWidget(const SizedBox());
      await showPage(tester, reloaded);
      expect(shownOn(tester), isTrue);
      semantics.dispose();
    });

    testWidgets('pressed again by $how it turns off, and is off after a reload', (tester) async {
      final semantics = tester.ensureSemantics();
      final prefs = await load(tester);
      await showPage(tester, prefs);
      await press(tester);
      await tester.pumpAndSettle();
      expect(prefs.glassBar, isTrue);
      await press(tester);
      await tester.pumpAndSettle();
      expect(prefs.glassBar, isFalse);
      expect(shownOn(tester), isFalse);
      expect(tester.getSemantics(glass), isSemantics(isToggled: false));
      await settleWrites(tester, prefs);
      expect(toast, findsNothing);

      expect(jsonDecode(File(path).readAsStringSync()), {'glassBar': false});
      expect((await load(tester)).glassBar, isFalse);
      semantics.dispose();
    });
  }

  testWidgets('a write that fails puts the switch back off and says so', (tester) async {
    final blocker = File('${folder.path}${Platform.pathSeparator}blocker')..writeAsStringSync('');
    final prefs = await load(tester, '${blocker.path}${Platform.pathSeparator}interface_prefs.json');
    await showPage(tester, prefs);
    await tester.tap(glass);
    await tester.pump();
    expect(shownOn(tester), isTrue, reason: 'shown at once, before the write answers');
    expect(toast, findsNothing);

    await settleWrites(tester, prefs);
    await tester.pumpAndSettle();
    expect(prefs.glassBar, isFalse);
    expect(tester.widget<SettingsSwitchRow>(glass).value, isFalse);
    expect(shownOn(tester), isFalse);
    expect(toast, findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(toast, findsNothing);
  });

  // Last: the stand-ins replace Roboto and the Cupertino families for every later test in the isolate.
  testWidgets('in 深色模式, on the night palette', (tester) async {
    final saved = BiliFonts.family;
    addTearDown(() => BiliFonts.family = saved);
    BiliFonts.family = BiliFonts.system;
    await tester.runAsync(loadSystemFontStandIns);
    showAsPhone(tester, dark: true);
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme(),
        debugShowCheckedModeBanner: false,
        home: RepaintBoundary(
          key: const ValueKey('shot'),
          child: InterfaceSettingsPage(prefs: InterfacePrefs.memory(glassBar: true)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'nothing overflows');
    // With BILIFAST_SHOTS naming a folder outside the repo, the 3× shot is saved there to look at.
    final shots = Platform.environment['BILIFAST_SHOTS'];
    if (shots != null) await saveShot(tester, find.byKey(const ValueKey('shot')), '$shots/interface-settings-dark.png');

    expect(BiliTheme.dark, isTrue);
    expect(tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor, const Color(0xFF0A0B0C));
    Finder boxes(Color color) => find.byWidgetPredicate((widget) => widget is ColoredBox && widget.color == color);
    expect(boxes(SettingsTheme.row), findsWidgets);
    expect(boxes(const Color(0xFFFFFFFF)), findsNothing, reason: 'no day white left');
    expect(shownOn(tester), isTrue);
    expect(tester.widget<Text>(find.text('液态玻璃底栏')).style?.color, SettingsTheme.rowTitle);
    expect(tester.widget<Text>(find.text('BiliFast 独有')).style?.color, SettingsTheme.footer);
  });
}

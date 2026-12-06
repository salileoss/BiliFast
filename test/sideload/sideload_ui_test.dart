import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/account/keychain_store.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/app/route_observer.dart';
import 'package:bilifast/home/main_shell.dart';
import 'package:bilifast/home/recent_store.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/settings/settings_confirm.dart';
import 'package:bilifast/settings/settings_page.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/sideload/sideload_links.dart';
import 'package:bilifast/sideload/sideload_model.dart';
import 'package:bilifast/sideload/sideload_prompts.dart';
import 'package:bilifast/sideload/sideload_section.dart';
import 'package:bilifast/video/fake_page_api.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../app/fake_keychain.dart';
import '../home/fake_login_gate.dart' as home;
import '../home/feed_fakes.dart';
import '../playback/fakes.dart';
import '../settings/settings_fakes.dart';

/// The model's surface as 设置, the alerts and the banners read it, set by the test; the calls the UI makes are recorded.
class TestSideload extends SideloadModel {
  TestSideload({
    this.expires,
    this.days,
    this.release,
    this.isChecking = false,
    this.isSettled = true,
    this.outcome,
    this.reminder = false,
    this.refuseReminder = false,
    this.askReminder = false,
    this.banner = false,
    this.announceRelease = false,
  }) : super.none();

  DateTime? expires;
  int? days;
  ReleaseInfo? release;
  bool isChecking;
  bool isSettled;
  CheckOutcome? outcome;
  bool reminder;
  bool refuseReminder;
  bool askReminder;
  bool banner;
  bool announceRelease;
  final calls = <String>[];

  @override
  SignatureInfo? get signature => switch (expires) {
    final expires? => SignatureInfo(expires: expires),
    null => null,
  };

  @override
  int? get daysLeft => days;

  @override
  ReleaseInfo? get newer => release;

  @override
  bool get checking => isChecking;

  @override
  bool get settled => isSettled;

  @override
  CheckOutcome? get lastCheck => outcome;

  @override
  bool get reminderOn => reminder;

  @override
  bool get shouldAskReminder => askReminder;

  @override
  bool get showsExpiryBanner => banner;

  @override
  bool get shouldAnnounceRelease => announceRelease;

  @override
  Future<void> checkNow() async => calls.add('checkNow');

  @override
  Future<bool> setReminder(bool on) async {
    calls.add('setReminder($on)');
    if (on && refuseReminder) return false;
    reminder = on;
    notifyListeners();
    return true;
  }

  @override
  Future<void> answerReminder(bool yes) async {
    calls.add('answerReminder($yes)');
    askReminder = false;
  }

  @override
  void expiryBannerClosed() {
    calls.add('expiryBannerClosed');
    banner = false;
    notifyListeners();
  }

  @override
  void releaseAnnounced() {
    calls.add('releaseAnnounced');
    announceRelease = false;
    notifyListeners();
  }

  void changed() => notifyListeners();
}

final _release = ReleaseInfo(
  version: '1.3.0',
  build: 9,
  page: Uri.parse('https://github.com/KaiC5504/BiliFast/releases/tag/v1.3.0-9'),
  notes: const ['点一下进度条就能跳转', '修复误触'],
);

/// A sideloaded install signed until 10 November, 3 days left, its launch check answered, nothing due.
TestSideload _signed({
  int days = 3,
  bool checking = false,
  bool settled = true,
  CheckOutcome? outcome = CheckOutcome.answered,
  ReleaseInfo? release,
  bool reminder = false,
  bool askReminder = false,
  bool banner = false,
  bool announceRelease = false,
}) => TestSideload(
  expires: DateTime(2026, 11, 10, 9),
  days: days,
  isChecking: checking,
  isSettled: settled,
  outcome: outcome,
  release: release,
  reminder: reminder,
  askReminder: askReminder,
  banner: banner,
  announceRelease: announceRelease,
);

/// Links opened and asked about, answering [installed] to the signers' links; opening answers [opens], or throws
/// while [throws]; a link in [refused] answers false and one in [throwing] throws whatever [opens] says.
class _Links {
  _Links({this.installed = const {}, this.refused = const {}, this.throwing = const {}});

  final Set<Uri> installed;
  final Set<Uri> refused;
  final Set<Uri> throwing;
  final opened = <Uri>[];
  final asked = <Uri>[];
  bool opens = true;
  bool throws = false;

  Future<bool> open(Uri link) async {
    opened.add(link);
    if (throws || throwing.contains(link)) {
      throw PlatformException(code: 'ACTIVITY_NOT_FOUND', message: 'secret $link');
    }
    return opens && !refused.contains(link);
  }

  Future<bool> canOpen(Uri link) async {
    asked.add(link);
    return installed.contains(link);
  }
}

Future<AppServices> _services(WidgetTester tester, SideloadModel sideload) async {
  final playback = AppPlayback(() => Completer<PlaybackController>().future);
  addTearDown(playback.dispose);
  return AppServices(
    environment: FakeEnvironment(const LoggedOut()),
    playback: playback,
    recents: await RecentStore.load(null),
    pageApi: FakePageApi(),
    loginGate: FakeLoginGate(),
    sideload: sideload,
  );
}

Finder _row(String key) => find.byKey(ValueKey(key));
Finder _in(String key, String text) => find.descendant(of: _row(key), matching: find.text(text));
Finder _confirmButton(String label) => find.byKey(ValueKey('settings-confirm-$label'));
Finder _choice(String label) => find.byKey(ValueKey('source-choice-$label'));
final _choiceBox = find.byKey(const ValueKey('source-choice'));

/// 设置 pushed over a home page, its links going through [links].
Future<void> _showSettings(WidgetTester tester, SideloadModel sideload, _Links links) async {
  tester.view
    ..physicalSize = const Size(440, 956) * 3
    ..devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  final services = await _services(tester, sideload);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => AppScope(services: services, child: child!),
      home: Builder(
        builder: (context) => Center(
          child: GestureDetector(
            key: const ValueKey('open-settings'),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SettingsPage(
                  prefs: PlayerPrefs.memory(),
                  version: '1.3.0 (8)',
                  openLink: links.open,
                  canOpenLink: links.canOpen,
                ),
              ),
            ),
            child: const Text('home'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.byKey(const ValueKey('open-settings')));
  await tester.pumpAndSettle();
}

Future<void> _tapRow(WidgetTester tester, String key) async {
  await tester.ensureVisible(_row(key));
  await tester.pumpAndSettle();
  await tester.tap(_row(key));
  await tester.pumpAndSettle();
}

/// A page holding the sideload alerts in its Stack, as the shell does, its links going through [links].
Future<void> _showShell(WidgetTester tester, SideloadModel sideload, _Links links) async {
  tester.view
    ..physicalSize = const Size(440, 956)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      navigatorObservers: [pageRoutes],
      home: Stack(
        children: [
          const Center(child: Text('shell')),
          Positioned.fill(
            child: SideloadPrompts(model: sideload, openLink: links.open, canOpenLink: links.canOpen),
          ),
        ],
      ),
    ),
  );
}

/// Past the alert's decision, its own questions and its fade.
Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pumpAndSettle();
}

/// The release banner's tap, as the model hears it, and the change list it brings up.
Future<void> _openNotes(WidgetTester tester, SideloadModel sideload) async {
  sideload.requestReleaseNotes();
  await _settle(tester);
}

/// The texts of 在哪里更新 or 添加更新源, title first.
List<String?> _choiceTexts(WidgetTester tester) => [
  for (final text in tester.widgetList<Text>(find.descendant(of: _choiceBox, matching: find.byType(Text)))) text.data,
];

void main() {
  group('设置\'s 签名 section', () {
    late _Links links;

    Future<void> show(WidgetTester tester, SideloadModel sideload) => _showSettings(tester, sideload, links);

    Future<void> tapRow(WidgetTester tester, String key) => _tapRow(tester, key);

    setUp(() => links = _Links());

    testWidgets('hidden while the install isn\'t sideloaded, shown above 版本 once it is', (tester) async {
      final sideload = TestSideload();
      await show(tester, sideload);
      expect(_row('settings-signature'), findsNothing);
      expect(_row('settings-add-source'), findsNothing);
      expect(find.text('免费 Apple ID 签名 7 天后过期，到期前在 SideStore 或电脑上重新签名。'), findsNothing);
      expect(_row('settings-version'), findsOneWidget);

      sideload
        ..expires = DateTime(2026, 11, 10)
        ..days = 6;
      sideload.changed();
      await tester.pumpAndSettle();
      for (final key in ['settings-signature', 'settings-reminder', 'settings-update', 'settings-add-source']) {
        expect(_row(key), findsOneWidget, reason: key);
      }
      await tester.ensureVisible(_row('settings-version'));
      await tester.pumpAndSettle();
      expect(find.text('免费 Apple ID 签名 7 天后过期，到期前在 SideStore 或电脑上重新签名。'), findsOneWidget);
      expect(
        tester.getTopLeft(_row('settings-add-source')).dy,
        lessThan(tester.getTopLeft(_row('settings-version')).dy),
      );
    });

    testWidgets('the stock model shows nothing', (tester) async {
      await show(tester, SideloadModel.none());
      expect(_row('settings-signature'), findsNothing);
      expect(_row('settings-version'), findsOneWidget);
    });

    testWidgets('签名到期 shows the date and the days left, red from 1 day, 今天到期 on the day', (tester) async {
      final sideload = _signed();
      await show(tester, sideload);
      Text value(String text) => tester.widget<Text>(_in('settings-signature', text));
      expect(value('11月10日 · 还剩 3 天').style!.color, SettingsTheme.value);

      sideload.days = 2;
      sideload.changed();
      await tester.pumpAndSettle();
      expect(value('11月10日 · 还剩 2 天').style!.color, SettingsTheme.value);

      sideload.days = 1;
      sideload.changed();
      await tester.pumpAndSettle();
      expect(value('11月10日 · 还剩 1 天').style!.color, BiliColors.failure);

      sideload.days = 0;
      sideload.changed();
      await tester.pumpAndSettle();
      expect(value('11月10日 · 今天到期').style!.color, BiliColors.failure);

      await tapRow(tester, 'settings-signature');
      expect(sideload.calls, isEmpty);
    });

    testWidgets('到期提醒 is the model\'s reminder, and flipping it sets it', (tester) async {
      final sideload = _signed();
      await show(tester, sideload);
      expect(tester.getSemantics(_row('settings-reminder')), isSemantics(isToggled: false, hasToggledState: true));
      await tapRow(tester, 'settings-reminder');
      expect(sideload.calls, ['setReminder(true)']);
      expect(tester.getSemantics(_row('settings-reminder')), isSemantics(isToggled: true, hasToggledState: true));
      await tapRow(tester, 'settings-reminder');
      expect(sideload.calls, ['setReminder(true)', 'setReminder(false)']);
      expect(find.byKey(const ValueKey('toast')), findsNothing);
    });

    testWidgets('到期提醒 refused by iOS stays off and says where to allow it', (tester) async {
      final sideload = _signed()..refuseReminder = true;
      await show(tester, sideload);
      await tapRow(tester, 'settings-reminder');
      expect(sideload.calls, ['setReminder(true)']);
      expect(tester.getSemantics(_row('settings-reminder')), isSemantics(isToggled: false, hasToggledState: true));
      expect(find.text('通知已关闭，请在系统设置里允许 BiliFast 发送通知'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });

    testWidgets('检查更新: 检查中… while checking, 已是最新 only after an answer, a newer release opens its own page', (
      tester,
    ) async {
      final sideload = _signed(checking: true, outcome: null);
      await show(tester, sideload);
      expect(_in('settings-update', '检查中…'), findsOneWidget);

      sideload.isChecking = false;
      sideload.changed();
      await tester.pumpAndSettle();
      expect(_in('settings-update', '已是最新'), findsNothing, reason: 'nothing answered yet');
      expect(_in('settings-update', '检查失败'), findsNothing);

      sideload.outcome = CheckOutcome.answered;
      sideload.changed();
      await tester.pumpAndSettle();
      expect(_in('settings-update', '已是最新'), findsOneWidget);
      await tapRow(tester, 'settings-update');
      expect(sideload.calls, ['checkNow']);
      expect(links.opened, isEmpty);

      sideload.release = _release;
      sideload.changed();
      await tester.pumpAndSettle();
      expect(_in('settings-update', '有新版本 1.3.0 (9)'), findsOneWidget);
      await tapRow(tester, 'settings-update');
      expect(sideload.calls, ['checkNow']);
      expect(links.opened, [_release.page]);
    });

    testWidgets('检查更新: a failed check says 检查失败, and a tap tries again', (tester) async {
      final sideload = _signed(outcome: CheckOutcome.failed);
      await show(tester, sideload);
      expect(_in('settings-update', '检查失败'), findsOneWidget);
      expect(_in('settings-update', '已是最新'), findsNothing);
      await tapRow(tester, 'settings-update');
      expect(sideload.calls, ['checkNow']);

      // A failed check keeps a release an earlier one found.
      sideload.release = _release;
      sideload.changed();
      await tester.pumpAndSettle();
      expect(_in('settings-update', '有新版本 1.3.0 (9)'), findsOneWidget);
    });

    testWidgets('a link nothing opens toasts 打不开链接 and logs only its scheme', (tester) async {
      final logs = MemorySink();
      Logger.shared.add(logs);
      addTearDown(() => Logger.shared.remove(logs));
      links = _Links(installed: {sideStoreAddSource})..opens = false;
      final sideload = _signed(release: _release);
      await show(tester, sideload);

      // SideStore's add-source link first, then the release page, before saying nothing opened.
      await tapRow(tester, 'settings-update');
      expect(links.opened, [sideStoreAddSource, _release.page]);
      expect(find.text('打不开链接'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      links.throws = true;
      await tapRow(tester, 'settings-add-source');
      await tester.tap(_choice('SideStore'));
      await tester.pumpAndSettle();
      expect(links.opened.last, sideStoreAddSource);
      expect(find.text('打不开链接'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();

      final lines = [
        for (final event in logs.events.where((event) => event.msg == 'link not opened'))
          event.f.map((key, value) => MapEntry(key, value.toJson())),
      ];
      expect(lines, [
        {'scheme': 'sidestore', 'opened': false},
        {'scheme': 'https', 'opened': false},
        {'scheme': 'sidestore', 'opened': false, 'error': 'PlatformException'},
      ]);
      expect(logs.events.where((event) => event.msg == 'sideload update opened'), isEmpty);
      expect(logs.events.map((event) => event.encode()).join(), isNot(contains('secret')));
    });

    testWidgets('添加更新源 lists only the installed signers, and each opens its add-source link', (tester) async {
      links = _Links(installed: {sideStoreAddSource, featherAddSource});
      await show(tester, _signed());
      await tapRow(tester, 'settings-add-source');
      expect(links.asked.toSet(), {sideStoreAddSource, altStoreAddSource, featherAddSource});
      expect(find.byKey(const ValueKey('source-choice')), findsOneWidget);
      expect(_choice('SideStore'), findsOneWidget);
      expect(_choice('AltStore'), findsNothing);
      expect(_choice('Feather'), findsOneWidget);
      expect(_choice('复制源地址'), findsOneWidget);
      expect(_choice('取消'), findsOneWidget);
      expect(tester.getTopLeft(_choice('SideStore')).dy, lessThan(tester.getTopLeft(_choice('Feather')).dy));

      await tester.tap(_choice('SideStore'));
      await tester.pumpAndSettle();
      expect(links.opened, [sideStoreAddSource]);
      expect(find.byKey(const ValueKey('source-choice')), findsNothing);

      await tapRow(tester, 'settings-add-source');
      await tester.tap(_choice('Feather'));
      await tester.pumpAndSettle();
      expect(links.opened, [sideStoreAddSource, featherAddSource]);
    });

    testWidgets('添加更新源\'s choice answers accessibility presses', (tester) async {
      links = _Links(installed: {altStoreAddSource});
      final semantics = tester.ensureSemantics();
      await show(tester, _signed());
      await tapRow(tester, 'settings-add-source');
      expect(
        tester.getSemantics(_choice('AltStore')),
        isSemantics(label: 'AltStore', isButton: true, hasTapAction: true),
      );
      tester.semantics.tap(find.semantics.byLabel('AltStore'));
      await tester.pumpAndSettle();
      expect(links.opened, [altStoreAddSource]);
      semantics.dispose();
    });

    testWidgets('复制源地址 copies the source and toasts; 取消, the dim and back close the choice', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await show(tester, _signed());

      await tapRow(tester, 'settings-add-source');
      expect(_choice('SideStore'), findsNothing);
      await tester.tap(_choice('复制源地址'));
      await tester.pump();
      expect(copied, sourceUrl);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const ValueKey('toast')), findsOneWidget);
      expect(find.text('已复制'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-choice')), findsNothing);

      await tapRow(tester, 'settings-add-source');
      await tester.tap(_choice('取消'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-choice')), findsNothing);

      await tapRow(tester, 'settings-add-source');
      await tester.tapAt(const Offset(20, 100));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-choice')), findsNothing);

      await tapRow(tester, 'settings-add-source');
      await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-choice')), findsNothing);
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(links.opened, isEmpty);
    });

    testWidgets('复制源地址 refused by the clipboard toasts 复制失败, logged by type', (tester) async {
      final logs = MemorySink();
      Logger.shared.add(logs);
      addTearDown(() => Logger.shared.remove(logs));
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') throw PlatformException(code: 'denied', message: 'secret');
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await show(tester, _signed());

      await tapRow(tester, 'settings-add-source');
      await tester.tap(_choice('复制源地址'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('复制失败'), findsOneWidget);
      expect(find.text('已复制'), findsNothing);
      expect(
        logs.events.singleWhere((event) => event.msg == 'source not copied').f['error']?.toJson(),
        'PlatformException',
      );
      expect(logs.events.map((event) => event.encode()).join(), isNot(contains('secret')));
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('source-choice')), findsNothing);
    });
  });

  group('the alerts over the shell', () {
    late _Links links;

    setUp(() => links = _Links(installed: {sideStoreOpen}));

    Future<void> show(WidgetTester tester, SideloadModel sideload) => _showShell(tester, sideload, links);

    Future<void> settle(WidgetTester tester) => _settle(tester);

    final alert = find.byKey(const ValueKey('settings-confirm'));

    testWidgets('the signature running out has no alert, in its last day or past it, checked or not', (tester) async {
      for (final sideload in [
        _signed(days: 1, banner: true),
        _signed(days: 0, banner: true),
        _signed(days: 0, banner: true, checking: true),
        _signed(days: 0, banner: true, settled: false),
      ]) {
        await show(tester, sideload);
        await settle(tester);
        await tester.pump(const Duration(seconds: 5));
        expect(alert, findsNothing);
        expect(find.text('签名今天到期'), findsNothing);
        expect(find.text('签名明天到期'), findsNothing);
        expect(links.asked, isEmpty, reason: 'SideStore is asked about by the banner only');
        expect(sideload.calls, isEmpty);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('a newer release has no alert at launch, before the check ends or after', (tester) async {
      for (final sideload in [
        _signed(release: _release, announceRelease: true),
        _signed(release: _release, announceRelease: true, settled: false),
        _signed(release: _release, announceRelease: true, checking: true),
      ]) {
        await show(tester, sideload);
        await settle(tester);
        await tester.pump(const Duration(seconds: 5));
        expect(alert, findsNothing);
        expect(find.text('有新版本 1.3.0 (9)'), findsNothing);
        expect(sideload.calls, isEmpty);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets("the change list: the release's lines; 下载 opens its page and stores nothing", (tester) async {
      final sideload = _signed(release: _release, announceRelease: true);
      await show(tester, sideload);
      await settle(tester);
      await _openNotes(tester, sideload);
      expect(find.text('有新版本 1.3.0 (9)'), findsOneWidget);
      expect(find.text('点一下进度条就能跳转'), findsOneWidget);
      expect(find.text('修复误触'), findsOneWidget);
      expect(find.text('•'), findsNWidgets(2));
      expect(find.textContaining('覆盖安装'), findsNothing);
      expect(_confirmButton('稍后'), findsOneWidget);
      await tester.tap(_confirmButton('下载'));
      await tester.pumpAndSettle();
      expect(sideload.calls, isEmpty, reason: 'the banner stays until the update or its ✕');
      expect(sideload.showsReleaseBanner, isTrue);
      expect(links.opened, [_release.page]);
      expect(alert, findsNothing);
    });

    testWidgets('the change list without notes: the title and the two buttons, no message', (tester) async {
      final bare = ReleaseInfo(version: _release.version, build: _release.build, page: _release.page);
      final sideload = _signed(release: bare, announceRelease: true);
      await show(tester, sideload);
      await settle(tester);
      await _openNotes(tester, sideload);
      expect(find.text('有新版本 1.3.0 (9)'), findsOneWidget);
      final texts = find.descendant(of: alert, matching: find.byType(Text));
      expect([for (final text in tester.widgetList<Text>(texts)) text.data], ['有新版本 1.3.0 (9)', '稍后', '下载']);
      // Alone, the title sits in the middle of the space above the rule.
      final title = tester.getRect(find.text('有新版本 1.3.0 (9)'));
      expect(title.top - tester.getRect(alert).top, closeTo(SettingsTheme.confirmTitleTop, 0.01));
      expect(
        tester.getRect(_confirmButton('稍后')).top - title.bottom,
        closeTo(SettingsTheme.confirmTitleTop + SettingsTheme.confirmRule, 0.01),
      );
      await tester.tap(_confirmButton('下载'));
      await tester.pumpAndSettle();
      expect(sideload.calls, isEmpty);
      expect(links.opened, [_release.page]);
    });

    testWidgets('the change list: 稍后, the dim and back close it, storing and opening nothing', (tester) async {
      final sideload = _signed(release: _release, announceRelease: true);
      await show(tester, sideload);
      await settle(tester);
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      for (final close in <String, Future<void> Function()>{
        '稍后': () => tester.tap(_confirmButton('稍后')),
        'dim': () => tester.tapAt(const Offset(10, 10)),
        'back': () => navigator.maybePop(),
      }.entries) {
        await _openNotes(tester, sideload);
        expect(alert, findsOneWidget, reason: close.key);
        await close.value();
        await tester.pumpAndSettle();
        expect(alert, findsNothing, reason: close.key);
        expect(find.text('shell'), findsOneWidget);
      }
      expect(sideload.calls, isEmpty);
      expect(links.opened, isEmpty);
      expect(sideload.showsReleaseBanner, isTrue);
    });

    testWidgets('reminder: 好 and 不用 answer it', (tester) async {
      for (final (label, yes) in [('好', true), ('不用', false)]) {
        final sideload = _signed(askReminder: true);
        await show(tester, sideload);
        await settle(tester);
        expect(find.text('签名到期前提醒你？'), findsOneWidget);
        expect(find.text('免费 Apple ID 签名 7 天后过期，到期前一天发通知提醒你重新签名。'), findsOneWidget);
        await tester.tap(_confirmButton(label));
        await tester.pumpAndSettle();
        expect(sideload.calls, ['answerReminder($yes)']);
        expect(alert, findsNothing);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('the buttons answer accessibility presses', (tester) async {
      final semantics = tester.ensureSemantics();
      final sideload = _signed(askReminder: true);
      await show(tester, sideload);
      await settle(tester);
      expect(tester.getSemantics(_confirmButton('好')), isSemantics(label: '好', isButton: true, hasTapAction: true));
      tester.semantics.tap(find.semantics.byLabel('好'));
      await tester.pumpAndSettle();
      expect(sideload.calls, ['answerReminder(true)']);
      semantics.dispose();
    });

    testWidgets('back answers as the other button', (tester) async {
      final sideload = _signed(askReminder: true);
      await show(tester, sideload);
      await settle(tester);
      expect(alert, findsOneWidget);
      await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
      await tester.pumpAndSettle();
      expect(sideload.calls, ['answerReminder(false)']);
      expect(alert, findsNothing);
      expect(find.text('shell'), findsOneWidget);
    });

    testWidgets("with a release out, in the expiry banner's window or not, the launch asks the question, once", (
      tester,
    ) async {
      for (final sideload in [
        _signed(days: 1, banner: true, release: _release, announceRelease: true, askReminder: true),
        _signed(release: _release, announceRelease: true, askReminder: true),
      ]) {
        await show(tester, sideload);
        await settle(tester);
        expect(find.text('签名到期前提醒你？'), findsOneWidget);
        expect(find.text('有新版本 1.3.0 (9)'), findsNothing);
        await tester.tap(_confirmButton('不用'));
        await tester.pumpAndSettle();
        sideload.changed();
        await settle(tester);
        expect(alert, findsNothing);

        // The shell built again on the same launch asks nothing either.
        await tester.pumpWidget(const SizedBox());
        await show(tester, sideload);
        await settle(tester);
        expect(alert, findsNothing);
        expect(sideload.calls, ['answerReminder(false)']);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('the change list never comes over the question, and the question waits behind it', (tester) async {
      final sideload = _signed(release: _release, announceRelease: true, askReminder: true);
      await show(tester, sideload);
      await settle(tester);
      expect(find.text('签名到期前提醒你？'), findsOneWidget);
      await _openNotes(tester, sideload);
      expect(find.text('有新版本 1.3.0 (9)'), findsNothing);
      await tester.tap(_confirmButton('好'));
      await tester.pumpAndSettle();
      expect(alert, findsNothing, reason: 'a request while the question was up is dropped');

      // Asked before the launch has settled, the change list comes first and the question after it.
      await tester.pumpWidget(const SizedBox());
      final early = _signed(release: _release, announceRelease: true, askReminder: true, settled: false);
      await show(tester, early);
      await settle(tester);
      await _openNotes(tester, early);
      expect(find.text('有新版本 1.3.0 (9)'), findsOneWidget);
      early.isSettled = true;
      early.changed();
      await settle(tester);
      expect(find.text('签名到期前提醒你？'), findsNothing);
      await tester.tap(_confirmButton('稍后'));
      await tester.pumpAndSettle();
      await settle(tester);
      expect(find.text('签名到期前提醒你？'), findsOneWidget);
    });

    testWidgets("the question waits for the launch check's end, however long it takes", (tester) async {
      final sideload = TestSideload();
      await show(tester, sideload);
      await tester.pump(const Duration(seconds: 5));
      expect(alert, findsNothing);

      sideload
        ..expires = DateTime(2026, 11, 10)
        ..days = 6
        ..askReminder = true
        ..isSettled = false;
      sideload.changed();
      await settle(tester);
      await tester.pump(const Duration(seconds: 5));
      expect(alert, findsNothing);

      sideload
        ..isSettled = true
        ..outcome = CheckOutcome.answered
        ..release = _release
        ..announceRelease = true;
      sideload.changed();
      await settle(tester);
      expect(find.text('签名到期前提醒你？'), findsOneWidget);
      expect(find.text('有新版本 1.3.0 (9)'), findsNothing);
    });

    testWidgets('a 检查更新 running once settled no longer holds the question', (tester) async {
      final sideload = _signed(askReminder: true, checking: true);
      await show(tester, sideload);
      await settle(tester);
      expect(find.text('签名到期前提醒你？'), findsOneWidget);
    });

    testWidgets('settled with nothing due, a later release asks nothing', (tester) async {
      final sideload = _signed();
      await show(tester, sideload);
      await settle(tester);
      sideload
        ..release = _release
        ..announceRelease = true;
      sideload.changed();
      await settle(tester);
      expect(alert, findsNothing);
    });

    testWidgets('a page over the shell holds the question until it leaves', (tester) async {
      final sideload = _signed(askReminder: true);
      await show(tester, sideload);
      unawaited(
        tester
            .state<NavigatorState>(find.byType(Navigator))
            .push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('video')))),
      );
      await tester.pumpAndSettle();
      await settle(tester);
      expect(find.byKey(const ValueKey('sideload-prompt-reminder'), skipOffstage: false), findsNothing);

      tester.state<NavigatorState>(find.byType(Navigator)).pop();
      await tester.pumpAndSettle();
      await settle(tester);
      expect(find.text('签名到期前提醒你？'), findsOneWidget);
    });

    testWidgets('an install that isn\'t sideloaded is never asked', (tester) async {
      final sideload = TestSideload(askReminder: true, announceRelease: true, release: _release);
      await show(tester, sideload);
      sideload.changed();
      await settle(tester);
      await _openNotes(tester, sideload);
      expect(alert, findsNothing);
    });
  });

  group('a newer release goes where it installs', () {
    late MemorySink logs;

    setUp(() {
      logs = MemorySink();
      Logger.shared.add(logs);
    });
    tearDown(() => Logger.shared.remove(logs));

    List<Map<String, Object?>> handOffs() => [
      for (final event in logs.events.where((event) => event.msg == 'sideload update opened'))
        event.f.map((key, value) => MapEntry(key, value.toJson())),
    ];

    /// Brings up [from]'s way to the release with [links] answering, and presses it: 设置's 检查更新 reading 有新版本,
    /// or the change list's pink button, 更新 with a signer on the phone and 下载 without.
    Future<void> update(WidgetTester tester, UpdateFrom from, _Links links) async {
      switch (from) {
        case UpdateFrom.settings:
          await _showSettings(tester, _signed(release: _release), links);
          await _tapRow(tester, 'settings-update');
        case UpdateFrom.alert:
          final sideload = _signed(release: _release, announceRelease: true);
          await _showShell(tester, sideload, links);
          await _settle(tester);
          await _openNotes(tester, sideload);
          final any = SourceApp.values.any((app) => links.installed.contains(app.addSource));
          await tester.tap(_confirmButton(any ? '更新' : '下载'));
          await tester.pumpAndSettle();
      }
    }

    /// Ends the run, so the next is a launch of its own.
    Future<void> again(WidgetTester tester) => tester.pumpWidget(const SizedBox());

    for (final from in UpdateFrom.values) {
      testWidgets('${from.name}: no signer on the phone opens the release page', (tester) async {
        final links = _Links();
        await update(tester, from, links);
        expect(links.asked.toSet(), {sideStoreAddSource, altStoreAddSource, featherAddSource});
        expect(links.opened, [_release.page]);
        expect(_choiceBox, findsNothing);
        expect(handOffs(), [
          {'to': 'github', 'from': from.name},
        ]);
      });

      testWidgets('${from.name}: the one signer on the phone opens its own add-source link, logged without it', (
        tester,
      ) async {
        for (final app in SourceApp.values) {
          final links = _Links(installed: {app.addSource});
          await update(tester, from, links);
          expect(links.opened, [app.addSource], reason: app.label);
          expect(_choiceBox, findsNothing);
          await again(tester);
        }
        expect(handOffs(), [
          for (final to in ['sidestore', 'altstore', 'feather']) {'to': to, 'from': from.name},
        ]);
        final logged = logs.events.map((event) => event.encode()).join();
        expect(logged, isNot(contains('://')));
        expect(logged, isNot(contains('source.json')));
      });

      for (final apps in [
        [SourceApp.sideStore, SourceApp.feather],
        SourceApp.values,
      ]) {
        testWidgets('${from.name}: ${apps.length} signers ask 在哪里更新, and each row opens its link and closes it', (
          tester,
        ) async {
          final rows = [for (final app in apps) app.label, 'GitHub 下载'];
          final targets = [for (final app in apps) app.addSource, _release.page];
          for (final (index, row) in rows.indexed) {
            final links = _Links(installed: {for (final app in apps) app.addSource});
            await update(tester, from, links);
            expect(links.opened, isEmpty);
            expect(_choiceTexts(tester), ['在哪里更新', ...rows, '取消']);
            await tester.tap(_choice(row));
            await tester.pumpAndSettle();
            expect(links.opened, [targets[index]], reason: row);
            expect(_choiceBox, findsNothing);
            await again(tester);
          }
          expect(handOffs(), [
            for (final app in apps) {'to': app.name.toLowerCase(), 'from': from.name},
            {'to': 'github', 'from': from.name},
          ]);
        });
      }

      testWidgets('${from.name}: 在哪里更新\'s 取消 and back close it, opening nothing', (tester) async {
        final installed = {sideStoreAddSource, altStoreAddSource};
        var links = _Links(installed: installed);
        await update(tester, from, links);
        await tester.tap(_choice('取消'));
        await tester.pumpAndSettle();
        expect(_choiceBox, findsNothing);
        await again(tester);

        links = _Links(installed: installed);
        await update(tester, from, links);
        await tester.state<NavigatorState>(find.byType(Navigator)).maybePop();
        await tester.pumpAndSettle();
        expect(_choiceBox, findsNothing);
        expect(find.byType(SettingsPage), from == UpdateFrom.settings ? findsOneWidget : findsNothing);
        expect(links.opened, isEmpty);
        expect(handOffs(), isEmpty);
      });

      testWidgets('${from.name}: a signer\'s link that doesn\'t open falls back to the release page', (tester) async {
        for (final links in [
          _Links(installed: {featherAddSource}, refused: {featherAddSource}),
          _Links(installed: {featherAddSource}, throwing: {featherAddSource}),
        ]) {
          await update(tester, from, links);
          expect(links.opened, [featherAddSource, _release.page]);
          await again(tester);
        }

        final links = _Links(installed: {sideStoreAddSource, altStoreAddSource}, refused: {sideStoreAddSource});
        await update(tester, from, links);
        await tester.tap(_choice('SideStore'));
        await tester.pumpAndSettle();
        expect(links.opened, [sideStoreAddSource, _release.page]);
        expect(find.text('打不开链接'), findsNothing);
        expect(handOffs(), [
          for (var i = 0; i < 3; i++) {'to': 'github', 'from': from.name},
        ]);
      });

      testWidgets('${from.name}: the release page refused too toasts 打不开链接', (tester) async {
        final links = _Links(installed: {altStoreAddSource})..opens = false;
        await update(tester, from, links);
        expect(links.opened, [altStoreAddSource, _release.page]);
        expect(find.text('打不开链接'), findsOneWidget);
        expect(handOffs(), isEmpty);
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
      });
    }

    testWidgets('alert: the button reads 下载 with no signer on the phone, 更新 with one or more; 稍后 opens nothing', (
      tester,
    ) async {
      for (final (installed, label) in [
        (<Uri>{}, '下载'),
        ({altStoreAddSource}, '更新'),
        ({sideStoreAddSource, featherAddSource}, '更新'),
        ({sideStoreAddSource, altStoreAddSource, featherAddSource}, '更新'),
      ]) {
        final links = _Links(installed: installed);
        final sideload = _signed(release: _release, announceRelease: true);
        await _showShell(tester, sideload, links);
        await _settle(tester);
        await _openNotes(tester, sideload);
        expect(links.asked.toSet(), {sideStoreAddSource, altStoreAddSource, featherAddSource});
        expect(_confirmButton(label), findsOneWidget, reason: '$installed');
        expect(_confirmButton(label == '更新' ? '下载' : '更新'), findsNothing);
        await tester.tap(_confirmButton('稍后'));
        await tester.pumpAndSettle();
        expect(links.opened, isEmpty);
        expect(_choiceBox, findsNothing);
        await again(tester);
      }
    });

    testWidgets('alert: 在哪里更新 comes up once the alert has closed', (tester) async {
      final links = _Links(installed: {sideStoreAddSource, featherAddSource});
      final sideload = _signed(release: _release, announceRelease: true);
      await _showShell(tester, sideload, links);
      await _settle(tester);
      await _openNotes(tester, sideload);
      await tester.tap(_confirmButton('更新'));
      await tester.pump();
      await tester.pump(SettingsTheme.confirmOut ~/ 2);
      expect(find.byKey(const ValueKey('settings-confirm')), findsOneWidget);
      expect(_choiceBox, findsNothing);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('settings-confirm')), findsNothing);
      expect(_choiceBox, findsOneWidget);
      expect(sideload.calls, isEmpty, reason: 'the banner stays until the update is in');
      expect(find.text('shell'), findsOneWidget);
    });
  });

  testWidgets("首页's release banner opens the change list over the shell's pages and bar; 稍后 keeps the banner", (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(440, 956)
      ..devicePixelRatio = 1
      ..padding = const FakeViewPadding(bottom: 34)
      ..viewPadding = const FakeViewPadding(bottom: 34);
    addTearDown(tester.view.reset);
    // The change list asks url_launcher which signers are there; no signer answers, as on Windows.
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, (call) async => false);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, null));
    final http = FeedHttp()..pages[1] = [for (var i = 0; i < 6; i++) feedItem('BV1s$i')];
    final logger = Logger(session: 'test');
    final environment = await AppEnvironment.load(
      keychain: FakeKeychain(const StoredCookies(Canned.cookies)),
      http: http,
      logger: logger,
    );
    final playback = AppPlayback(() => throw StateError('no playback here'));
    addTearDown(playback.dispose);
    final sideload = _signed(release: _release, announceRelease: true);
    final services = AppServices(
      environment: environment,
      playback: playback,
      recents: await RecentStore.load(null, logger: logger),
      loginGate: home.FakeLoginGate(),
      sideload: sideload,
    );
    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [pageRoutes],
        builder: (context, child) => AppScope(services: services, child: child!),
        home: const MainShell(),
      ),
    );
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byKey(const ValueKey('sideload-prompt-release')), findsNothing, reason: 'nothing at launch');
    expect(find.byKey(const ValueKey('release-banner')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('release-banner-action')));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byKey(const ValueKey('sideload-prompt-release')), findsOneWidget);
    final bar = tester.getRect(find.byKey(const ValueKey('home-tab-home')));
    expect(tester.getRect(find.byKey(const ValueKey('settings-confirm-dim'))).contains(bar.center), isTrue);
    await tester.tap(_confirmButton('稍后'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(sideload.calls, isEmpty);
    expect(find.byKey(const ValueKey('settings-confirm')), findsNothing);
    expect(find.byKey(const ValueKey('release-banner')), findsOneWidget);
  });

  group('SettingsConfirm\'s cancel label', () {
    Future<void> show(WidgetTester tester, Widget confirm) =>
        tester.pumpWidget(Directionality(textDirection: TextDirection.ltr, child: confirm));

    testWidgets('is 取消 unless given, on the button and the dim', (tester) async {
      final semantics = tester.ensureSemantics();
      var cancels = 0;
      await show(tester, SettingsConfirm(title: '清除日志？', action: '清除', onConfirm: () {}, onCancel: () => cancels++));
      expect(_confirmButton('取消'), findsOneWidget);
      expect(_confirmButton('清除'), findsOneWidget);
      expect(find.semantics.byLabel('取消'), findsExactly(2));
      await tester.tap(_confirmButton('取消'));
      expect(cancels, 1);
      final cancel = tester.widget<Text>(find.descendant(of: _confirmButton('取消'), matching: find.text('取消')));
      expect(cancel.style!.color, SettingsTheme.confirmCancel);
      semantics.dispose();
    });

    testWidgets('a given label takes 取消\'s place', (tester) async {
      var cancels = 0;
      await show(
        tester,
        SettingsConfirm(title: '有新版本', action: '下载', onConfirm: () {}, cancel: '稍后', onCancel: () => cancels++),
      );
      expect(_confirmButton('取消'), findsNothing);
      await tester.tap(_confirmButton('稍后'));
      await tester.tapAt(const Offset(5, 5));
      expect(cancels, 2);
    });
  });
}

import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/shared.dart' show ManualClock;
import 'package:bilifast/account/keychain_store.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/device/network_monitor.dart';
import 'package:bilifast/home/recent_store.dart';
import 'package:bilifast/playback/playback_controller.dart';
import 'package:bilifast/video/fake_page_api.dart';
import 'package:bilifast/video/page_session.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:flutter_test/flutter_test.dart';

import '../account/fake_web_cookies.dart';
import '../app/fake_keychain.dart';
import '../playback/fakes.dart';
import '../support/fake_player.dart';

const _bv = 'BV1GJ411x7h7';
const _cid = 137649199;
const _aid = 80433022;
const _watchLaterPath = '/x/v2/history/toview/add';
const _shotPath = '/x/player/videoshot';
const _infoPath = '/x/player/wbi/v2';

final class _Network implements NetworkMonitor {
  @override
  Stream<bool> get changes => const Stream.empty();
}

/// A transport error whose text ends with the request's address, as an HTTP client's does.
final class _AddressError implements Exception {
  _AddressError([this.path = _watchLaterPath]);

  final String path;

  @override
  String toString() => 'Connection closed: https://example.invalid$path';
}

/// The video page's ⋮ 稍后再看 goes through the app's page API, as every other 稍后再看 does, so `--fake-account` on the
/// PC answers it from its fake instead of the read-only client refusing it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late CannedHttp http;
  late FakePageApi api;
  late PlaybackController controller;
  late PagePlayerSession session;
  late Set<String> refused;
  late MemorySink logs;

  setUp(() async {
    http = Canned.http()
      ..routes[_watchLaterPath] = (200, '{"code":0,"message":"0"}')
      ..errors[_shotPath] = _AddressError(_shotPath)
      ..errors[_infoPath] = _AddressError(_infoPath);
    refused = {};
    logs = MemorySink();
    Logger.shared.add(logs);
    addTearDown(() => Logger.shared.remove(logs));
    api = FakePageApi();
    final logger = Logger(session: 'test');
    final environment = await AppEnvironment.load(
      keychain: FakeKeychain(const StoredCookies(Canned.cookies)),
      http: http,
      webCookies: FakeWebCookies(),
      logger: logger,
    );
    await environment.refreshAccount();
    final now = DateTime.fromMillisecondsSinceEpoch((Canned.deadline - 1000) * 1000);
    controller = PlaybackController(
      client: environment.client,
      engine: FakeEngine(),
      player: RefusingPlayer(FakePlayer(), refused),
      clock: ManualClock(10000).clock,
      now: () => now,
      startTimer: FakeTimers().start,
      logger: logger,
    );
    final network = _Network();
    final services = AppServices(
      environment: environment,
      playback: AppPlayback(() => Completer<PlaybackController>().future, network: network),
      recents: await RecentStore.load(null, logger: logger),
      pageApi: api,
      network: network,
    );
    session = createPageSession(
      controller: controller,
      services: services,
      open: (bvid, {cid, followed = false}) {},
      requestLogin: () {},
      prefs: PlayerPrefs.memory(),
    ) as PagePlayerSession;
    addTearDown(() {
      session.dispose();
      controller.dispose();
      services.playback.dispose();
      services.dispose();
    });
    await controller.openVideo(_bv, cid: _cid);
    await settle();
  });

  test('稍后再看 is sent through the page API and says it was added', () async {
    final result = await session.watchLater();
    expect((result.message, result.ok), ('已添加至稍后再看', true));
    expect(api.calls, ['addToWatchLater aid=$_aid']);
    expect(http.to(_watchLaterPath), isEmpty);
  });

  test("a failed 稍后再看 logs the error's type, never its text, which can carry the request's address", () async {
    api.failures['addToWatchLater'] = _AddressError();
    final result = await session.watchLater();
    expect(result.ok, isFalse);
    final failed = logs.events.singleWhere((event) => event.msg == 'watch later failed');
    expect(failed.f['error'], const LogString('_AddressError'));
    expect(failed.encode(), isNot(contains('example.invalid')));
  });

  test('a 稍后再看 refused by risk control logs its code', () async {
    api.failures['addToWatchLater'] = const BiliError.api(code: -352, message: '风控校验失败');
    final result = await session.watchLater();
    expect(result.ok, isFalse);
    final failed = logs.events.singleWhere((event) => event.msg == 'watch later failed');
    expect(failed.f['error'], const LogString('BiliAPIError'));
    expect(failed.f['code']?.toJson(), -352);
  });

  test("the seek frames and player info that fail log the error's type, never its text", () async {
    session.wantSeekFrames();
    await settle();
    for (final name in ['seek frames failed', 'player info failed']) {
      final failed = logs.events.singleWhere((event) => event.msg == name);
      expect(failed.f['bvid'], const LogString(_bv), reason: name);
      expect(failed.f['cid']?.toJson(), _cid, reason: name);
      expect(failed.f['error'], const LogString('BiliNetworkError'), reason: name);
      expect(failed.encode(), isNot(contains('example.invalid')), reason: name);
    }
  });

  test("a refused seek or setting logs the error's type, never its text", () async {
    refused.addAll({'seek', 'mirrored'});
    await session.replay();
    await settle();
    expect(await session.setMirrored(true), '切换镜像失败');
    final failures = [
      for (final event in logs.events)
        if (event.msg == 'seek failed' || event.msg == 'mirror failed') event.f['error'],
    ];
    expect(failures, const [LogString('StateError'), LogString('StateError')]);
  });
}

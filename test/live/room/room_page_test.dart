import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bilifast/app/app_environment.dart';
import 'package:bilifast/app/app_scope.dart';
import 'package:bilifast/app/route_observer.dart';
import 'package:bilifast/live/danmaku/live_send_input.dart';
import 'package:bilifast/live/fake_live_api.dart';
import 'package:bilifast/live/live_login.dart';
import 'package:bilifast/live/player/live_player_panels.dart';
import 'package:bilifast/live/player/live_player_view.dart';
import 'package:bilifast/live/rank/live_rank_sheet.dart';
import 'package:bilifast/live/room/live_overlays.dart';
import 'package:bilifast/live/room/live_room_model.dart';
import 'package:bilifast/live/room/live_room_page.dart';
import 'package:bilifast/live/room/room_header.dart';
import 'package:bilifast/live/room/room_more_sheet.dart';
import 'package:bilifast/live/room/superchat/room_superchat.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:bilifast/live/danmaku/live_danmaku_layer.dart';
import 'package:bilifast/live/room/live_chat_item.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show debugOnProfilePaint;
import 'package:flutter_test/flutter_test.dart';

import '../../home/fake_login_gate.dart';
import '../../playback/fakes.dart' show Canned, CannedHttp;
import 'room_support.dart';

void main() {
  late FakeLoginGate gate;

  setUp(() => gate = FakeLoginGate());

  Finder key(String name) => find.byKey(ValueKey(name));
  Finder toast(String text) => find.descendant(of: key('toast'), matching: find.text(text));

  testWidgets('opening starts the model shown and the player; leaving disposes the player', (tester) async {
    final harness = await pumpRoom(tester, await roomServices(gate: gate));
    final model = harness.model!;
    expect(model.shown, [true]);
    expect(model.starts, 1);
    expect(harness.controller!.starts, 1);

    await tester.tap(key('live-room-back'));
    await settle(tester);
    expect(find.byType(LiveRoomPage), findsNothing);
    expect(harness.controller!.disposed, isTrue);
  });

  testWidgets('with the real model on FakeLiveApi the room draws the entry at once', (tester) async {
    await pumpRoom(tester, await roomServices(gate: gate), realModel: true);
    expect(find.text('入口主播'), findsOneWidget);
    expect(key('live-room-page'), findsOneWidget);
  });

  testWidgets("207's places: the capsule 7 under the safe area, the chips 52, the 16:9 box 138, the bar on the inset", (
    tester,
  ) async {
    await pumpRoom(tester, await roomServices(gate: gate));
    final capsule = tester.getRect(key('live-anchor'));
    expect(capsule.top, 69);
    expect(capsule.height, 36);
    expect(capsule.left, moreOrLessEquals(LiveRoomTheme.capsuleLeft));
    expect(tester.getRect(key('live-chip-0')).top, moreOrLessEquals(114));
    final box = tester.getRect(find.byType(LivePlayerView));
    expect((box.left, box.width), (0, 440));
    expect(box.height, moreOrLessEquals(247.5));
    expect(box.top, moreOrLessEquals(599.5 / 3), reason: '207: the box ends 1342 px down');
    expect(tester.widget<LivePlayerView>(find.byType(LivePlayerView)).fullScreen, isFalse);
    final more = tester.getRect(key('live-bar-more'));
    expect(more, const Rect.fromLTWH(12, 886, 36, 36));
    final chat = tester.getRect(key('live-chat'));
    expect(chat.top, moreOrLessEquals(1342 / 3));
    expect(chat.bottom, 886 - LiveRoomTheme.chatBottomGap);
  });

  testWidgets('the header: name, 点赞, 关注, the faces and the count; the faces open 高能榜', (tester) async {
    final harness = await pumpRoom(tester, await roomServices(gate: gate));
    expect(find.text('测试主播'), findsOneWidget);
    expect(find.text('12.4万点赞'), findsOneWidget);
    expect(key('live-follow'), findsOneWidget);
    expect(key('live-anchor-verified'), findsOneWidget);
    expect(find.text('9349'), findsOneWidget);
    for (var i = 0; i < 3; i++) {
      expect(key('live-top-face-$i'), findsOneWidget);
    }
    expect(
      tester.getRect(key('live-top-face-1')).left - tester.getRect(key('live-top-face-0')).left,
      moreOrLessEquals(LiveRoomTheme.topFaceStep),
    );

    harness.model!.online = 12345;
    harness.model!.info = roomInfo();
    await settle(tester);
    expect(find.text('1万+'), findsOneWidget);

    await tester.tap(key('live-top-faces'));
    await settle(tester);
    expect(find.byType(LiveRankSheet), findsOneWidget);
    expect(tester.widget<LiveRankSheet>(find.byType(LiveRankSheet)).landscape, isFalse);
  });

  testWidgets('关注 follows and goes; followed rooms show none', (tester) async {
    final harness = await pumpRoom(tester, await roomServices(gate: gate));
    await tester.tap(key('live-follow'));
    await settle(tester);
    expect(harness.model!.follows, [true]);
    expect(key('live-follow'), findsNothing);
    expect(gate.requests, 0);
  });

  testWidgets('logged out, 关注 opens the login page and follows nothing', (tester) async {
    final harness = await pumpRoom(tester, await roomServices(loggedIn: false, gate: gate));
    await tester.tap(key('live-follow'));
    await settle(tester);
    expect(gate.requests, 1);
    expect(harness.model!.follows, isEmpty);
  });

  testWidgets('logged out, a login on the login page follows nothing; nor does the bar input open', (tester) async {
    gate.answer = true;
    final harness = await pumpRoom(tester, await roomServices(loggedIn: false, gate: gate));
    await tester.tap(key('live-follow'));
    await settle(tester);
    expect(gate.requests, 1);
    expect(harness.model!.follows, isEmpty);

    await tester.tap(key('live-bar-input'));
    await settle(tester);
    expect(gate.requests, 2);
    expect(find.byType(LiveSendInput), findsNothing);
  });

  testWidgets('a -101 from Bilibili logged in on the login page is not sent again', (tester) async {
    gate.answer = true;
    final model = TestRoomModel(info: roomInfo())..followError = const BiliAPIError(code: -101, message: '账号未登录');
    await pumpRoom(tester, await roomServices(gate: gate), model: model);
    await tester.tap(key('live-follow'));
    await settle(tester);
    expect(gate.requests, 1);
    expect(model.follows, [true]);
  });

  testWidgets('a 关注 Bilibili answers with a login request opens the login page; another failure toasts', (
    tester,
  ) async {
    final model = TestRoomModel(info: roomInfo())..followError = const BiliAPIError(code: -101, message: '账号未登录');
    await pumpRoom(tester, await roomServices(gate: gate), model: model);
    await tester.tap(key('live-follow'));
    await settle(tester);
    expect(gate.requests, 1);

    model.followError = const BiliAPIError(code: 22001, message: '不能关注自己');
    await tester.tap(key('live-follow'));
    await settle(tester);
    expect(find.text('不能关注自己'), findsOneWidget);
    await toastGone(tester);
  });

  testWidgets("关注 shares the app's book: it starts from it, writes to it, and follows a change made elsewhere", (
    tester,
  ) async {
    final services = await roomServices(
      gate: gate,
      liveApi: FakeLiveApi(rooms: {roomEntry.roomId: roomInfo()}),
    );
    services.follows.changed(roomEntry.uid, following: true);
    await pumpRoom(tester, services, realModel: true);
    expect(key('live-follow'), findsNothing, reason: 'followed elsewhere, though the info says not');

    services.follows.changed(roomEntry.uid, following: false);
    await settle(tester);
    expect(key('live-follow'), findsOneWidget);

    await tester.tap(key('live-follow'));
    await settle(tester);
    expect(key('live-follow'), findsNothing);
    expect(services.follows.last, (mid: roomEntry.uid, following: true));
  });

  group('an account still unknown', () {
    const checkFailed = '账号确认失败，请稍后重试';
    late CannedHttp http;
    late AppServices services;

    Future<RoomHarness> open(WidgetTester tester, {bool loggedIn = true, bool landscape = false}) async {
      http = Canned.http(loggedIn: loggedIn);
      services = await roomServices(gate: gate, http: http, checkAccount: false);
      final environment = services.environment;
      final model = TestRoomModel(info: roomInfo(), loggedIn: () => environment.account is LoggedIn);
      final harness = await pumpRoom(tester, services, model: model, landscape: landscape);
      expect(services.environment.account, isA<AccountUnknown>());
      return harness;
    }

    /// Asks as a control in the room does; the answer lands in the list once it comes.
    List<bool> ask(WidgetTester tester) {
      final answers = <bool>[];
      unawaited(tester.widget<LiveLoginScope>(find.byType(LiveLoginScope)).request().then(answers.add));
      return answers;
    }

    testWidgets('is checked again first; found logged in, nothing shows and the 关注 goes out once', (tester) async {
      final harness = await open(tester, landscape: true);
      harness.controller!.full = true;
      await tester.tap(key('live-follow'));
      await settle(tester);
      expect(services.environment.account, isA<LoggedIn>());
      expect(harness.model!.follows, [true]);
      expect(gate.requests, 0);
      expect(harness.controller!.fullScreenAsks, isEmpty, reason: 'nothing turns upright');
      expect(find.text(checkFailed), findsNothing);
    });

    testWidgets('found logged in, the 关注 tap that asked still follows, on the real model', (tester) async {
      final api = FakeLiveApi(rooms: {roomEntry.roomId: roomInfo()});
      services = await roomServices(gate: gate, http: Canned.http(), checkAccount: false, liveApi: api);
      await pumpRoom(tester, services, realModel: true);
      expect(services.environment.account, isA<AccountUnknown>());
      await tester.tap(key('live-follow'));
      await settle(tester);
      expect(services.environment.account, isA<LoggedIn>());
      expect(gate.requests, 0);
      expect(api.calls.where((call) => call.startsWith('follow')), ['follow ${roomEntry.uid} on=true']);
      expect(key('live-follow'), findsNothing);
    });

    testWidgets('found logged in, the double tap that asked still likes once, on the real model', (tester) async {
      final api = FakeLiveApi(rooms: {roomEntry.roomId: roomInfo()});
      services = await roomServices(gate: gate, http: Canned.http(), checkAccount: false, liveApi: api);
      await pumpRoom(tester, services, realModel: true);
      expect(services.environment.account, isA<AccountUnknown>());
      final box = tester.getCenter(key('live-box-gestures'));
      await tester.tapAt(box);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tapAt(box);
      await settle(tester, 30);
      expect(services.environment.account, isA<LoggedIn>());
      expect(gate.requests, 0);
      expect(api.calls.where((call) => call.startsWith('like')), ['like ${roomEntry.roomId} clicks=1']);
    });

    testWidgets('a room popped while it is checked shows no login page as it slides out', (tester) async {
      await open(tester, loggedIn: false);
      final check = http.gates[Canned.navPath] = Completer<void>();
      final answers = ask(tester);
      await tester.pump();
      unawaited(tester.binding.handlePopRoute());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      check.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(LiveRoomPage), findsOneWidget, reason: 'still sliding out');
      expect(services.environment.account, isA<LoginExpired>());
      await settle(tester);
      expect(find.byType(LiveRoomPage), findsNothing);
      expect(answers, [false]);
      expect(gate.requests, 0);
    });

    testWidgets('a check that fails again says so instead of offering a second login', (tester) async {
      await open(tester);
      http.routes.remove(Canned.navPath);
      await tester.tap(key('live-follow'));
      await settle(tester);
      expect(gate.requests, 0);
      expect(toast(checkFailed), findsOneWidget);
      await toastGone(tester);

      final answers = ask(tester);
      await settle(tester);
      expect(answers, [false]);
      expect(gate.requests, 0);
      await toastGone(tester);
    });

    testWidgets('found logged out, 关注 goes on to the login page', (tester) async {
      await open(tester, loggedIn: false);
      await tester.tap(key('live-follow'));
      await settle(tester);
      expect(services.environment.account, isA<LoginExpired>());
      expect(gate.requests, 1);
    });

    testWidgets('found logged out, a login on the login page answers no and the 关注 is not sent', (tester) async {
      final harness = await open(tester, loggedIn: false);
      gate.answer = true;
      await tester.tap(key('live-follow'));
      await settle(tester);
      expect(gate.requests, 1);
      expect(harness.model!.follows, isEmpty);

      final answers = ask(tester);
      await settle(tester);
      expect(gate.requests, 2);
      expect(answers, [false]);
    });

    testWidgets('a page over the room while it is checked: no login page and no toast', (tester) async {
      final harness = await open(tester);
      final check = http.gates[Canned.navPath] = Completer<void>();
      final answers = ask(tester);
      await tester.pump();
      harness.navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const SizedBox.expand()));
      await settle(tester);
      http.routes.remove(Canned.navPath);
      check.complete();
      await settle(tester);
      expect(answers, [false]);
      expect(gate.requests, 0);
      expect(find.text(checkFailed), findsNothing);
    });

    testWidgets('a room left while it is checked asks nothing more', (tester) async {
      await open(tester);
      final check = http.gates[Canned.navPath] = Completer<void>();
      final answers = ask(tester);
      await tester.pump();
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(LiveRoomPage), findsNothing);
      http.routes.remove(Canned.navPath);
      check.complete();
      await settle(tester);
      expect(answers, [false]);
      expect(gate.requests, 0);
      expect(find.text(checkFailed), findsNothing);
    });
  });

  testWidgets('the rank chips and 更多直播 toast 暂未开放', (tester) async {
    await pumpRoom(tester, await roomServices(gate: gate));
    expect(find.text('热门榜'), findsOneWidget);
    expect(find.text('网游人气第 28'), findsOneWidget);
    await tester.tap(key('live-chip-0'));
    await settle(tester);
    expect(find.text('暂未开放'), findsOneWidget);
    await toastGone(tester);
    await tester.tap(key('live-more-rooms'));
    await settle(tester);
    expect(find.text('暂未开放'), findsOneWidget);
    await toastGone(tester);
  });

  testWidgets('the bar: the input and its emote open the 弹幕 input; the gift and + toast', (tester) async {
    await pumpRoom(tester, await roomServices(gate: gate));
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.tap(key('live-bar-input'));
    await settle(tester);
    expect(find.byType(LiveSendInput), findsOneWidget);
    expect(tester.widget<LiveSendInput>(find.byType(LiveSendInput)).landscape, isFalse);
    expect(tester.getRect(find.byType(LiveSendInput)), const Rect.fromLTWH(0, 0, 440, 956), reason: 'the whole screen');
    expect(MediaQuery.viewInsetsOf(tester.element(find.byType(LiveSendInput))).bottom, 300, reason: 'the keyboard');
    tester.view.resetViewInsets();
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(LiveSendInput), findsNothing);

    await tester.tap(key('live-bar-emote'));
    await settle(tester);
    expect(find.byType(LiveSendInput), findsOneWidget);
    await tester.binding.handlePopRoute();
    await settle(tester);

    for (final button in ['live-bar-gift', 'live-bar-plus']) {
      await tester.tap(key(button));
      await settle(tester);
      expect(find.text('暂未开放'), findsOneWidget, reason: button);
      await toastGone(tester);
    }
    expect(gate.requests, 0);
  });

  testWidgets('logged out, the input opens the login page, not the 弹幕 input', (tester) async {
    await pumpRoom(tester, await roomServices(loggedIn: false, gate: gate));
    await tester.tap(key('live-bar-input'));
    await settle(tester);
    expect(gate.requests, 1);
    expect(find.byType(LiveSendInput), findsNothing);
    expect(find.text('请先登录'), findsNothing);
  });

  group('221', () {
    Future<RoomHarness> openMore(WidgetTester tester) async {
      final harness = await pumpRoom(tester, await roomServices(gate: gate));
      await tester.tap(key('live-bar-more'));
      await settle(tester);
      expect(key('live-more-sheet'), findsOneWidget);
      return harness;
    }

    testWidgets('the sheet from 662 down; the targets and settings in 64 slots from 12', (tester) async {
      await openMore(tester);
      expect(tester.getRect(key('live-more-sheet')).top, 662);
      expect(find.text('分享'), findsOneWidget);
      expect(tester.getRect(key('live-share-facebook')).left, 12);
      expect(tester.getRect(key('live-share-x')).left, 76);
      expect(tester.getRect(key('live-more-pictureInPicture')).left, 12);
      for (final label in ['Facebook', 'X', 'WhatsApp', '微信', '朋友圈', '小窗播放', '播放设置', '助TA必火', '弹幕设置', '画质']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
    });

    testWidgets('a share target closes the sheet and shares the room', (tester) async {
      final harness = await openMore(tester);
      await tester.tap(key('live-share-weChat'));
      await settle(tester);
      expect(harness.controller!.shares, 1);
      expect(key('live-more-sheet'), findsNothing);
    });

    testWidgets('小窗播放 closes the sheet and starts the small window', (tester) async {
      final harness = await openMore(tester);
      await tester.tap(key('live-more-pictureInPicture'));
      await settle(tester);
      expect(harness.controller!.pips, 1);
      expect(key('live-more-sheet'), findsNothing);
    });

    testWidgets("弹幕设置 and 画质 open the player's portrait panels", (tester) async {
      await openMore(tester);
      await tester.tap(key('live-more-danmakuSettings'));
      await settle(tester);
      expect(key('live-more-sheet'), findsNothing);
      expect(tester.widget<LiveDanmakuSettingsPanel>(find.byType(LiveDanmakuSettingsPanel)).landscape, isFalse);
      await tester.binding.handlePopRoute();
      await settle(tester);

      await tester.tap(key('live-bar-more'));
      await settle(tester);
      await tester.tap(key('live-more-quality'));
      await settle(tester);
      expect(tester.widget<LiveQualityPicker>(find.byType(LiveQualityPicker)).landscape, isFalse);
    });

    testWidgets('every other item toasts 暂未开放 and keeps the sheet', (tester) async {
      await openMore(tester);
      for (final item in [RoomMoreItem.playSettings, RoomMoreItem.boost]) {
        await tester.tap(key('live-more-${item.name}'));
        await settle(tester);
        expect(find.text('暂未开放'), findsOneWidget, reason: item.label);
        expect(key('live-more-sheet'), findsOneWidget);
        await toastGone(tester);
      }
      await tester.drag(key('live-more-danmakuSettings'), const Offset(-400, 0));
      await settle(tester);
      await tester.tap(key('live-more-desktop'));
      await settle(tester);
      expect(find.text('暂未开放'), findsOneWidget);
      await toastGone(tester);
    });

    testWidgets('a tap above the sheet closes it', (tester) async {
      await openMore(tester);
      await tester.tapAt(const Offset(220, 300));
      await settle(tester);
      expect(key('live-more-sheet'), findsNothing);
    });
  });

  testWidgets('back closes an open overlay first, then leaves the room', (tester) async {
    await pumpRoom(tester, await roomServices(gate: gate));
    await tester.tap(key('live-bar-more'));
    await settle(tester);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(key('live-more-sheet'), findsNothing);
    expect(find.byType(LiveRoomPage), findsOneWidget);

    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.byType(LiveRoomPage), findsNothing);
  });

  testWidgets('covered by a page: the socket and the player stand down, and come back when it leaves', (tester) async {
    final harness = await pumpRoom(tester, await roomServices(gate: gate));
    harness.navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const SizedBox.expand()));
    await settle(tester);
    expect(harness.model!.shown, [true, false]);
    expect(harness.controller!.covered, [true]);

    harness.navigator.currentState!.pop();
    await settle(tester);
    expect(harness.model!.shown, [true, false, true]);
    expect(harness.controller!.covered, [true, false]);
  });

  testWidgets("the app away closes the socket and its return reopens it; the player's own rules stay", (tester) async {
    final harness = await pumpRoom(tester, await roomServices(gate: gate));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await settle(tester);
    expect(harness.model!.shown, [true, false]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(harness.model!.shown, [true, false, true]);
    expect(harness.controller!.covered, isEmpty);
  });

  testWidgets('a room that ends while watched toasts 直播已结束 once', (tester) async {
    final model = _StateModel();
    await pumpRoom(tester, await roomServices(gate: gate), model: model);
    model.go(LiveRoomState.live);
    await settle(tester);
    expect(toast('直播已结束'), findsNothing);
    model.go(LiveRoomState.ended);
    await settle(tester);
    expect(toast('直播已结束'), findsOneWidget);
    model.go(LiveRoomState.ended);
    await settle(tester);
    expect(toast('直播已结束'), findsOneWidget);
    await toastGone(tester);
    expect(toast('直播已结束'), findsNothing);
  });

  testWidgets('a room that ends while covered toasts 直播已结束 once it shows again, once', (tester) async {
    final model = _StateModel();
    final harness = await pumpRoom(tester, await roomServices(gate: gate), model: model);
    model.go(LiveRoomState.live);
    harness.navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const SizedBox.expand()));
    await settle(tester);
    model.go(LiveRoomState.ended);
    await settle(tester);
    expect(toast('直播已结束'), findsNothing);

    harness.navigator.currentState!.pop();
    await settle(tester);
    expect(toast('直播已结束'), findsOneWidget);
    await toastGone(tester);

    harness.navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const SizedBox.expand()));
    await settle(tester);
    harness.navigator.currentState!.pop();
    await settle(tester);
    expect(toast('直播已结束'), findsNothing, reason: 'that end was already said');
  });

  testWidgets('flying danmaku repaint their own layer only; with nothing flying its ticker sleeps', (tester) async {
    final model = TestRoomModel(info: roomInfo());
    model.chatList.value = const [LiveChatNotice('测试公告行')];
    await pumpRoom(tester, await roomServices(gate: gate), model: model);
    final layer = tester.state<LiveDanmakuLayerState>(find.byType(LiveDanmakuLayer));
    expect(layer.ticking, isFalse);

    final watched = {
      tester.renderObject(find.textContaining('测试公告行')),
      tester.renderObject(find.text('测试主播')),
      tester.renderObject(find.text('9349')),
    };
    final danmaku = tester.renderObject(
      find.descendant(of: find.byType(LiveDanmakuLayer), matching: find.byType(CustomPaint)).last,
    );
    var paints = 0;
    var flights = 0;
    debugOnProfilePaint = (painted) {
      if (watched.contains(painted)) paints++;
      if (identical(painted, danmaku)) flights++;
    };
    try {
      model.flyingFeed.add(LiveChatMessage(id: 'fly', user: roomUser(1), text: '飞过的弹幕', time: roomNow));
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(layer.ticking, isTrue);
      expect(flights, greaterThan(20), reason: 'the layer itself paints every frame');
      expect(paints, 0, reason: 'the chat, the header and the count were not painted again');
    } finally {
      debugOnProfilePaint = null;
    }
    await tester.pump(const Duration(seconds: 20));
    await tester.pump();
    expect(layer.ticking, isFalse, reason: 'nothing left flying');
  });

  testWidgets('a room already ended when opened toasts nothing', (tester) async {
    final model = _StateModel()..stateValue = LiveRoomState.ended;
    await pumpRoom(tester, await roomServices(gate: gate), model: model);
    model.go(LiveRoomState.ended);
    await settle(tester);
    expect(toast('直播已结束'), findsNothing);
  });

  testWidgets('a write that fails later: a login refusal opens the login, anything else toasts', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox.expand())));
    final context = tester.element(find.byType(SizedBox));
    var logins = 0;
    Future<bool> login() async {
      logins++;
      return false;
    }

    roomWriteFailed(context, const BiliAPIError(code: -101, message: '账号未登录'), login: login);
    expect(logins, 1);
    expect(find.text('账号未登录'), findsNothing);

    roomWriteFailed(context, const BiliAPIError(code: 1200000, message: '点赞太频繁了'), login: login);
    await settle(tester);
    expect(logins, 1);
    expect(find.text('点赞太频繁了'), findsOneWidget);
    await toastGone(tester);
  });

  group('the small window', () {
    late AppServices services;
    late TestRoomModel model;
    _PipController? controller;

    Future<void> open(WidgetTester tester) async {
      services = await roomServices(gate: gate);
      model = TestRoomModel(info: roomInfo());
      tester.view
        ..physicalSize = const Size(440, 956)
        ..devicePixelRatio = 1
        ..padding = const FakeViewPadding(top: 62, bottom: 34);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: services.navigator,
          navigatorObservers: [pageRoutes],
          builder: (context, page) => AppScope(services: services, child: page!),
          home: const Scaffold(body: SizedBox.expand()),
        ),
      );
      unawaited(
        services.navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => LiveRoomPage(
              entry: roomEntry,
              createModel: (_, _) => model,
              createController: (services, room) => controller = _PipController(room: room, services: services),
            ),
          ),
        ),
      );
      await settle(tester);
    }

    testWidgets('a room left while it plays is kept; the restore button brings the room back on the same player', (
      tester,
    ) async {
      await open(tester);
      final player = controller!;
      player.setPip(true);
      expect(services.pipKeeper.showing, isTrue);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(LiveRoomPage), findsNothing);
      expect(player.disposed, isFalse);
      final kept = services.pipKeeper.kept;
      expect(kept, isA<LiveRoomPlayback>());
      expect(model.shown.last, isFalse, reason: 'no socket without the room');

      (kept! as LiveRoomPlayback).restore();
      await settle(tester);
      expect(find.byType(LiveRoomPage), findsOneWidget);
      expect(tester.widget<LivePlayerView>(find.byType(LivePlayerView)).controller, same(player));
      expect(controller, same(player), reason: 'no new player made');
      expect(services.pipKeeper.kept, isNull);
      expect(model.shown.last, isTrue);

      // The window closes into the room; leaving it now frees the player.
      player.setPip(false);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(player.disposed, isTrue);
    });

    testWidgets("the small window's ✕ frees the kept room", (tester) async {
      await open(tester);
      final player = controller!;
      player.setPip(true);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(player.disposed, isFalse);

      player.setPip(false);
      await settle(tester);
      expect(services.pipKeeper.kept, isNull);
      expect(services.pipKeeper.showing, isFalse);
      expect(player.disposed, isTrue);
    });

    testWidgets('another room opening lets the kept one go', (tester) async {
      await open(tester);
      final first = controller!;
      first.setPip(true);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(first.disposed, isFalse);

      unawaited(
        services.navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => LiveRoomPage(
              entry: roomEntry,
              createModel: (_, _) => TestRoomModel(info: roomInfo()),
              createController: (services, room) => controller = _PipController(room: room, services: services),
            ),
          ),
        ),
      );
      await settle(tester);
      expect(first.disposed, isTrue);
      expect(controller, isNot(same(first)));
    });
  });

  group('a wide screen', () {
    testWidgets('lays the room out as the full-screen player with the landscape overlays', (tester) async {
      await pumpRoom(tester, await roomServices(gate: gate), landscape: true);
      expect(key('live-room-full-screen'), findsOneWidget);
      expect(find.byType(RoomHeader), findsNothing, reason: 'the full-screen player draws its own anchor');
      final view = tester.widget<LivePlayerView>(find.byType(LivePlayerView));
      expect(view.fullScreen, isTrue);
      expect(tester.getRect(find.byType(LivePlayerView)), const Rect.fromLTWH(0, 0, 956, 440));

      view.overlays.open(LiveOverlay.more);
      await settle(tester);
      expect(find.byType(LiveMorePanel), findsOneWidget);
      for (final (overlay, type) in [
        (LiveOverlay.quality, LiveQualityPicker),
        (LiveOverlay.danmakuSettings, LiveDanmakuSettingsPanel),
        (LiveOverlay.rank, LiveRankSheet),
        (LiveOverlay.send, LiveSendInput),
      ]) {
        view.overlays.open(overlay);
        await settle(tester);
        expect(find.byType(type), findsOneWidget, reason: '$overlay');
      }
      expect(tester.widget<LiveSendInput>(find.byType(LiveSendInput)).landscape, isTrue);
      expect(
        tester.getRect(find.byType(LiveSendInput)),
        const Rect.fromLTWH(0, 0, 956, 440),
        reason: 'the whole screen',
      );
    });

    testWidgets('a 关注 that wants a login turns the room upright before the login page', (tester) async {
      final model = TestRoomModel(info: roomInfo())..followError = const BiliAPIError(code: -101, message: '账号未登录');
      final harness = await pumpRoom(tester, await roomServices(gate: gate), model: model, landscape: true);
      harness.controller!.full = true;
      await tester.tap(key('live-follow'));
      await tester.pump();
      await tester.pump();
      expect(model.follows, [true]);
      expect(harness.controller!.fullScreenAsks, [false], reason: 'upright first');
      expect(gate.requests, 0, reason: 'not while the screen is still wide');

      tester.view
        ..physicalSize = const Size(440, 956)
        ..padding = const FakeViewPadding(top: 62, bottom: 34);
      await settle(tester, 20);
      expect(gate.requests, 1);
    });

    testWidgets('logged out, a login on the login page from full screen follows nothing', (tester) async {
      gate.answer = true;
      final harness = await pumpRoom(tester, await roomServices(loggedIn: false, gate: gate), landscape: true);
      harness.controller!.full = true;
      await tester.tap(key('live-follow'));
      await tester.pump();
      await tester.pump();
      expect(harness.controller!.fullScreenAsks, [false], reason: 'upright first');

      tester.view
        ..physicalSize = const Size(440, 956)
        ..padding = const FakeViewPadding(top: 62, bottom: 34);
      await settle(tester, 20);
      expect(gate.requests, 1);
      expect(harness.model!.follows, isEmpty);
    });

    testWidgets('back closes an overlay, then leaves full screen, never the page', (tester) async {
      final harness = await pumpRoom(tester, await roomServices(gate: gate), landscape: true);
      final view = tester.widget<LivePlayerView>(find.byType(LivePlayerView));
      view.overlays.open(LiveOverlay.more);
      await settle(tester);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.byType(LiveMorePanel), findsNothing);
      expect(harness.controller!.fullScreenAsks, isEmpty);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(harness.controller!.fullScreenAsks, [false]);
      expect(find.byType(LiveRoomPage), findsOneWidget);
    });

    testWidgets('an open 醒目留言 card and its sheet close on the turn, so the first back leaves full screen', (
      tester,
    ) async {
      final model = TestRoomModel(info: roomInfo());
      model.superChatList.value = [roomSuperChat(1)];
      final harness = await pumpRoom(tester, await roomServices(gate: gate), model: model);
      final overlays = tester.widget<LivePlayerView>(find.byType(LivePlayerView)).overlays..openSuperChat(1);
      await settle(tester);
      await tester.tap(key('live-sc-card-more'));
      await settle(tester);
      expect(key('live-sc-actions'), findsOneWidget);

      tester.view
        ..physicalSize = const Size(956, 440)
        ..padding = const FakeViewPadding(left: 62, right: 62, bottom: 21);
      await settle(tester);
      expect(key('live-room-full-screen'), findsOneWidget);
      expect(overlays.value, LiveOverlay.none);

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(harness.controller!.fullScreenAsks, [false]);

      tester.view
        ..physicalSize = const Size(440, 956)
        ..padding = const FakeViewPadding(top: 62, bottom: 34);
      await settle(tester);
      expect(find.byType(RoomSuperChatCard), findsNothing);
      expect(find.byType(RoomSuperChatActions), findsNothing);
    });
  });
}

/// A room whose state the test moves.
class _StateModel extends TestRoomModel {
  _StateModel() : super(info: roomInfo());

  LiveRoomState stateValue = LiveRoomState.loading;
  final ends = ValueNotifier(0);

  /// As the real model counts: an end only after live.
  void go(LiveRoomState state) {
    if (state == LiveRoomState.ended && stateValue == LiveRoomState.live) ends.value++;
    stateValue = state;
    notifyListeners();
  }

  @override
  LiveRoomState get state => stateValue;

  @override
  ValueListenable<int> get endedNotices => ends;

  @override
  void dispose() {
    ends.dispose();
    super.dispose();
  }
}

/// A player whose small window the test opens and closes.
class _PipController extends TestPlayerController {
  _PipController({required super.room, required super.services});

  bool _pip = false;

  @override
  bool get pictureInPicture => _pip;

  void setPip(bool on) {
    _pip = on;
    notifyListeners();
  }
}

import 'package:bilifast/live/player/live_player_controller.dart';
import 'package:bilifast/live/room/live_room_model.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:flutter_test/flutter_test.dart';

import 'live_player_fakes.dart';

/// A room's stream keeps the screen on while it plays or is about to, on the page shown.
void main() {
  testWidgets('held from the room\'s loading through its stream playing and buffering', (tester) async {
    final rig = await liveRig();
    await rig.controller.start();
    expect(rig.controller.phase, LivePlayerPhase.waiting);
    expect(rig.awake.on, isTrue, reason: 'it plays once the play info is in');

    rig.room.go(LiveRoomState.live, play: playAt(10000));
    await tester.pump();
    expect(rig.controller.phase, LivePlayerPhase.loading);
    expect(rig.awake.on, isTrue);

    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    rig.player.emit(const StatusChanged(PlayerStatus.buffering));
    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    await tester.pump();
    expect(rig.awake.on, isTrue);
    expect(rig.awakeSent, [true]);
  });

  testWidgets('⏸ lets go at once, ▶ holds again', (tester) async {
    final rig = await playingRig(tester);
    await rig.controller.togglePlay();
    expect(rig.awake.on, isFalse, reason: 'before the player reports its pause');
    rig.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(rig.awake.on, isFalse);

    await rig.controller.togglePlay();
    expect(rig.awake.on, isTrue);
    await tester.pump();
    expect(rig.awakeSent, [true, false, true]);
  });

  testWidgets('a pause from outside the controller lets go', (tester) async {
    final rig = await playingRig(tester);
    rig.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(rig.awake.on, isFalse);
  });

  testWidgets('covered, it lets go; shown again and playing, it holds', (tester) async {
    final rig = await playingRig(tester);
    rig.controller.setCovered(true);
    expect(rig.awake.on, isFalse);
    rig.player.emit(const StatusChanged(PlayerStatus.paused));
    expect(rig.awake.on, isFalse);

    rig.controller.setCovered(false);
    expect(rig.awake.on, isTrue, reason: 'it resumes, as it was playing');
    rig.player.emit(const StatusChanged(PlayerStatus.playing));
    await tester.pump();
    expect(rig.awakeSent, [true, false, true]);
  });

  testWidgets('a failure and the room\'s end let go', (tester) async {
    final failed = await playingRig(tester);
    failed.room.go(LiveRoomState.failed);
    await tester.pump();
    expect(failed.controller.phase, LivePlayerPhase.failed);
    expect(failed.awake.on, isFalse);

    final ended = await playingRig(tester);
    ended.room.go(LiveRoomState.ended);
    await tester.pump();
    expect(ended.controller.phase, LivePlayerPhase.ended);
    expect(ended.awake.on, isFalse);
  });

  testWidgets('dispose lets go', (tester) async {
    final rig = await playingRig(tester);
    rig.controller.dispose();
    expect(rig.awake.on, isFalse);
    await tester.pump();
    expect(rig.awakeSent, [true, false]);
  });
}

/// A rig started and live at 原画, its stream playing.
Future<LiveRig> playingRig(WidgetTester tester) async {
  final rig = await liveRig();
  await rig.controller.start();
  rig.room.go(LiveRoomState.live, play: playAt(10000));
  await tester.pump();
  rig.player.emit(const StatusChanged(PlayerStatus.playing));
  await tester.pump();
  expect(rig.awake.on, isTrue);
  return rig;
}

import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bilifast/live/fake_live_api.dart';
import 'package:bilifast/live/live_entry.dart';
import 'package:bilifast/live/room/live_room_model.dart';
import 'package:bilifast/space/follow_book.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const _roomId = 7;
const _anchor = 42;

FakeLiveApi _api({bool following = false}) => FakeLiveApi(
  rooms: {_roomId: LiveRoomInfo(roomId: _roomId, uid: _anchor, title: '测试房间', following: following)},
  plays: {_roomId: const LivePlayInfo(roomId: _roomId, uid: _anchor, status: LiveStatus.offline)},
);

LiveRoomModel _room(FakeLiveApi api, FollowBook? book) => LiveRoomModel(
  api: api,
  entry: const LiveRoomEntry(roomId: _roomId, title: '卡片标题'),
  loggedIn: () => true,
  follows: book,
  logger: Logger(session: 'test')..add(MemorySink()),
);

/// Counts who listens, so a room let go is seen to stop.
class _CountingBook extends FollowBook {
  int listeners = 0;

  @override
  void addListener(VoidCallback listener) {
    listeners++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners--;
    super.removeListener(listener);
  }
}

void main() {
  test('a 关注 goes into the book once Bilibili accepts it; a refused one does not', () async {
    final book = FollowBook();
    final changes = <({int mid, bool following})>[];
    book.addListener(() => changes.add(book.last!));
    final api = _api();
    final room = _room(api, book);
    await room.start();

    final hold = api.holds['follow'] = Completer<void>();
    final follow = room.setFollowing(true);
    await Future<void>.delayed(Duration.zero);
    expect(room.following, isTrue);
    expect(changes, isEmpty, reason: 'not before the answer');
    hold.complete();
    await follow;
    expect(changes, [(mid: _anchor, following: true)]);

    api.failures['follow'] = StateError('down');
    await expectLater(room.setFollowing(false), throwsStateError);
    expect(changes, hasLength(1));
    expect(book.following(_anchor), isTrue);
    room.dispose();
  });

  test("the room starts from the book's 关注 for its anchor over the info's", () async {
    for (final (said, booked, shown) in [(false, true, true), (true, false, false), (true, null, true)]) {
      final book = FollowBook();
      if (booked != null) book.changed(_anchor, following: booked);
      book.changed(_anchor + 1, following: !said);
      final room = _room(_api(following: said), book);
      await room.start();
      expect(room.following, shown, reason: 'info $said, book $booked');
      room.dispose();
    }
  });

  test('a change for its anchor made elsewhere shows at once; another anchor\'s is left alone', () async {
    final book = FollowBook();
    final room = _room(_api(), book);
    await room.start();
    var notified = 0;
    room.addListener(() => notified++);

    book.changed(_anchor, following: true);
    expect(room.following, isTrue);
    expect(notified, 1);

    book.changed(_anchor + 1, following: false);
    expect(room.following, isTrue);
    expect(notified, 1);

    book.changed(_anchor, following: false);
    expect(room.following, isFalse);
    expect(notified, 2);
    room.dispose();
  });

  test("a change elsewhere while its own call is out: the tap stands, and a refusal then shows the book's", () async {
    final book = FollowBook();
    final api = _api();
    final room = _room(api, book);
    await room.start();

    var hold = api.holds['follow'] = Completer<void>();
    final accepted = room.setFollowing(true);
    await Future<void>.delayed(Duration.zero);
    book.changed(_anchor, following: false);
    expect(room.following, isTrue, reason: 'its own tap is still out');
    hold.complete();
    await accepted;
    expect(room.following, isTrue);
    expect(book.following(_anchor), isTrue, reason: 'accepted last, so the book takes it');

    book.changed(_anchor, following: false);
    expect(room.following, isFalse);
    hold = api.holds['follow'] = Completer<void>();
    api.failures['follow'] = StateError('down');
    final refused = room.setFollowing(true);
    await Future<void>.delayed(Duration.zero);
    book.changed(_anchor, following: true);
    hold.complete();
    await expectLater(refused, throwsStateError);
    expect(room.following, isTrue, reason: 'followed elsewhere meanwhile, not back to before the tap');
    room.dispose();
  });

  test('a room let go stops listening to the book', () async {
    final book = _CountingBook();
    final room = _room(_api(), book);
    expect(book.listeners, 1);
    await room.start();
    room.dispose();
    expect(book.listeners, 0);
    book.changed(_anchor, following: true);
  });
}

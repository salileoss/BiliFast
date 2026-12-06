import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/sideload/fake_sideload.dart';
import 'package:bilifast/sideload/sideload_links.dart';
import 'package:bilifast/sideload/sideload_model.dart';
import 'package:bilifast/sideload/sideload_store.dart';
import 'package:flutter_test/flutter_test.dart';

ReleaseInfo release(String version, int build) =>
    ReleaseInfo(version: version, build: build, page: Uri.parse(releasesPage));

/// Answers only when the test says so, counting the asks.
final class HeldFeed implements ReleaseFeed {
  var asked = 0;
  Completer<ReleaseInfo?> _answer = Completer();

  @override
  Future<ReleaseInfo?> latest() {
    asked++;
    _answer = Completer();
    return _answer.future;
  }

  void answer(ReleaseInfo? release) => _answer.complete(release);
}

final class FailingFeed implements ReleaseFeed {
  @override
  Future<ReleaseInfo?> latest() async => throw StateError('secret address');
}

/// Answers the permission ask and, while [holdSchedule], the schedule only when the test says so.
final class HeldHost implements ReminderHost {
  var holdSchedule = false;
  var allows = true;
  final calls = <String>[];
  final _permissions = <Completer<bool>>[];
  Completer<void> _scheduled = Completer();

  @override
  Future<bool> requestPermission() {
    calls.add('permission');
    final asked = Completer<bool>();
    _permissions.add(asked);
    return asked.future;
  }

  /// iOS answers every ask waiting, as its one prompt does.
  void grant(bool granted) {
    for (final asked in _permissions) {
      asked.complete(granted);
    }
    _permissions.clear();
  }

  @override
  Future<bool> schedule(DateTime at, String title, String body) async {
    calls.add('schedule');
    if (holdSchedule) {
      _scheduled = Completer();
      await _scheduled.future;
    }
    return allows;
  }

  void scheduled() => _scheduled.complete();

  @override
  Future<void> cancel() async => calls.add('cancel');
}

void main() {
  // Local times, so the calendar day is the same on any machine.
  var now = DateTime(2026, 11, 4, 9);
  late MemorySink logs;
  late Logger logger;
  late FakeReminderHost host;
  late SideloadStore store;

  setUp(() {
    now = DateTime(2026, 11, 4, 9);
    logs = MemorySink();
    logger = Logger(session: 'test')..add(logs);
    host = FakeReminderHost();
    store = SideloadStore.memory(logger: logger);
  });

  SideloadModel model({
    Duration? left = const Duration(days: 6, hours: 3),
    ReleaseFeed? feed,
    ReminderHost? reminders,
    String? version = '1.3.0',
    String? build = '7',
  }) => SideloadModel(
    source: FixedSignature(left == null ? null : SignatureInfo(expires: now.add(left).toUtc())),
    feed: feed ?? FixedReleaseFeed(null),
    reminders: reminders ?? host,
    store: store,
    version: version,
    build: build,
    now: () => now,
    logger: logger,
  );

  List<String> messages() => [for (final event in logs.events) event.msg];

  group('not sideloaded', () {
    test('none() stays empty and asks nothing', () async {
      final none = SideloadModel.none();
      await none.start();
      await none.checkNow();
      await none.answerReminder(true);
      await none.setReminder(true);
      expect(none.sideloaded, isFalse);
      expect(none.signature, isNull);
      expect(none.daysLeft, isNull);
      expect(none.newer, isNull);
      expect(none.reminderOn, isFalse);
      expect(none.shouldAskReminder, isFalse);
      expect(none.showsExpiryBanner, isFalse);
      expect(none.shouldAnnounceRelease, isFalse);
    });

    test('without a profile, no release is asked and no reminder set, even when the answers say on', () async {
      store.reminderOn = true;
      final feed = FixedReleaseFeed(release('9.0.0', 1));
      final unsigned = model(left: null, feed: feed);
      await unsigned.start();
      await unsigned.checkNow();
      expect(feed.asked, 0);
      expect(host.schedules, isEmpty);
      expect(unsigned.reminderOn, isFalse);
      expect(logs.events.single.msg, 'sideload');
      expect(logs.events.single.f['sideloaded']?.toJson(), false);
    });
  });

  group('days left', () {
    test('calendar days to the expiry date, in local time, never below 0', () async {
      Future<int?> daysFor(Duration left) async {
        final sideload = model(left: left);
        await sideload.start();
        return sideload.daysLeft;
      }

      expect(await daysFor(const Duration(hours: 30)), 1);
      expect(await daysFor(const Duration(hours: 15)), 1, reason: "tomorrow's midnight is tomorrow");
      expect(await daysFor(const Duration(hours: 10)), 0);
      expect(await daysFor(const Duration(days: 7)), 7, reason: 'a free profile signed now reads its 7 days');
      expect(await daysFor(const Duration(hours: -5)), 0);
      expect(await daysFor(const Duration(days: -3)), 0);
    });

    test("the evening before reads 1 day, as the reminder's 明天到期 says, though under 24 hours are left", () async {
      now = DateTime(2026, 11, 4, 21);
      final sideload = model(left: const Duration(hours: 23));
      await sideload.start();
      expect(sideload.signature!.expires.toLocal(), DateTime(2026, 11, 5, 20));
      expect(sideload.daysLeft, 1);
      now = DateTime(2026, 11, 5, 0, 1);
      expect(sideload.daysLeft, 0);
    });

    test('follow the clock across midnight', () async {
      final sideload = model(left: const Duration(days: 3, hours: 1));
      await sideload.start();
      expect(sideload.daysLeft, 3);
      now = DateTime(2026, 11, 4, 23, 59);
      expect(sideload.daysLeft, 3);
      now = DateTime(2026, 11, 5, 0, 1);
      expect(sideload.daysLeft, 2);
    });
  });

  group('newer', () {
    bool newer(ReleaseInfo offered, {String? version = '1.3.0', int? build = 7}) =>
        SideloadModel.isNewer(offered, version: version, build: build);

    test('the version by its numbers, then the build', () {
      expect(newer(release('1.3.0', 8)), isTrue);
      expect(newer(release('1.3.0', 7)), isFalse);
      expect(newer(release('1.3.0', 6)), isFalse);
      expect(newer(release('1.3.1', 1)), isTrue);
      expect(newer(release('1.4.0', 1)), isTrue);
      expect(newer(release('2.0.0', 1)), isTrue);
      expect(newer(release('1.2.9', 99)), isFalse);
      expect(newer(release('1.10.0', 1), version: '1.9.0'), isTrue);
      expect(newer(release('1.3', 8)), isTrue);
      expect(newer(release('1.3.0.1', 1)), isTrue);
    });

    test('an unknown or unreadable version never has a newer release; an unknown build only a higher version', () {
      expect(newer(release('9.0.0', 1), version: null), isFalse);
      expect(newer(release('9.0.0', 1), version: '1.3.0-beta'), isFalse);
      expect(newer(release('1.x', 1)), isFalse);
      expect(newer(release('1.3.0', 99), build: null), isFalse);
      expect(newer(release('1.3.1', 1), build: null), isTrue);
    });

    test("the model shows the feed's release only when it is newer than this build", () async {
      final same = model(feed: FixedReleaseFeed(release('1.3.0', 7)));
      await same.start();
      expect(same.newer, isNull);

      final ahead = model(feed: FixedReleaseFeed(release('1.3.0', 8)));
      await ahead.start();
      expect(ahead.newer?.build, 8);

      final unknown = model(feed: FixedReleaseFeed(release('1.3.0', 8)), version: null, build: null);
      await unknown.start();
      expect(unknown.newer, isNull);
    });
  });

  group('asking for releases', () {
    test('start asks once, however often it is called', () async {
      final feed = FixedReleaseFeed(release('1.3.0', 8));
      final sideload = model(feed: feed);
      await Future.wait([sideload.start(), sideload.start()]);
      await sideload.start();
      expect(feed.asked, 1);
    });

    test('checkNow asks once more, never while an ask is running, and checking shows it', () async {
      final feed = HeldFeed();
      final sideload = model(feed: feed);
      var notified = 0;
      sideload.addListener(() => notified++);

      final started = sideload.start();
      await pumpEventQueue();
      expect(feed.asked, 1);
      expect(sideload.checking, isTrue);

      final tapped = sideload.checkNow();
      await pumpEventQueue();
      expect(feed.asked, 1);

      feed.answer(release('1.3.0', 8));
      await Future.wait([started, tapped]);
      expect(sideload.checking, isFalse);
      expect(sideload.newer?.build, 8);
      expect(notified, greaterThanOrEqualTo(3));

      final again = sideload.checkNow();
      await pumpEventQueue();
      expect(feed.asked, 2);
      feed.answer(null);
      await again;
      expect(sideload.newer?.build, 8, reason: 'a failed check keeps what an earlier one found');
      expect(feed.asked, 2);
    });

    test('a failing feed is nothing, logged by type only', () async {
      final sideload = model(feed: FailingFeed());
      await sideload.start();
      expect(sideload.newer, isNull);
      expect(sideload.checking, isFalse);
      expect(sideload.lastCheck, CheckOutcome.failed);
      expect(logs.events.map((event) => event.encode()).join(), isNot(contains('secret')));
    });

    test("the last check's outcome: none before an answer, then answered or failed", () async {
      final feed = HeldFeed();
      final sideload = model(feed: feed);
      final started = sideload.start();
      await pumpEventQueue();
      expect(sideload.lastCheck, isNull);

      feed.answer(release('1.3.0', 7));
      await started;
      expect(sideload.lastCheck, CheckOutcome.answered);
      expect(sideload.newer, isNull);

      final failed = sideload.checkNow();
      await pumpEventQueue();
      expect(sideload.lastCheck, CheckOutcome.answered, reason: 'kept while the next one runs');
      feed.answer(null);
      await failed;
      expect(sideload.lastCheck, CheckOutcome.failed);

      final answered = sideload.checkNow();
      await pumpEventQueue();
      feed.answer(release('1.3.0', 8));
      await answered;
      expect(sideload.lastCheck, CheckOutcome.answered);
      expect(sideload.newer?.build, 8);
    });

    test("settled once the launch's check ends, answered or not; at once when not sideloaded", () async {
      final feed = HeldFeed();
      final sideload = model(feed: feed);
      expect(sideload.settled, isFalse);
      final started = sideload.start();
      await pumpEventQueue();
      expect(sideload.sideloaded, isTrue);
      expect(sideload.settled, isFalse, reason: 'the check is running');
      feed.answer(null);
      await started;
      expect(sideload.settled, isTrue);

      final unsigned = model(left: null);
      await unsigned.start();
      expect(unsigned.settled, isTrue);
    });

    test("the launch's check doesn't wait for iOS to take the reminder", () async {
      store
        ..reminderAnswered = true
        ..reminderOn = true;
      final held = HeldHost()..holdSchedule = true;
      final feed = FixedReleaseFeed(release('1.3.0', 8));
      final sideload = model(feed: feed, reminders: held);
      final started = sideload.start();
      await pumpEventQueue();
      expect(held.calls, ['schedule']);
      expect(feed.asked, 1);
      expect(sideload.settled, isTrue);
      expect(sideload.shouldAnnounceRelease, isTrue);
      held.scheduled();
      await started;
      expect(sideload.reminderOn, isTrue);
    });

    test('logs a sideload line with the days left and whether a release is newer', () async {
      final sideload = model(left: const Duration(days: 2, hours: 1), feed: FixedReleaseFeed(release('1.3.0', 8)));
      await sideload.start();
      final line = logs.events.singleWhere((event) => event.msg == 'sideload');
      expect(line.f.map((key, value) => MapEntry(key, value.toJson())), {
        'daysLeft': 2,
        'newer': true,
        'answered': true,
        'via': 'launch',
      });
    });
  });

  group('the reminder', () {
    test('asked on the first sideloaded launch only, until answered', () async {
      final sideload = model();
      expect(sideload.shouldAskReminder, isFalse, reason: 'not read yet');
      await sideload.start();
      expect(sideload.shouldAskReminder, isTrue);
      await sideload.answerReminder(false);
      expect(sideload.shouldAskReminder, isFalse);
      final relaunched = model();
      await relaunched.start();
      expect(relaunched.shouldAskReminder, isFalse);
    });

    test('yes: iOS is asked, and the reminder set for a day before the expiry with its texts', () async {
      final sideload = model(left: const Duration(days: 6, hours: 3));
      await sideload.start();
      await sideload.answerReminder(true);
      expect(host.permissionAsks, 1);
      expect(sideload.reminderOn, isTrue);
      expect(store.reminderOn, isTrue);
      final scheduled = host.schedules.single;
      expect(scheduled.at, sideload.signature!.expires.subtract(const Duration(hours: 24)));
      expect(scheduled.title, 'BiliFast 签名明天到期');
      expect(scheduled.body, '记得重新签名，已续签可忽略。');

      await sideload.answerReminder(true);
      expect(host.permissionAsks, 1, reason: 'never asked again');
    });

    test('yes but iOS refuses: off, nothing set, and never asked again', () async {
      host.grants = false;
      final sideload = model();
      await sideload.start();
      await sideload.answerReminder(true);
      expect(sideload.reminderOn, isFalse);
      expect(host.schedules, isEmpty);
      expect(sideload.shouldAskReminder, isFalse);
    });

    test('no: nothing asked of iOS, never asked again', () async {
      final sideload = model();
      await sideload.start();
      await sideload.answerReminder(false);
      expect(host.permissionAsks, 0);
      expect(sideload.reminderOn, isFalse);
      expect(store.reminderAnswered, isTrue);
    });

    test('on, every launch sets it again from the profile it reads', () async {
      store
        ..reminderAnswered = true
        ..reminderOn = true;
      final sideload = model(left: const Duration(days: 7));
      await sideload.start();
      expect(host.schedules.single.at, now.add(const Duration(days: 6)).toUtc());
      expect(host.permissionAsks, 0);
    });

    test('nothing is set when the day before has passed', () async {
      store.reminderOn = true;
      final sideload = model(left: const Duration(hours: 20));
      await sideload.start();
      expect(host.schedules, isEmpty);
      await sideload.setReminder(false);
      await sideload.setReminder(true);
      expect(sideload.reminderOn, isTrue);
      expect(host.schedules, isEmpty);
    });

    test("设置's switch: on asks iOS then sets it, off cancels, and a refusal answers false", () async {
      final sideload = model();
      await sideload.start();
      var notified = 0;
      sideload.addListener(() => notified++);

      expect(await sideload.setReminder(true), isTrue);
      expect(sideload.reminderOn, isTrue);
      expect(host.permissionAsks, 1);
      expect(host.schedules, hasLength(1));
      expect(sideload.shouldAskReminder, isFalse, reason: 'the switch counts as an answer');

      expect(await sideload.setReminder(false), isTrue);
      expect(sideload.reminderOn, isFalse);
      expect(host.cancels, 1);
      expect(notified, greaterThanOrEqualTo(2));

      host.grants = false;
      expect(await sideload.setReminder(true), isFalse);
      expect(sideload.reminderOn, isFalse);
      expect(store.reminderOn, isFalse);
      expect(host.schedules, hasLength(1));
    });

    test('the switch shows on while iOS is asked, and turned off meanwhile it never lands on', () async {
      final held = HeldHost();
      final sideload = model(reminders: held);
      await sideload.start();

      final turningOn = sideload.setReminder(true);
      await pumpEventQueue();
      expect(sideload.reminderOn, isTrue);
      expect(store.reminderOn, isFalse);

      expect(await sideload.setReminder(false), isTrue);
      expect(sideload.reminderOn, isFalse);
      held.grant(true);
      expect(await turningOn, isTrue, reason: 'turned off by the user, not refused: no toast');
      expect(sideload.reminderOn, isFalse);
      expect(store.reminderOn, isFalse);
      expect(held.calls, ['permission', 'cancel']);
    });

    test('on, off and on again while iOS is asked: the last answer decides', () async {
      final held = HeldHost();
      final sideload = model(reminders: held);
      await sideload.start();

      final first = sideload.setReminder(true);
      await pumpEventQueue();
      await sideload.setReminder(false);
      final second = sideload.setReminder(true);
      await pumpEventQueue();
      held.grant(true);
      await second;
      expect(await first, isTrue);
      expect(sideload.reminderOn, isTrue);
      expect(store.reminderOn, isTrue);
      expect(held.calls, ['permission', 'cancel', 'permission', 'schedule']);
    });

    test('turned off while iOS takes the reminder: cancelled again after', () async {
      final held = HeldHost()..holdSchedule = true;
      final sideload = model(reminders: held);
      await sideload.start();

      final turningOn = sideload.setReminder(true);
      await pumpEventQueue();
      held.grant(true);
      await pumpEventQueue();
      expect(held.calls, ['permission', 'schedule']);
      await sideload.setReminder(false);
      held.scheduled();
      expect(await turningOn, isTrue);
      expect(sideload.reminderOn, isFalse);
      expect(held.calls, ['permission', 'schedule', 'cancel', 'cancel']);
    });

    test('allowed, then refused by iOS as it is set: off, and the switch answers false', () async {
      final held = HeldHost()..allows = false;
      final sideload = model(reminders: held);
      await sideload.start();
      final turningOn = sideload.setReminder(true);
      await pumpEventQueue();
      held.grant(true);
      expect(await turningOn, isFalse);
      expect(sideload.reminderOn, isFalse);
      expect(store.reminderOn, isFalse);
    });

    test("on, but iOS no longer allows notifications at launch: off and saved, so 设置 tells the truth", () async {
      store
        ..reminderAnswered = true
        ..reminderOn = true;
      host.grants = false;
      final sideload = model();
      var notified = 0;
      sideload.addListener(() => notified++);
      await sideload.start();
      expect(sideload.reminderOn, isFalse);
      expect(store.reminderOn, isFalse);
      expect(store.reminderAnswered, isTrue, reason: 'not asked again at launch');
      expect(sideload.shouldAskReminder, isFalse);
      expect(notified, greaterThan(0));
      expect(logs.events.where((event) => event.msg == 'sideload reminder').single.f['allowed']?.toJson(), isFalse);
    });

    test('a failing host leaves it off, logged by type', () async {
      final sideload = SideloadModel(
        source: FixedSignature(SignatureInfo(expires: now.add(const Duration(days: 5)))),
        feed: FixedReleaseFeed(null),
        reminders: _ThrowingHost(),
        store: store,
        now: () => now,
        logger: logger,
      );
      await sideload.start();
      await sideload.answerReminder(true);
      expect(sideload.reminderOn, isFalse);
      expect(messages(), contains('sideload reminder failed'));
      expect(logs.events.map((event) => event.encode()).join(), isNot(contains('denied by test')));
    });
  });

  group('the expiry banner', () {
    test('from 24 hours before the expiry, not a minute sooner', () async {
      final near = model(left: const Duration(hours: 24, minutes: 1));
      await near.start();
      expect(near.showsExpiryBanner, isFalse);

      now = now.add(const Duration(minutes: 1));
      expect(near.showsExpiryBanner, isTrue);
      expect(SideloadModel.expiryLead, const Duration(hours: 24), reason: "the day-before notification's lead too");
    });

    test('closed, gone for this signature, on this launch and the next', () async {
      final last = model(left: const Duration(hours: 5));
      await last.start();
      expect(last.showsExpiryBanner, isTrue);
      var notified = 0;
      last.addListener(() => notified++);
      last.expiryBannerClosed();
      expect(last.showsExpiryBanner, isFalse);
      expect(notified, 1);
      expect(store.warnedFor, last.signature!.expires.toUtc().toIso8601String());

      final relaunched = model(left: const Duration(hours: 5));
      await relaunched.start();
      expect(relaunched.showsExpiryBanner, isFalse);
    });

    test('a re-sign gets a banner of its own, in its own window', () async {
      final first = model(left: const Duration(hours: 5));
      await first.start();
      first.expiryBannerClosed();

      now = DateTime(2026, 11, 10, 9);
      final resigned = model(left: const Duration(days: 7));
      await resigned.start();
      expect(resigned.showsExpiryBanner, isFalse);
      now = DateTime(2026, 11, 16, 9);
      expect(resigned.showsExpiryBanner, isTrue);
    });

    test('a lapsed signature shows it, 签名今天到期', () async {
      final lapsed = model(left: const Duration(hours: -3));
      await lapsed.start();
      expect(lapsed.showsExpiryBanner, isTrue);
      expect(lapsed.expiryBannerTitle, '签名今天到期');
    });

    test('not sideloaded, never, and closing it keeps nothing', () async {
      final unsigned = model(left: null);
      await unsigned.start();
      expect(unsigned.showsExpiryBanner, isFalse);
      unsigned.expiryBannerClosed();
      expect(store.warnedFor, isNull);
    });

    test('its words by the calendar day: 明天 the evening before, 今天 from midnight', () async {
      now = DateTime(2026, 11, 4, 21);
      final evening = model(left: const Duration(hours: 23));
      await evening.start();
      expect(evening.showsExpiryBanner, isTrue);
      expect(evening.expiryBannerTitle, '签名明天到期');
      now = DateTime(2026, 11, 5, 0, 1);
      expect(evening.expiryBannerTitle, '签名今天到期');
    });
  });

  group('the release alert', () {
    test('once per release', () async {
      final feed = HeldFeed();
      final sideload = model(feed: feed);
      final started = sideload.start();
      await pumpEventQueue();
      feed.answer(release('1.3.0', 8));
      await started;
      expect(sideload.shouldAnnounceRelease, isTrue);
      sideload.releaseAnnounced();
      expect(sideload.shouldAnnounceRelease, isFalse);
      expect(store.announced, '1.3.0-8');

      final again = sideload.checkNow();
      await pumpEventQueue();
      feed.answer(release('1.3.0', 9));
      await again;
      expect(sideload.shouldAnnounceRelease, isTrue);
    });

    test('nothing to announce without a newer release', () async {
      final sideload = model(feed: FixedReleaseFeed(release('1.3.0', 7)));
      await sideload.start();
      sideload.releaseAnnounced();
      expect(sideload.shouldAnnounceRelease, isFalse);
      expect(store.announced, isNull);
    });
  });

  group('the release banner', () {
    test('shows for a newer release until its ✕, and again for a later one', () async {
      final feed = HeldFeed();
      final sideload = model(feed: feed);
      final started = sideload.start();
      await pumpEventQueue();
      expect(sideload.showsReleaseBanner, isFalse, reason: 'no answer yet');
      feed.answer(release('1.3.0', 8));
      await started;
      expect(sideload.showsReleaseBanner, isTrue);
      sideload.releaseAnnounced();
      expect(sideload.showsReleaseBanner, isFalse);
      expect(store.announced, '1.3.0-8');

      final again = sideload.checkNow();
      await pumpEventQueue();
      feed.answer(release('1.3.1', 1));
      await again;
      expect(sideload.showsReleaseBanner, isTrue);
    });

    test('never for this build or an older one, nor when not sideloaded', () async {
      for (final offered in [release('1.3.0', 7), release('1.2.9', 50)]) {
        final sideload = model(feed: FixedReleaseFeed(offered));
        await sideload.start();
        expect(sideload.showsReleaseBanner, isFalse, reason: '${offered.version} (${offered.build})');
      }
      final unsigned = model(left: null, feed: FixedReleaseFeed(release('9.0.0', 1)));
      await unsigned.start();
      expect(unsigned.showsReleaseBanner, isFalse);
      expect(SideloadModel.none().showsReleaseBanner, isFalse);
    });

    test('closed by an earlier run, it stays closed for that release', () async {
      store.announced = '1.3.0-8';
      final sideload = model(feed: FixedReleaseFeed(release('1.3.0', 8)));
      await sideload.start();
      expect(sideload.shouldAnnounceRelease, isFalse);
      expect(sideload.showsReleaseBanner, isFalse);
    });

    test('the expiry banner goes first, and its ✕ hands the place over', () async {
      final sideload = model(left: const Duration(hours: 5), feed: FixedReleaseFeed(release('1.3.0', 8)));
      await sideload.start();
      expect(sideload.showsExpiryBanner, isTrue);
      expect(sideload.shouldAnnounceRelease, isTrue);
      expect(sideload.showsReleaseBanner, isFalse);
      var heard = 0;
      sideload.addListener(() => heard++);
      sideload.expiryBannerClosed();
      expect(heard, 1);
      expect(sideload.showsReleaseBanner, isTrue);
    });

    test("its tap is a request taken once, and only while it shows", () async {
      final sideload = model(feed: FixedReleaseFeed(release('1.3.0', 8)));
      await sideload.start();
      var heard = 0;
      sideload.addListener(() => heard++);
      sideload.requestReleaseNotes();
      expect(heard, 1);
      expect(sideload.takeReleaseNotesRequest(), isTrue);
      expect(sideload.takeReleaseNotesRequest(), isFalse);

      sideload.releaseAnnounced();
      heard = 0;
      sideload.requestReleaseNotes();
      expect(heard, 1, reason: 'a banner still drawn hears that it should go');
      expect(sideload.takeReleaseNotesRequest(), isFalse);
    });
  });

  test('a model disposed while it reads stays quiet', () async {
    final feed = HeldFeed();
    final sideload = model(feed: feed);
    final started = sideload.start();
    await pumpEventQueue();
    sideload.dispose();
    feed.answer(release('1.3.0', 8));
    await started;
  });

  group('fakeSideloadModel', () {
    test('lapses in five hours with a newer release, asks the reminder and grants it, touching nothing real', () async {
      final fakeHost = FakeReminderHost();
      final fake = fakeSideloadModel(reminders: fakeHost, now: () => now);
      await fake.start();
      expect(fake.sideloaded, isTrue);
      expect(fake.daysLeft, 0);
      expect(fake.showsExpiryBanner, isTrue);
      expect(fake.showsReleaseBanner, isFalse, reason: 'the expiry banner first');
      expect(fake.newer?.version, '1.3.0');
      expect(fake.newer?.build, 99);
      expect(fake.newer?.page, Uri.parse(releasesPage));
      expect(fake.shouldAnnounceRelease, isTrue);
      expect(fake.shouldAskReminder, isTrue);
      fake.expiryBannerClosed();
      expect(fake.showsReleaseBanner, isTrue, reason: 'then the release banner, on Windows too');

      await fake.answerReminder(true);
      expect(fake.reminderOn, isTrue);
      // The day before has already passed, so there is nothing to schedule.
      expect(fakeHost.schedules, isEmpty);

      await fake.checkNow();
      expect(fake.checking, isFalse);
    });

    test('with no arguments, as --fake-sideload builds it', () async {
      final fake = fakeSideloadModel();
      await fake.start();
      expect(fake.sideloaded, isTrue);
      expect(fake.newer, isNotNull);
    });
  });
}

final class _ThrowingHost implements ReminderHost {
  @override
  Future<bool> requestPermission() async => throw StateError('denied by test');

  @override
  Future<bool> schedule(DateTime at, String title, String body) async => throw StateError('denied by test');

  @override
  Future<void> cancel() async => throw StateError('denied by test');
}

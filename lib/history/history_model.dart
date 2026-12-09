import 'package:bili_core/api.dart';
import 'package:bili_core/devlog.dart';
import 'package:bili_core/logic.dart' show TimeFormat;
import 'package:flutter/foundation.dart';

import '../shared/paging/paged_list.dart';
import '../video/page_api.dart';
import '../video/video_route.dart';
import '../shared/request_failure.dart';

/// One day group of 历史记录: 今天, 昨天, or everything older under 更早 (the official 45-47).
@immutable
final class HistorySection {
  const HistorySection(this.title, this.items);

  final String title;
  final List<HistoryItem> items;
}

/// 历史记录: pages through the cursor, groups by day, and knows where each video resumes.
class HistoryModel {
  HistoryModel({
    required this.api,
    required bool Function() isLoggedIn,
    DateTime Function()? now,
    this.utcOffset,
    Logger? logger,
  }) : _now = now ?? DateTime.now,
       _logger = logger ?? Logger.shared {
    list = PagedList<HistoryItem>(
      name: 'history',
      fetch: (after) async {
        final page = await api.history(after: after as HistoryCursor?);
        return PageChunk(page.items, next: page.next);
      },
      idOf: (item) => item.id,
      emptyPagesAllowed: 3,
      isLoggedIn: isLoggedIn,
      logger: _logger,
    );
  }

  static const today = '今天';
  static const yesterday = '昨天';
  static const earlier = '更早';
  static const deleteFailed = '删除失败，请稍后重试';

  final PageApi api;

  /// The calendar the days are counted in; null is the device's.
  final Duration? utcOffset;
  final DateTime Function() _now;
  final Logger _logger;

  /// The rows, a page at a time; logged out it shows 登录后查看历史记录 without asking Bilibili.
  late final PagedList<HistoryItem> list;

  /// Bumped by [signOut], so a delete answering for the account that left changes nothing in the next one's list.
  int _signOuts = 0;

  List<HistorySection> get sections {
    final todayStart = _dayOf(_now());
    final yesterdayStart = todayStart.subtract(const Duration(days: 1));
    final groups = <String, List<HistoryItem>>{today: [], yesterday: [], earlier: []};
    for (final item in list.items) {
      final day = _dayOf(DateTime.fromMillisecondsSinceEpoch(item.viewAt * 1000, isUtc: true));
      final String title;
      if (!day.isBefore(todayStart)) {
        title = today;
      } else if (!day.isBefore(yesterdayStart)) {
        title = yesterday;
      } else {
        title = earlier;
      }
      groups[title]!.add(item);
    }
    return [
      for (final MapEntry(key: title, value: rows) in groups.entries)
        if (rows.isNotEmpty) HistorySection(title, rows),
    ];
  }

  /// The wall-clock day of [instant] at [utcOffset], as a UTC midnight.
  DateTime _dayOf(DateTime instant) {
    final wall = instant.toUtc().add(utcOffset ?? instant.toLocal().timeZoneOffset);
    return DateTime.utc(wall.year, wall.month, wall.day);
  }

  /// The account logged out: its rows go at once, a page still loading lands nowhere, and the 登录 holds until the
  /// next refresh.
  void signOut() {
    _signOuts++;
    list.signOut();
  }

  /// Takes [item] off at once and deletes it on the server; if that fails the row comes back in its place by the time
  /// it was watched and the words for a toast are returned (null on success). A -101 instead turns the page to its
  /// login state.
  Future<String?> delete(HistoryItem item) async {
    if (!list.items.any((row) => row.id == item.id)) return null;
    final putBack = list.remove(item.id, backAt: _byTime);
    final signOuts = _signOuts;
    try {
      await api.deleteHistory(item);
      return null;
    } catch (error) {
      _logger.warn(LogCategory.ui, 'history delete failed', failureLogFields(error));
      if (signOuts != _signOuts) return null;
      if (error is BiliError && error.needsLogin) {
        signOut();
        return null;
      }
      putBack();
      return deleteFailed;
    }
  }

  /// Newest first: before the first row watched earlier. Where it was is no guide once a pull or another put-back
  /// has moved the rows.
  static int _byTime(HistoryItem item, List<HistoryItem> rows) {
    final at = rows.indexWhere((row) => row.viewAt < item.viewAt);
    return at < 0 ? rows.length : at;
  }

  void dispose() => list.dispose();

  /// A finished video (progress -1) starts again from the beginning.
  static VideoRoute route(HistoryItem item) => VideoRoute(
    bvid: item.bvid,
    cid: item.cid == 0 ? null : item.cid,
    start: item.progress < 0 ? 0 : item.progress.toDouble(),
    title: item.title,
  );

  /// `00:02/07:27` on the cover (hours as `03:40:30`), or 已看完.
  static String progressLabel(HistoryItem item) =>
      item.progress < 0 ? '已看完' : '${_clock(item.progress)}/${_clock(item.duration)}';

  /// How much of the pink line under the cover is filled.
  static double progressFraction(HistoryItem item) {
    if (item.progress < 0) return 1;
    if (item.duration <= 0) return 0;
    return (item.progress / item.duration).clamp(0, 1).toDouble();
  }

  /// `2026年10月19日 03:02`, in every section.
  String timeLabel(HistoryItem item) => TimeFormat.publish(item.viewAt, utcOffset: utcOffset);

  /// The video's page on the web, for 分享.
  static Uri shareLink(HistoryItem item) => Uri.parse('https://www.bilibili.com/video/${item.bvid}');

  static String _clock(int seconds) {
    final total = seconds < 0 ? 0 : seconds;
    final h = total ~/ 3600, m = total % 3600 ~/ 60, s = total % 60;
    return h > 0 ? '${_two(h)}:${_two(m)}:${_two(s)}' : '${_two(m)}:${_two(s)}';
  }

  static String _two(int n) => n < 10 ? '0$n' : '$n';
}

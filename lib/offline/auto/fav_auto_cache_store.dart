import 'dart:convert';
import 'dart:io';

import 'package:bili_core/devlog.dart';
import 'package:flutter/foundation.dart';

import '../offline_models.dart';

/// A favourite 收藏后自动缓存 found or was told of and hasn't queued yet. [folder] is the one the favourites sheet added
/// it to: it is queued under that folder, and only while that folder holds it.
@immutable
final class FavWaiting {
  const FavWaiting({required this.aid, this.folder, this.tries = 0});

  final int aid;
  final OfflineFavFolder? folder;

  /// Answers that refused it so far.
  final int tries;

  Map<String, Object?> toJson() => {'aid': aid, 'folder': ?folder?.toJson(), if (tries > 0) 'tries': tries};

  static FavWaiting? fromJson(Object? json) {
    if (json is! Map) return null;
    final aid = json['aid'];
    final tries = json['tries'];
    if (aid is! int || aid <= 0) return null;
    return FavWaiting(aid: aid, folder: OfflineFavFolder.fromJson(json['folder']), tries: tries is int ? tries : 0);
  }

  @override
  bool operator ==(Object other) =>
      other is FavWaiting && other.aid == aid && other.folder == folder && other.tries == tries;

  @override
  int get hashCode => Object.hash(aid, folder, tries);
}

class _Account {
  _Account({this.baselined = false, this.older = false});

  bool baselined;

  /// The baseline didn't see all of 视频: favourites from before it lie further down.
  bool older;

  /// Oldest first, so the cap drops the oldest.
  final seen = <int>{};
  final waiting = <FavWaiting>[];

  bool get isEmpty => !baselined && seen.isEmpty && waiting.isEmpty;

  Map<String, Object?> toJson() => {
    'baselined': baselined,
    if (older) 'older': true,
    'seen': seen.toList(),
    'waiting': [for (final entry in waiting) entry.toJson()],
  };
}

/// What 收藏后自动缓存 knows per account, kept on the phone (`fav_auto_cache.json`): whether 视频 has been read once
/// since the switch went on (its baseline), the favourites it has seen there or queued, and those waiting to be
/// queued (oldest first); and, for every account, until when risk control holds its runs.
class FavAutoCacheStore {
  FavAutoCacheStore._(this._path, this._accounts, this._logger, [this._heldUntil]);

  /// Kept in memory only, for tests and for platforms without a support folder.
  factory FavAutoCacheStore.memory({Logger? logger}) => FavAutoCacheStore._(null, {}, logger ?? Logger.shared);

  /// [path] null keeps it in memory. A file that can't be read is set aside as `.bad` and starts empty; an account or
  /// an entry of the wrong shape is skipped.
  static Future<FavAutoCacheStore> load(String? path, {Logger? logger}) async {
    final log = logger ?? Logger.shared;
    if (path == null) return FavAutoCacheStore._(null, {}, log);
    final file = File(path);
    if (!await file.exists()) return FavAutoCacheStore._(path, {}, log);
    try {
      final json = jsonDecode(await file.readAsString());
      if (json is! Map<String, Object?>) throw const FormatException('not an object');
      final accounts = <int, _Account>{};
      DateTime? held;
      var skipped = 0;
      for (final MapEntry(:key, :value) in json.entries) {
        if (key == _heldKey) {
          if (value is int) held = DateTime.fromMillisecondsSinceEpoch(value);
          continue;
        }
        final mid = int.tryParse(key);
        final account = mid == null ? null : _read(value);
        if (mid == null || account == null) {
          skipped++;
        } else {
          accounts[mid] = account;
        }
      }
      if (skipped > 0) log.warn(LogCategory.app, 'fav auto cache store entries ignored', {'accounts': skipped});
      return FavAutoCacheStore._(path, accounts, log, held);
    } catch (error) {
      log.warn(LogCategory.app, 'fav auto cache store unreadable, starting empty', {'error': _reason(error)});
    }
    try {
      await file.rename('$path.bad');
    } catch (error) {
      log.warn(LogCategory.app, 'fav auto cache store not set aside', {'error': _reason(error)});
    }
    return FavAutoCacheStore._(path, {}, log);
  }

  static _Account? _read(Object? json) {
    if (json is! Map) return null;
    final baselined = json['baselined'];
    final seen = json['seen'];
    final waiting = json['waiting'];
    final account = _Account(baselined: baselined == true, older: json['older'] == true);
    if (seen is List) account.seen.addAll(seen.whereType<int>());
    if (waiting is List) {
      for (final entry in waiting) {
        final read = FavWaiting.fromJson(entry);
        if (read != null && !account.waiting.any((kept) => kept.aid == read.aid)) account.waiting.add(read);
      }
    }
    return account;
  }

  /// Seen favourites kept per account: 视频's first page holds a few dozen, so the oldest can go.
  static const seenLimit = 500;

  /// Waiting favourites kept per account; past it the oldest go (logged).
  static const waitingLimit = 200;

  /// Beside the accounts' mids, which are all digits.
  static const _heldKey = 'heldUntil';

  final String? _path;
  final Logger _logger;
  final Map<int, _Account> _accounts;
  DateTime? _heldUntil;
  Future<void> _writing = Future.value();
  bool _queued = false;

  /// Until when risk control holds every run; null when it never has.
  DateTime? get heldUntil => _heldUntil;

  void hold(DateTime until) {
    _heldUntil = until;
    _changed();
  }

  bool baselined(int mid) => _accounts[mid]?.baselined ?? false;

  /// Whether favourites from before the baseline, never seen, may still move up into 视频's first page.
  bool hasOlder(int mid) => _accounts[mid]?.older ?? false;

  bool seen(int mid, int aid) => _accounts[mid]?.seen.contains(aid) ?? false;

  bool waits(int mid, int aid) => _accounts[mid]?.waiting.any((entry) => entry.aid == aid) ?? false;

  bool known(int mid, int aid) => seen(mid, aid) || waits(mid, aid);

  /// Oldest first.
  List<FavWaiting> waiting(int mid) => List.unmodifiable(_accounts[mid]?.waiting ?? const <FavWaiting>[]);

  /// 视频 read for the first time since the switch went on: everything it lists counts as seen; [more] when it listed
  /// only the first of several pages.
  void baseline(int mid, Iterable<int> aids, {bool more = false}) {
    final account = _account(mid)
      ..baselined = true
      ..older = more;
    _see(account, aids);
    _changed();
  }

  void see(int mid, Iterable<int> aids) {
    _see(_account(mid), aids);
    _changed();
  }

  /// Adds [entry] at the end, or gives one already waiting [entry]'s folder; [seen] also marks it seen.
  void wait(int mid, FavWaiting entry, {required bool seen}) {
    final account = _account(mid);
    final at = account.waiting.indexWhere((kept) => kept.aid == entry.aid);
    if (at >= 0) {
      final kept = account.waiting[at];
      account.waiting[at] = FavWaiting(aid: kept.aid, folder: entry.folder ?? kept.folder, tries: kept.tries);
    } else {
      account.waiting.add(entry);
      final over = account.waiting.length - waitingLimit;
      if (over > 0) {
        account.waiting.removeRange(0, over);
        _logger.warn(LogCategory.app, 'fav auto cache waiting dropped', {'count': over});
      }
    }
    if (seen) _see(account, [entry.aid]);
    _changed();
  }

  /// Takes [aid] out of the waiting list.
  void done(int mid, int aid) {
    final account = _accounts[mid];
    if (account == null) return;
    final before = account.waiting.length;
    account.waiting.removeWhere((entry) => entry.aid == aid);
    if (account.waiting.length != before) _changed();
  }

  /// Counts one more refusal for the waiting [aid] and answers the count; 0 when it isn't waiting.
  int refused(int mid, int aid) {
    final account = _accounts[mid];
    final at = account?.waiting.indexWhere((entry) => entry.aid == aid) ?? -1;
    if (account == null || at < 0) return 0;
    final kept = account.waiting[at];
    final next = FavWaiting(aid: kept.aid, folder: kept.folder, tries: kept.tries + 1);
    account.waiting[at] = next;
    _changed();
    return next.tries;
  }

  /// The switch went off: every account starts again from its next baseline. A hold stays.
  void clear() {
    if (_accounts.isEmpty) return;
    _accounts.clear();
    _changed();
  }

  _Account _account(int mid) => _accounts.putIfAbsent(mid, _Account.new);

  static void _see(_Account account, Iterable<int> aids) {
    for (final aid in aids) {
      // Seen again moves it to the newest end, so the cap keeps what 视频 still lists.
      account.seen
        ..remove(aid)
        ..add(aid);
    }
    final over = account.seen.length - seenLimit;
    if (over > 0) account.seen.removeAll(account.seen.take(over).toList());
  }

  /// Saves once whatever has changed by the time the write starts; a failed write is logged and the next change
  /// tries again.
  void _changed() {
    final path = _path;
    if (path == null || _queued) return;
    _queued = true;
    _writing = _writing.then((_) {
      _queued = false;
      return _write(path, _encode());
    });
  }

  String _encode() => jsonEncode({
    if (_heldUntil case final until?) _heldKey: until.millisecondsSinceEpoch,
    for (final MapEntry(:key, :value) in _accounts.entries)
      if (!value.isEmpty) '$key': value.toJson(),
  });

  Future<void> _write(String path, String text) async {
    try {
      await File(path).parent.create(recursive: true);
      final temporary = File('$path.tmp');
      await temporary.writeAsString(text, flush: true);
      await temporary.rename(path);
    } catch (error) {
      _logger.warn(LogCategory.app, 'fav auto cache store not saved', {'error': _reason(error)});
    }
  }

  /// The error without the text that failed (a FormatException's toString quotes it) or a path.
  static String _reason(Object error) => switch (error) {
    FormatException(:final message) => message,
    FileSystemException(:final osError?) => 'os error ${osError.errorCode}',
    _ => '${error.runtimeType}',
  };

  /// Waits for the writes asked for so far; for tests.
  Future<void> settle() => _writing;
}

import 'dart:convert';
import 'dart:io';

import 'package:bili_core/devlog.dart';
import 'package:flutter/foundation.dart';

/// 离线缓存设置, kept on the phone as a small JSON file in the support folder (`offline_prefs.json`).
class OfflinePrefs extends ChangeNotifier {
  OfflinePrefs._(this._path, this._autoCacheFavourites, this._autoCacheWifiOnly, this._logger);

  /// Kept in memory only, for tests and for platforms without a support folder.
  factory OfflinePrefs.memory({bool autoCacheFavourites = false, bool autoCacheWifiOnly = true, Logger? logger}) =>
      OfflinePrefs._(null, autoCacheFavourites, autoCacheWifiOnly, logger ?? Logger.shared);

  /// [path] null keeps it in memory. A file that can't be read is set aside as `.bad` and the defaults apply; a value
  /// of the wrong type falls back to its default, logged by its key.
  static Future<OfflinePrefs> load(String? path, {Logger? logger}) async {
    final log = logger ?? Logger.shared;
    if (path == null) return OfflinePrefs._(null, false, true, log);
    final file = File(path);
    if (!await file.exists()) return OfflinePrefs._(path, false, true, log);
    try {
      final json = jsonDecode(await file.readAsString());
      if (json is! Map<String, Object?>) throw const FormatException('not an object');
      bool read(String key, bool fallback) {
        final value = json[key];
        if (value is bool) return value;
        if (value != null) log.warn(LogCategory.app, 'offline prefs value ignored', {'key': key});
        return fallback;
      }

      return OfflinePrefs._(path, read('autoCacheFavourites', false), read('autoCacheWifiOnly', true), log);
    } catch (error) {
      log.warn(LogCategory.app, 'offline prefs unreadable, using defaults', {'error': _reason(error)});
    }
    try {
      await file.rename('$path.bad');
    } catch (error) {
      log.warn(LogCategory.app, 'offline prefs not set aside', {'error': _reason(error)});
    }
    return OfflinePrefs._(path, false, true, log);
  }

  final String? _path;
  final Logger _logger;
  bool _autoCacheFavourites;
  bool _autoCacheWifiOnly;
  Future<void> _writing = Future.value();

  /// 收藏后自动缓存: a video favourited from now on is cached into 离线缓存, grouped by its folder.
  bool get autoCacheFavourites => _autoCacheFavourites;

  /// 仅Wi-Fi下自动缓存: favourites found on mobile data wait for Wi-Fi.
  bool get autoCacheWifiOnly => _autoCacheWifiOnly;

  /// Sets 收藏后自动缓存 and saves it. When the write fails (logged) the old value, the one the next launch reads,
  /// comes back, notified, and it throws.
  Future<void> setAutoCacheFavourites(bool value) {
    if (value == _autoCacheFavourites) return Future.value();
    _autoCacheFavourites = value;
    return _changed(() {
      if (_autoCacheFavourites != value) return false;
      _autoCacheFavourites = !value;
      return true;
    });
  }

  /// Sets 仅Wi-Fi下自动缓存 and saves it, as [setAutoCacheFavourites].
  Future<void> setAutoCacheWifiOnly(bool value) {
    if (value == _autoCacheWifiOnly) return Future.value();
    _autoCacheWifiOnly = value;
    return _changed(() {
      if (_autoCacheWifiOnly != value) return false;
      _autoCacheWifiOnly = !value;
      return true;
    });
  }

  /// [undo] puts the old value back after a failed write, unless a later change already replaced it.
  Future<void> _changed(bool Function() undo) {
    notifyListeners();
    final path = _path;
    if (path == null) return Future.value();
    // One write after another, each of the values as it starts, so an older state never lands last and a value put
    // back isn't written by the next; a failed one doesn't stop the next.
    final write = _writing.then((_) => _write(path, undo));
    _writing = write.then((_) {}, onError: (Object _) {});
    return write;
  }

  Future<void> _write(String path, bool Function() undo) async {
    try {
      await File(path).parent.create(recursive: true);
      final temporary = File('$path.tmp');
      await temporary.writeAsString(
        jsonEncode({'autoCacheFavourites': _autoCacheFavourites, 'autoCacheWifiOnly': _autoCacheWifiOnly}),
        flush: true,
      );
      await temporary.rename(path);
    } catch (error) {
      _logger.warn(LogCategory.app, 'offline prefs not saved', {'error': _reason(error)});
      if (undo()) notifyListeners();
      rethrow;
    }
  }

  /// The error without the text that failed (a FormatException's toString quotes it) or a path.
  static String _reason(Object error) => switch (error) {
    FormatException(:final message) => message,
    FileSystemException(:final osError?) => 'os error ${osError.errorCode}',
    _ => '${error.runtimeType}',
  };

  /// Waits for the writes made so far; for tests.
  Future<void> settle() => _writing;
}

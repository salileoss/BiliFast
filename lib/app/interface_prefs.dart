import 'dart:convert';
import 'dart:io';

import 'package:bili_core/devlog.dart';
import 'package:flutter/foundation.dart';

/// 界面设置: BiliFast's own looks, the ones the official app doesn't have, kept on the phone as a small JSON file in
/// the support folder (`interface_prefs.json`).
class InterfacePrefs extends ChangeNotifier {
  InterfacePrefs._(this._path, this._glassBar, this._logger) : _saved = _glassBar;

  /// Kept in memory only, for tests and for platforms without a support folder.
  factory InterfacePrefs.memory({bool glassBar = false, Logger? logger}) =>
      InterfacePrefs._(null, glassBar, logger ?? Logger.shared);

  /// [path] null keeps it in memory. A file that can't be read is set aside as `.bad` and the defaults apply; a value
  /// of the wrong type falls back to its default, logged by its key.
  static Future<InterfacePrefs> load(String? path, {Logger? logger}) async {
    final log = logger ?? Logger.shared;
    if (path == null) return InterfacePrefs._(null, false, log);
    final file = File(path);
    if (!await file.exists()) return InterfacePrefs._(path, false, log);
    try {
      final json = jsonDecode(await file.readAsString());
      if (json is! Map<String, Object?>) throw const FormatException('not an object');
      final glassBar = json['glassBar'];
      if (glassBar != null && glassBar is! bool) {
        log.warn(LogCategory.app, 'interface prefs value ignored', {'key': 'glassBar'});
      }
      return InterfacePrefs._(path, glassBar is bool && glassBar, log);
    } catch (error) {
      log.warn(LogCategory.app, 'interface prefs unreadable, using defaults', {'error': _reason(error)});
    }
    try {
      await file.rename('$path.bad');
    } catch (error) {
      log.warn(LogCategory.app, 'interface prefs not set aside', {'error': _reason(error)});
    }
    return InterfacePrefs._(path, false, log);
  }

  final String? _path;
  final Logger _logger;
  bool _glassBar;

  /// What the next launch would read: the value as loaded or last written.
  bool _saved;

  /// Counts the changes, so a write knows whether a later one follows it.
  int _changes = 0;
  bool _saving = true;
  Future<void> _writing = Future.value();

  /// 液态玻璃底栏: the bottom bar as a floating capsule of the system's glass.
  bool get glassBar => _glassBar;

  /// The PC's `--glass` and the simulator's `GLASS_BAR`: on for this run, and nothing this run chooses is saved.
  void forceGlassBar() {
    _saving = false;
    if (_glassBar) return;
    _glassBar = true;
    notifyListeners();
  }

  /// Sets 液态玻璃底栏 and saves it. When the write fails (logged) the value the next launch reads comes back, notified,
  /// and it throws; unless a later change waits to be written, which then answers for the value alone.
  Future<void> setGlassBar(bool value) {
    if (value == _glassBar) return Future.value();
    _glassBar = value;
    final change = ++_changes;
    notifyListeners();
    final path = _path;
    if (path == null || !_saving) return Future.value();
    // One write after another, each of the value as it starts, so an older state never lands last; a failed one
    // doesn't stop the next.
    final write = _writing.then((_) => _write(path, change));
    _writing = write.then((_) {}, onError: (Object _) {});
    return write;
  }

  Future<void> _write(String path, int change) async {
    final value = _glassBar;
    try {
      await File(path).parent.create(recursive: true);
      final temporary = File('$path.tmp');
      await temporary.writeAsString(jsonEncode({'glassBar': value}), flush: true);
      await temporary.rename(path);
      _saved = value;
    } catch (error) {
      _logger.warn(LogCategory.app, 'interface prefs not saved', {'error': _reason(error)});
      if (change != _changes) return;
      if (_glassBar != _saved) {
        _glassBar = _saved;
        notifyListeners();
      }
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

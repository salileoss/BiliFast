import 'dart:async';

import 'package:flutter/foundation.dart';

import '../shared/theme.dart';

/// The pink word a note can end with and what pressing it does (空降助手's).
@immutable
final class NoteAction {
  const NoteAction(this.label, this.onPressed);

  final String label;
  final VoidCallback onPressed;
}

/// One of a player's notes (live: 208's 已开启弹幕, 210's 切换中，请稍候 and 已成功切换至…; a video: 274's
/// Hi-Res无损音质开启中，请稍候 and 已开启, and 空降助手's), with the pink word it may end with.
@immutable
final class PlayerNote {
  const PlayerNote(this.id, this.text, {this.action});

  final int id;
  final String text;
  final NoteAction? action;
}

/// The notes showing, oldest first; each goes after [shownFor] unless added to stay, and at most two stand at once.
class PlayerNotes extends ChangeNotifier {
  PlayerNotes({this.shownFor = LivePlayerTheme.noteShown});

  final Duration shownFor;
  final _shown = <PlayerNote>[];
  final _timers = <int, Timer>{};
  int _next = 0;
  bool _disposed = false;

  List<PlayerNote> get shown => List.unmodifiable(_shown);

  /// Shows [text] and returns its id for [remove]. [stay] keeps it until removed or pushed out by newer ones;
  /// [shownFor] overrides how long it stays otherwise.
  int add(String text, {NoteAction? action, bool stay = false, Duration? shownFor}) {
    if (_disposed) return -1;
    final note = PlayerNote(_next++, text, action: action);
    _shown.add(note);
    while (_shown.length > 2) {
      _timers.remove(_shown.removeAt(0).id)?.cancel();
    }
    if (!stay) _timers[note.id] = Timer(shownFor ?? this.shownFor, () => remove(note.id));
    notifyListeners();
    return note.id;
  }

  /// Takes the note [id] away and runs its action; nothing when it is already gone, so a second press landing before
  /// the frame that takes it away does nothing.
  void press(int id) {
    final note = _shown.where((shown) => shown.id == id).firstOrNull;
    if (note == null) return;
    remove(id);
    note.action?.onPressed();
  }

  /// Takes the note [id] away now; nothing when it is already gone.
  void remove(int id) {
    _timers.remove(id)?.cancel();
    final before = _shown.length;
    _shown.removeWhere((shown) => shown.id == id);
    if (_shown.length != before && !_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final timer in _timers.values) {
      timer.cancel();
    }
    super.dispose();
  }
}

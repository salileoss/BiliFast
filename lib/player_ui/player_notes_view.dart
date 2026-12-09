import 'dart:math' as math;

import 'package:flutter/rendering.dart' show BoxHitTestResult, RenderProxyBox;
import 'package:flutter/widgets.dart';

import '../danmaku/danmaku_layer.dart' show videoPicture;
import '../shared/theme.dart';
import '../video/player_session.dart';
import 'landscape_chrome.dart' show fullScreenStrut, fullScreenText, latinSpacedFromChinese;
import 'player_notes.dart';

/// A note's box and words: 274's at full screen's bottom left, or 307's centred over the video.
enum NoteLook {
  corner(
    height: PlayerNotesTheme.height,
    radius: PlayerNotesTheme.radius,
    fill: PlayerNotesTheme.fill,
    text: PlayerNotesTheme.text,
    inset: PlayerNotesTheme.inset,
    textDrop: PlayerNotesTheme.textDrop,
  ),
  centred(
    height: CentredNoteTheme.height,
    radius: CentredNoteTheme.radius,
    fill: CentredNoteTheme.fill,
    text: CentredNoteTheme.text,
    inset: CentredNoteTheme.inset,
    textDrop: CentredNoteTheme.textDrop,
  );

  const NoteLook({
    required this.height,
    required this.radius,
    required this.fill,
    required this.text,
    required this.inset,
    required this.textDrop,
  });

  final double height;
  final double radius;
  final Color fill;
  final double text;
  final double inset;
  final double textDrop;
}

/// [notes] at the bottom left as 274 draws them, the newest lowest, whether the controls show or not: [place] from the
/// view's edges, or full screen's, [PlayerNotesTheme.left] in from the safe area and [PlayerNotesTheme.bottom] up from
/// the screen's bottom.
class CornerNotes extends StatelessWidget {
  const CornerNotes({super.key, required this.notes, this.place});

  final PlayerNotes notes;
  final EdgeInsets? place;

  @override
  Widget build(BuildContext context) =>
      _placed(place ?? _fullScreen(context), PlayerNoteColumn(notes: notes, look: NoteLook.corner));

  static EdgeInsets _fullScreen(BuildContext context) {
    final insets = MediaQuery.paddingOf(context);
    return EdgeInsets.only(
      left: insets.left + PlayerNotesTheme.left,
      right: insets.right,
      bottom: PlayerNotesTheme.bottom,
    );
  }
}

/// [session]'s notes as 307 draws them, whether the controls show or not: centred [CentredNoteTheme.overVideo] above
/// the bottom of the picture its player draws in the view, and never lower than [floor] above the view's bottom.
class OverVideoNotes extends StatelessWidget {
  const OverVideoNotes({super.key, required this.session, this.floor = 0});

  final PlayerSession session;
  final double floor;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final box = constraints.biggest;
      final shape = session.videoShape;
      final video = shape == null ? null : Size(shape.width.toDouble(), shape.height.toDouble());
      final picture = videoPicture(box, fit: session.fit, video: video) ?? Offset.zero & box;
      final over = box.height - math.min(picture.bottom, box.height) + CentredNoteTheme.overVideo;
      final place = EdgeInsets.only(
        left: CentredNoteTheme.sideRoom,
        right: CentredNoteTheme.sideRoom,
        bottom: math.max(over, floor),
      );
      return _placed(place, PlayerNoteColumn(notes: session.notes, look: NoteLook.centred));
    },
  );
}

Widget _placed(EdgeInsets place, Widget column) => Stack(
  children: [Positioned(left: place.left, right: place.right, bottom: place.bottom, child: column)],
);

/// [notes] in their boxes, the oldest on top, for a layout that places them. A note with an action is one button:
/// tapped anywhere it goes and its action runs, while a drag or a hold that starts on it is the player's. The rest take
/// no touches, so they reach the player under them.
class PlayerNoteColumn extends StatelessWidget {
  const PlayerNoteColumn({super.key, required this.notes, this.look = NoteLook.corner});

  final PlayerNotes notes;
  final NoteLook look;

  @override
  Widget build(BuildContext context) {
    // Some layouts place it outside the chrome's DefaultTextStyle, so nothing ambient may leak in.
    final style = fullScreenText.merge(
      TextStyle(fontSize: look.text, fontWeight: FontWeight.normal, letterSpacing: 0, height: 1),
    );
    return ListenableBuilder(
      listenable: notes,
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: look == NoteLook.corner ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        spacing: PlayerNotesTheme.gap,
        children: [
          for (final note in notes.shown)
            _NoteBox(
              key: ValueKey('player-note-${note.id}'),
              note: note,
              look: look,
              style: style,
              onPressed: switch (note.action) {
                _? => () => notes.press(note.id),
                null => null,
              },
            ),
        ],
      ),
    );
  }
}

class _NoteBox extends StatelessWidget {
  const _NoteBox({super.key, required this.note, required this.look, required this.style, this.onPressed});

  final PlayerNote note;
  final NoteLook look;
  final TextStyle style;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final strut = fullScreenStrut(style);
    final action = note.action;
    Widget words = Text.rich(
      action == null ? latinSpacedFromChinese(note.text) : _beforeAction(note.text, look.text),
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
      style: style,
      strutStyle: strut,
    );
    if (action != null) {
      // The words give way to the pink word when the note runs long.
      words = Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        children: [
          Flexible(child: words),
          const SizedBox(width: SponsorTheme.noteActionGap),
          Text(
            action.label,
            maxLines: 1,
            softWrap: false,
            style: style.copyWith(color: SponsorTheme.noteAction),
            strutStyle: strut,
          ),
        ],
      );
    }
    final box = DecoratedBox(
      decoration: BoxDecoration(color: look.fill, borderRadius: BorderRadius.circular(look.radius)),
      child: SizedBox(
        height: look.height,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: look.inset),
          child: Center(
            widthFactor: 1,
            child: Transform.translate(offset: Offset(0, look.textDrop), child: words),
          ),
        ),
      ),
    );
    final onPressed = this.onPressed;
    if (action == null || onPressed == null) return IgnorePointer(child: box);
    // excludeSemantics drops the detector's own tap action, so the node carries it (ChromeTap's pattern).
    return Semantics(
      button: true,
      label: '${note.text} ${action.label}',
      onTap: onPressed,
      excludeSemantics: true,
      child: _SharedTouch(
        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onPressed, child: box),
      ),
    );
  }

  /// [text] before the pink word: a last mark set in the left of its em gives back the blank after it
  /// ([PlayerNotesTheme.markBlank]), so the pink word stands as far from its ink as from a character's.
  static TextSpan _beforeAction(String text, double fontSize) {
    final blank = text.isEmpty ? null : PlayerNotesTheme.markBlank[text[text.length - 1]];
    if (blank == null) return latinSpacedFromChinese(text);
    return TextSpan(
      children: [
        latinSpacedFromChinese(text.substring(0, text.length - 1)),
        TextSpan(
          text: text[text.length - 1],
          style: TextStyle(letterSpacing: -blank * fontSize),
        ),
      ],
    );
  }
}

/// Hit, it lets the touch go on to what lies under it too, so the player's gesture layer under the chrome joins the
/// arena: a still tap stays the note's, the first in it, while a drag or a hold is the layer's.
class _SharedTouch extends SingleChildRenderObjectWidget {
  const _SharedTouch({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderSharedTouch();
}

class _RenderSharedTouch extends RenderProxyBox {
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    super.hitTest(result, position: position);
    return false;
  }
}

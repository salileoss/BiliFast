import 'package:bilifast/player_ui/panels/panel_controller.dart';
import 'package:bilifast/player_ui/player_notes.dart';
import 'package:bilifast/player_ui/player_notes_view.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'landscape_chrome_test.dart' show Rig;

Finder note(String text) => find.ancestor(of: find.text(text), matching: find.byType(DecoratedBox)).first;

/// Whether [finder] draws: no fade above it is out.
bool drawn(WidgetTester tester, Finder finder) =>
    tester
        .widgetList<Opacity>(find.ancestor(of: finder, matching: find.byType(Opacity)))
        .every((fade) => fade.opacity > 0) &&
    tester
        .widgetList<AnimatedOpacity>(find.ancestor(of: finder, matching: find.byType(AnimatedOpacity)))
        .every((fade) => fade.opacity > 0);

void main() {
  testWidgets("274's notes stack at the bottom left, the newest lowest, 8 apart, flush with the safe area", (
    tester,
  ) async {
    final rig = Rig();
    await rig.mount(tester);
    expect(find.byType(CornerNotes), findsOne);

    rig.session.notes
      ..add('Hi-Res无损音质开启中，请稍候')
      ..add('Hi-Res无损音质已开启');
    await tester.pump();
    final older = tester.getRect(note('Hi-Res无损音质开启中，请稍候'));
    final newer = tester.getRect(note('Hi-Res无损音质已开启'));
    expect(newer.top - older.bottom, closeTo(PlayerNotesTheme.gap, 0.01));
    expect(newer.bottom, closeTo(440 - PlayerNotesTheme.bottom, 0.01));
    expect(older.left, 62);
    expect(newer.left, 62);
    expect(older.height, closeTo(PlayerNotesTheme.height, 0.01));
    // Each fits its words, 12 pt in either side.
    final words = tester.getRect(find.text('Hi-Res无损音质已开启'));
    expect(words.left - newer.left, closeTo(PlayerNotesTheme.inset, 0.01));
    expect(newer.right - words.right, closeTo(PlayerNotesTheme.inset, 0.01));
    final box = tester.widget<DecoratedBox>(note('Hi-Res无损音质已开启')).decoration as BoxDecoration;
    expect(box.color, PlayerNotesTheme.fill);
    expect(box.borderRadius, BorderRadius.circular(PlayerNotesTheme.radius));
    // Above the time line's box, which starts at 316.
    expect(newer.bottom, lessThan(316));

    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('they show with the controls up, hidden, or under a panel, and take no touches', (tester) async {
    final rig = Rig();
    await rig.mount(tester);
    rig.session.notes.add('Hi-Res无损音质已开启');
    await tester.pump();
    final text = find.text('Hi-Res无损音质已开启');
    expect(drawn(tester, text), isTrue);
    expect(
      tester.widgetList<IgnorePointer>(find.ancestor(of: text, matching: find.byType(IgnorePointer))).first.ignoring,
      isTrue,
    );

    rig.chrome.hide();
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    expect(text, findsOne);
    expect(drawn(tester, text), isTrue);

    rig.panels.open(PlayerPanel.quality);
    await tester.pump(const Duration(milliseconds: 300));
    expect(text, findsOne);
    expect(drawn(tester, text), isTrue);

    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets("a note's pink word comes 12 pt after its words, in their font, size and line, inside the box", (
    tester,
  ) async {
    final rig = Rig();
    await rig.mount(tester);
    rig.session.notes.add('已跳过恰饭广告', action: NoteAction('撤销', () {}), stay: true);
    await tester.pump();
    final words = tester.getRect(find.text('已跳过恰饭广告'));
    final label = tester.getRect(find.text('撤销'));
    final box = tester.getRect(note('已跳过恰饭广告'));
    expect(label.left - words.right, closeTo(SponsorTheme.noteActionGap, 0.01));
    expect(label.top, closeTo(words.top, 0.01));
    expect(label.height, closeTo(words.height, 0.01));
    expect(box.right - label.right, closeTo(PlayerNotesTheme.inset, 0.01));
    expect(box.height, closeTo(PlayerNotesTheme.height, 0.01));
    expect(tester.getRect(note('撤销')), box);
    final style = tester.widget<Text>(find.text('撤销')).style!;
    final wordsStyle = tester.widget<Text>(find.text('已跳过恰饭广告')).style!;
    expect(style.color, SponsorTheme.noteAction);
    expect(style.fontSize, wordsStyle.fontSize);
    expect(style.fontFamily, wordsStyle.fontFamily);
    expect(style.fontWeight, wordsStyle.fontWeight);
    expect(wordsStyle.color, BiliColors.onVideo);
  });

  testWidgets('a long note gives its words way to the pink word', (tester) async {
    final rig = Rig();
    await rig.mount(tester);
    rig.session.notes.add('跳过' * 60, action: NoteAction('撤销', () {}), stay: true);
    await tester.pump();
    expect(tester.takeException(), isNull);
    final label = tester.getRect(find.text('撤销'));
    expect(label.right, lessThanOrEqualTo(956 - 62 - PlayerNotesTheme.inset + 0.01));
    expect(label.width, greaterThan(20));
  });

  testWidgets('pressed anywhere, a note with an action goes and runs it once; a second press finds it gone', (
    tester,
  ) async {
    final rig = Rig();
    await rig.mount(tester);
    var pressed = 0;
    rig.session.notes
      ..add('Hi-Res无损音质已开启')
      ..add('已跳过恰饭广告', action: NoteAction('撤销', () => pressed += 1));
    await tester.pump();
    final box = tester.getRect(note('已跳过恰饭广告'));
    // Both land before the frame that takes the note away.
    await tester.tapAt(box.centerLeft + const Offset(4, 0));
    await tester.tapAt(box.center);
    expect(pressed, 1);
    await tester.pump();
    expect(find.text('已跳过恰饭广告'), findsNothing);
    expect(find.text('Hi-Res无损音质已开启'), findsOne);
    expect(rig.session.notes.shown.map((shown) => shown.text), ['Hi-Res无损音质已开启']);

    rig.session.notes.add('已跳过片头', action: NoteAction('撤销', () => pressed += 1));
    await tester.pump();
    await tester.tap(find.text('撤销'));
    expect(pressed, 2);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('the note is one button that VoiceOver names and presses', (tester) async {
    final semantics = tester.ensureSemantics();
    final rig = Rig();
    await rig.mount(tester);
    var pressed = 0;
    rig.session.notes.add('已跳过恰饭广告', action: NoteAction('撤销', () => pressed += 1));
    await tester.pump();
    final button = find.semantics.byLabel('已跳过恰饭广告 撤销');
    expect(button, findsOne);
    expect(
      tester.getSemantics(find.text('已跳过恰饭广告')),
      matchesSemantics(label: '已跳过恰饭广告 撤销', isButton: true, hasTapAction: true),
    );
    tester.semantics.tap(button);
    await tester.pump();
    expect(pressed, 1);
    expect(find.text('已跳过恰饭广告'), findsNothing);
    semantics.dispose();
  });

  testWidgets('each goes after its time, and a third pushes the oldest out', (tester) async {
    final rig = Rig();
    await rig.mount(tester);
    rig.session.notes
      ..add('一')
      ..add('二')
      ..add('三');
    await tester.pump();
    expect(find.text('一'), findsNothing);
    expect(find.text('二'), findsOne);
    expect(find.text('三'), findsOne);
    expect(tester.getRect(note('二')).top, lessThan(tester.getRect(note('三')).top));

    await tester.pump(const Duration(seconds: 3));
    expect(find.text('二'), findsNothing);
    expect(find.text('三'), findsNothing);
  });
}

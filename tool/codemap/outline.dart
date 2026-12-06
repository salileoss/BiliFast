import 'output.dart';
import 'summary.dart';

/// The outline of one file: a header, then each top-level declaration with its members under it.
///
/// With [match], only names that contain it (ignoring case) are kept, each member still under its type's line.
List<String> outlineLines(
  String rel,
  FileSummary summary, {
  required bool publicOnly,
  String? match,
  required int max,
}) {
  final wanted = match?.toLowerCase();
  bool matches(OutlineItem item) => item.names.any((n) => n.toLowerCase().contains(wanted!));
  OutlineItem only(OutlineItem item) => OutlineItem(
    prefix: item.prefix,
    names: [
      for (final n in item.names)
        if (n.toLowerCase().contains(wanted!)) n,
    ],
    suffix: item.suffix,
    start: item.start,
    end: item.end,
    doc: item.doc,
  );

  final body = <List<String>>[];
  bool add(OutlineItem item, String indent) {
    final text = item.text(publicOnly: publicOnly);
    if (text == null) return false;
    final lines = wrap('$indent$text  ${item.range}');
    final doc = item.doc;
    if (doc != null) {
      final last = lines.removeLast();
      final withDoc = '$last  // $doc';
      lines.addAll(withDoc.length <= lineWidth ? [withDoc] : [last, '$indent    // $doc']);
    }
    body.add(lines);
    return true;
  }

  for (final item in summary.outline) {
    var members = item.members;
    if (wanted != null) {
      members = [
        for (final m in members)
          if (matches(m)) only(m),
      ];
      if (!matches(item) && members.isEmpty) continue;
    }
    if (!add(item, '')) continue;
    for (final member in members) {
      add(member, '  ');
    }
  }
  final lines = [
    '$rel (${plural(summary.lines, 'line')})',
    if (summary.parseErrors > 0) 'parse errors: ${summary.parseErrors} (outline may be wrong)',
  ];
  for (final entry in body.take(max)) {
    lines.addAll(entry);
  }
  if (body.length > max) lines.add('+${body.length - max} more');
  return lines;
}

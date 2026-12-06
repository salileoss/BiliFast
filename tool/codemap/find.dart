import 'index.dart';
import 'summary.dart';

typedef Found = ({String path, Decl decl});

/// Declarations named [query], or `Type.member` for a member of one type; [like] matches substrings of the name.
List<Found> findDecls(CodeIndex index, String query, {bool like = false}) {
  final dot = query.indexOf('.');
  final container = dot < 0 ? null : query.substring(0, dot);
  final name = dot < 0 ? query : query.substring(dot + 1);
  final lower = name.toLowerCase();
  final found = <Found>[];
  final paths = index.files.keys.toList()..sort(index.workspace.compare);
  for (final path in paths) {
    for (final decl in index.files[path]!.decls) {
      if (container != null && decl.container != container) continue;
      if (like ? decl.name.toLowerCase().contains(lower) : decl.name == name) {
        found.add((path: path, decl: decl));
      }
    }
  }
  return found;
}

String foundLine(Found found) => '${found.path}:${found.decl.line} ${found.decl.kind} ${found.decl.qualified}';

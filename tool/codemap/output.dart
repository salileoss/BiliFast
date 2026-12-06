const lineWidth = 120;

/// A command that can't go on: a usage error (exit 2) unless it says otherwise.
class CodemapError implements Exception {
  CodemapError(this.message, {this.exitCode = 2, this.lines = const []});

  final String message;
  final int exitCode;

  /// Printed to stdout before the message, such as the declarations a name could mean.
  final List<String> lines;
}

/// Adds at most [max] of [items] to [lines], then `+N more` for the rest.
void addCapped(List<String> lines, List<String> items, int max) {
  lines.addAll(items.take(max));
  if (items.length > max) lines.add('+${items.length - max} more');
}

/// Breaks a long line after its commas, continuing four columns further in.
List<String> wrap(String line, {int width = lineWidth}) {
  if (line.length <= width) return [line];
  final indent = ' ' * (line.length - line.trimLeft().length + 4);
  final parts = line.split(', ');
  final lines = <String>[];
  var current = parts.first;
  for (final part in parts.skip(1)) {
    if (current.length + 2 + part.length > width) {
      lines.add('$current,');
      current = '$indent$part';
    } else {
      current = '$current, $part';
    }
  }
  lines.add(current);
  return lines;
}

String plural(int count, String noun) => '$count ${count == 1 ? noun : '${noun}s'}';

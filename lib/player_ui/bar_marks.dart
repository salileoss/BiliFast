import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';

/// A stretch of the seek bar drawn in its own colour (空降助手's segments), in seconds of the part; a point when [to]
/// equals [from].
@immutable
final class BarMark {
  const BarMark(this.from, this.to, this.color);

  final double from;
  final double to;
  final Color color;

  bool get point => to <= from;

  @override
  bool operator ==(Object other) => other is BarMark && other.from == from && other.to == to && other.color == color;

  @override
  int get hashCode => Object.hash(from, to, color);
}

import 'package:flutter/widgets.dart';

import '../shared/theme.dart';

/// How long the full-screen controls take to fade or slide in and out.
const chromeFade = Duration(milliseconds: 220);

/// [chromeFade], or nothing under Reduce Motion.
Duration chromeMotion(BuildContext context) => MediaQuery.disableAnimationsOf(context) ? Duration.zero : chromeFade;

/// The full-screen glyphs' round-ended stroke.
Paint chromeLine(Color color, [double width = BiliMetrics.chromeLineStroke]) => Paint()
  ..style = PaintingStyle.stroke
  ..strokeWidth = width
  ..strokeCap = StrokeCap.round
  ..strokeJoin = StrokeJoin.round
  ..color = color;

/// Maps a point traced on a screenshot inside a box of [grid] points (3 px per pt) into [size], so the glyphs scale
/// with their box as the small player's do.
Offset Function(double x, double y) traced(Size grid, Size size) =>
    (x, y) => Offset(x * size.width / grid.width, y * size.height / grid.height);

/// A corner radius of [r] traced points, scaled as [traced] scales points.
Radius tracedRadius(Size grid, Size size, double r) =>
    Radius.elliptical(r * size.width / grid.width, r * size.height / grid.height);

extension TracedPath on Path {
  void moveToPoint(Offset point) => moveTo(point.dx, point.dy);

  void lineToPoint(Offset point) => lineTo(point.dx, point.dy);
}

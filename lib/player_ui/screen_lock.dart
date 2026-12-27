import 'dart:async';

import 'package:flutter/widgets.dart';

import '../app/form_factor.dart';
import '../shared/theme.dart';
import 'chrome_drawing.dart';
import 'player_ui.dart';
import 'portrait_controls.dart';

/// 锁屏's two closed padlocks, one inside each safe edge (308): either one unlocks and brings the controls back. They
/// show while the screen is locked and the controls are up, so a tap on the video shows or hides them. Once shown they
/// hide after the chrome's hide delay even when the controls themselves would stay up, as nothing else on the screen
/// can be touched to keep them.
class ScreenLockPadlocks extends StatefulWidget {
  const ScreenLockPadlocks({super.key, required this.ui});

  final PlayerUi ui;

  @override
  State<ScreenLockPadlocks> createState() => _ScreenLockPadlocksState();
}

class _ScreenLockPadlocksState extends State<ScreenLockPadlocks> {
  late Listenable _inputs = _inputsOf(widget.ui);
  FormFactor _form = FormFactor.phone;
  Timer? _hide;
  bool _shown = false;

  static Listenable _inputsOf(PlayerUi ui) => Listenable.merge([ui.orientation, ui.layout, ui.chrome]);

  bool get _wanted => widget.ui.screenLocked(_form) && widget.ui.chrome.visible;

  @override
  void initState() {
    super.initState();
    _inputs.addListener(_changed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _form = FormFactor.of(context);
    _changed();
  }

  @override
  void didUpdateWidget(ScreenLockPadlocks oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.ui, ui = widget.ui;
    if (old.orientation == ui.orientation && old.layout == ui.layout && old.chrome == ui.chrome) return;
    _inputs.removeListener(_changed);
    _inputs = _inputsOf(ui)..addListener(_changed);
    _hide?.cancel();
    _hide = null;
    _shown = false;
    _changed();
  }

  @override
  void dispose() {
    _inputs.removeListener(_changed);
    _hide?.cancel();
    super.dispose();
  }

  /// Followed as the lock and the chrome change, not at the next frame, so an unlock stops the timer at once. The
  /// chrome's own auto-hide stays off while paused or at the end, which only the page knows, so the padlocks keep their
  /// own timer, started each time they show.
  void _changed() {
    final shown = _wanted;
    if (shown == _shown) return;
    _shown = shown;
    _hide?.cancel();
    _hide = null;
    if (!shown) return;
    final chrome = widget.ui.chrome;
    _hide = Timer(chrome.hideDelay, chrome.hide);
  }

  void _unlock() {
    final ui = widget.ui;
    if (ui.orientation.locked) ui.orientation.toggleLock();
    ui.chrome.show();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _inputs,
      builder: (context, _) {
        final shown = _wanted;
        return IgnorePointer(
          key: const ValueKey('screen-lock'),
          ignoring: !shown,
          child: ExcludeSemantics(
            excluding: !shown,
            child: AnimatedOpacity(
              opacity: shown ? 1 : 0,
              duration: chromeMotion(context),
              curve: Curves.easeOut,
              child: _sides(context),
            ),
          ),
        );
      },
    );
  }

  Widget _sides(BuildContext context) {
    final insets = MediaQuery.paddingOf(context);
    const inset = BiliMetrics.screenLockCentre - BiliMetrics.screenLockTab / 2;
    Widget side(Key key, {double? left, double? right}) => Positioned(
      left: left,
      right: right,
      top: 0,
      bottom: 0,
      child: Center(
        child: Transform.translate(
          offset: const Offset(0, -BiliMetrics.screenLockLift),
          child: _Padlock(key: key, onTap: _unlock),
        ),
      ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        side(const ValueKey('screen-lock-left'), left: insets.left + inset),
        side(const ValueKey('screen-lock-right'), right: insets.right + inset),
      ],
    );
  }
}

class _Padlock extends StatelessWidget {
  const _Padlock({super.key, required this.onTap});

  final VoidCallback onTap;

  static final _square = BoxDecoration(
    color: BiliColors.screenLockTab,
    borderRadius: BorderRadius.circular(BiliMetrics.screenLockTabRadius),
  );

  @override
  Widget build(BuildContext context) => ChromeTap(
    label: '解锁屏幕',
    square: false,
    onTap: onTap,
    child: DecoratedBox(
      decoration: _square,
      child: const SizedBox.square(
        dimension: BiliMetrics.screenLockTab,
        child: Center(
          child: CustomPaint(
            size: Size(BiliMetrics.screenLockWidth, BiliMetrics.screenLockHeight),
            painter: ScreenLockPainter(),
          ),
        ),
      ),
    ),
  );
}

/// 308's closed padlock, traced on its 17.8 × 19.3 box: narrower than the chrome's `LockPainter`, its shackle on a 4.1
/// radius and its key upright.
class ScreenLockPainter extends CustomPainter {
  const ScreenLockPainter();

  static const _grid = Size(BiliMetrics.screenLockWidth, BiliMetrics.screenLockHeight);

  @override
  void paint(Canvas canvas, Size size) {
    final p = traced(_grid, size);
    const s = BiliMetrics.chromeLineStroke / 2;
    const bodyTop = 7.7, bodyRight = BiliMetrics.screenLockWidth - s, bodyBottom = BiliMetrics.screenLockHeight - s;
    final paint = chromeLine(BiliColors.onVideo);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromPoints(p(s, bodyTop), p(bodyRight, bodyBottom)), tracedRadius(_grid, size, 3)),
      paint,
    );
    const keyX = BiliMetrics.screenLockWidth / 2;
    canvas.drawLine(p(keyX, 11.85), p(keyX, 13.85), chromeLine(BiliColors.onVideo, BiliMetrics.chromeLockKey));
    const legLeft = 4.75, legRight = 12.95, arcY = s + (legRight - legLeft) / 2;
    final shackle = Path()
      ..moveToPoint(p(legLeft, bodyTop))
      ..lineToPoint(p(legLeft, arcY))
      ..arcToPoint(p(legRight, arcY), radius: tracedRadius(_grid, size, (legRight - legLeft) / 2))
      ..lineToPoint(p(legRight, bodyTop));
    canvas.drawPath(shackle, paint);
  }

  @override
  bool shouldRepaint(ScreenLockPainter oldDelegate) => false;
}

import 'package:flutter/widgets.dart';

import '../shared/theme.dart';

/// 51's alert over the page: a title, a grey message or bulleted [lines] when there are any, and [cancel] / a pink
/// [action], over a dim that cancels when tapped. It fades in settling from slightly large.
class SettingsConfirm extends StatelessWidget {
  const SettingsConfirm({
    super.key,
    required this.title,
    this.message,
    this.lines = const [],
    required this.action,
    required this.onConfirm,
    required this.onCancel,
    this.cancel = '取消',
    this.motion = kAlwaysCompleteAnimation,
  }) : assert((action == null) == (onConfirm == null));

  final String title;
  final String? message;

  /// Drawn as plain text, never read as markdown or links: a release's notes come from the network.
  final List<String> lines;

  /// Null leaves [cancel] alone across the alert, pink as its only answer.
  final String? action;
  final VoidCallback? onConfirm;
  final VoidCallback onCancel;
  final String cancel;

  /// How far in it is: the page runs it forward to show and back to hide.
  final Animation<double> motion;

  @override
  Widget build(BuildContext context) => DefaultTextStyle(
    style: TextStyle(
      fontFamily: BiliFonts.family,
      fontFamilyFallback: BiliFonts.fallback,
      color: SettingsTheme.confirmTitle,
      decoration: TextDecoration.none,
    ),
    child: Stack(
      children: [
        Positioned.fill(
          child: FadeTransition(
            opacity: motion,
            child: Semantics(
              button: true,
              label: cancel,
              onTap: onCancel,
              excludeSemantics: true,
              child: GestureDetector(
                key: const ValueKey('settings-confirm-dim'),
                behavior: HitTestBehavior.opaque,
                onTap: onCancel,
                child: const ColoredBox(color: SettingsTheme.confirmDim),
              ),
            ),
          ),
        ),
        Center(
          child: AnimatedBuilder(
            animation: motion,
            builder: (context, child) => Opacity(
              opacity: motion.value.clamp(0.0, 1.0),
              child: Transform.scale(
                scale: SettingsTheme.confirmStartScale - (SettingsTheme.confirmStartScale - 1) * motion.value,
                child: child,
              ),
            ),
            child: _Alert(
              title: title,
              message: message,
              lines: lines,
              action: action,
              onConfirm: onConfirm,
              cancel: cancel,
              onCancel: onCancel,
            ),
          ),
        ),
      ],
    ),
  );
}

class _Alert extends StatelessWidget {
  const _Alert({
    required this.title,
    required this.message,
    required this.lines,
    required this.action,
    required this.onConfirm,
    required this.cancel,
    required this.onCancel,
  });

  final String title;
  final String? message;
  final List<String> lines;
  final String? action;
  final VoidCallback? onConfirm;
  final String cancel;
  final VoidCallback onCancel;

  TextStyle get _messageStyle => TextStyle(
    fontFamily: BiliFonts.family,
    fontSize: SettingsTheme.confirmMessageText,
    height: SettingsTheme.confirmMessageLine / SettingsTheme.confirmMessageText,
    color: SettingsTheme.confirmMessage,
  );

  @override
  Widget build(BuildContext context) {
    final message = this.message;
    final action = this.action;
    final onConfirm = this.onConfirm;
    return Container(
      key: const ValueKey('settings-confirm'),
      width: SettingsTheme.confirmWidth,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: SettingsTheme.confirm,
        borderRadius: BorderRadius.circular(SettingsTheme.confirmRadius),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(
              SettingsTheme.confirmSide,
              SettingsTheme.confirmTitleTop,
              SettingsTheme.confirmSide,
              // Alone, the title sits in the middle of the space above the rule.
              message == null && lines.isEmpty ? SettingsTheme.confirmTitleTop : SettingsTheme.confirmMessageBottom,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontFamily: BiliFonts.family,
                    fontSize: SettingsTheme.confirmTitleText,
                    height: SettingsTheme.confirmTitleLine / SettingsTheme.confirmTitleText,
                    fontWeight: SettingsTheme.confirmTitleWeight,
                    color: SettingsTheme.confirmTitle,
                  ),
                ),
                if (message != null) ...[
                  const SizedBox(height: SettingsTheme.confirmMessageGap),
                  Text(message, textAlign: TextAlign.center, style: _messageStyle),
                ],
                if (lines.isNotEmpty) ...[
                  const SizedBox(height: SettingsTheme.confirmMessageGap),
                  for (final (index, line) in lines.indexed)
                    Padding(
                      padding: EdgeInsets.only(top: index == 0 ? 0 : SettingsTheme.confirmBulletGap),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: SettingsTheme.confirmBulletIndent,
                            child: ExcludeSemantics(child: Text('•', style: _messageStyle)),
                          ),
                          Expanded(child: Text(line, style: _messageStyle)),
                        ],
                      ),
                    ),
                ],
              ],
            ),
          ),
          Container(height: SettingsTheme.confirmRule, color: SettingsTheme.confirmRuleColor),
          SizedBox(
            height: SettingsTheme.confirmButtonHeight,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: _Button(
                    label: cancel,
                    color: action == null ? SettingsTheme.confirmAction : SettingsTheme.confirmCancel,
                    onTap: onCancel,
                  ),
                ),
                if (action != null && onConfirm != null)
                  Expanded(
                    child: _Button(label: action, color: SettingsTheme.confirmAction, onTap: onConfirm),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Button extends StatefulWidget {
  const _Button({required this.label, required this.color, required this.onTap});

  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  State<_Button> createState() => _ButtonState();
}

class _ButtonState extends State<_Button> {
  var _down = false;

  void _press(bool down) {
    if (_down != down) setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: widget.label,
    onTap: widget.onTap,
    excludeSemantics: true,
    child: GestureDetector(
      key: ValueKey('settings-confirm-${widget.label}'),
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onTapDown: (_) => _press(true),
      onTapUp: (_) => _press(false),
      onTapCancel: () => _press(false),
      child: AnimatedContainer(
        duration: SettingsTheme.confirmPressMotion,
        color: _down ? SettingsTheme.confirmPressed : SettingsTheme.confirm,
        alignment: Alignment.center,
        child: Text(
          widget.label,
          style: TextStyle(
            fontFamily: BiliFonts.family,
            fontSize: SettingsTheme.confirmButtonText,
            color: widget.color,
          ),
        ),
      ),
    ),
  );
}

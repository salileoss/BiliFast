import 'dart:async';
import 'dart:ui' as ui;

import 'package:bili_core/devlog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../app/form_factor.dart';
import '../app/interface_prefs.dart';
import '../shared/theme.dart';
import 'home_tab_bar.dart';
import 'tab_bar_icons.dart';

/// 液态玻璃底栏 (界面设置): the bottom bar as the system's own floating glass tab bar, BiliFast's own look.
abstract final class GlassBar {
  /// The native view's type (`GlassBarView.swift`, which lists its creation parameters and its channel's calls).
  static const viewType = 'bilifast/glass_bar';

  /// Whether the bar is the glass one: the switch is on, on the phone. It then takes no 装扮.
  static bool shows(InterfacePrefs prefs, FormFactor formFactor) => prefs.glassBar && !formFactor.isPad;
}

/// The glass bar's capsule, laid out at the capsule grown by [GlassBarTheme.room] on every side. On iOS it is the
/// system's tab bar, places, counts and touch included ([onNative] tells when it stands, and the bar's Flutter row
/// then stays away). Elsewhere, until iOS has made the view and while [plain], it is a plain capsule that takes no
/// touches, for the Flutter row to be drawn over.
class GlassBarSurface extends StatefulWidget {
  const GlassBarSurface({
    super.key,
    this.plain = false,
    this.selected = HomeTab.home,
    this.onTap,
    this.messageBadge = 0,
    this.followBadge = 0,
    this.onNative,
  });

  /// Draws the plain fill on iOS too, for the moments Flutter blurs over the bar.
  final bool plain;

  final HomeTab selected;
  final ValueChanged<HomeTab>? onTap;

  /// The red counts on 消息 and 关注, as `HomeTabBar`'s.
  final int messageBadge;
  final int followBadge;

  /// Told once iOS has made the tab bar: from then on it draws the places and takes their taps while not [plain].
  final VoidCallback? onNative;

  @override
  State<GlassBarSurface> createState() => _GlassBarSurfaceState();
}

class _GlassBarSurfaceState extends State<GlassBarSurface> {
  static bool get _native => defaultTargetPlatform == TargetPlatform.iOS && !kIsWeb;

  /// The places' pictures, drawn once for the native bar; null until then, and for good when they can't be.
  List<Map<String, Object?>>? _items;

  /// The tone [_items] were drawn in: 发布 keeps its own colours, which differ at night.
  bool? _itemsDark;
  double _scale = 3;

  MethodChannel? _channel;

  /// Pictures drawn again while iOS was still making the view: it was made with the old ones.
  bool _itemsStale = false;

  /// The native view draws nothing until iOS has made it; the plain capsule stands in, so a launch never shows the
  /// bar bare.
  bool _made = false;

  /// The bar's count of its own taps, as its last `select` gave it: an `update` carries it back, so the bar can tell
  /// an echo from before a newer tap.
  int _tap = 0;
  String? _pushed;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scale = MediaQuery.devicePixelRatioOf(context);
    if (_native && _itemsDark != BiliTheme.dark) unawaited(_draw());
  }

  @override
  void didUpdateWidget(GlassBarSurface old) {
    super.didUpdateWidget(old);
    if (_native && _itemsDark != BiliTheme.dark) unawaited(_draw());
    _push();
  }

  @override
  void dispose() {
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  String? _badge(HomeTab tab) {
    final count = switch (tab) {
      HomeTab.messages => widget.messageBadge,
      HomeTab.follow => widget.followBadge,
      _ => 0,
    };
    return count > 0 ? TabCount.label(count) : null;
  }

  static Future<Uint8List> _png(CustomPainter painter, double side, double scale) async {
    final recorder = ui.PictureRecorder();
    painter.paint(Canvas(recorder)..scale(scale), Size.square(side));
    final picture = recorder.endRecording();
    final pixels = (side * scale).ceil();
    final image = await picture.toImage(pixels, pixels);
    picture.dispose();
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (data == null) throw StateError('no png');
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  /// The stock glyphs as the bar's own pictures: the bar colours them itself (only their shape is kept), 发布 keeps
  /// its pink square and selects nothing.
  Future<void> _draw() async {
    final dark = _itemsDark = BiliTheme.dark;
    final scale = _scale;
    try {
      final items = <Map<String, Object?>>[];
      for (final tab in HomeTab.values) {
        final post = tab == HomeTab.post;
        Future<Uint8List> glyph(bool selected) => post
            ? _png(PostButtonPainter(), GlassBarTheme.post, scale)
            : _png(HomeTabGlyphPainter(tab, selected: selected, color: TabIconTheme.ink), GlassBarTheme.glyph, scale);
        items.add({
          'label': post ? null : tab.label,
          'name': tab.label,
          'icon': await glyph(false),
          'selectedIcon': post ? null : await glyph(true),
          'scale': scale,
          'original': post,
          'selects': !post,
        });
      }
      if (!mounted || dark != _itemsDark) return;
      final first = _items == null;
      setState(() => _items = items);
      if (first) return;
      if (_channel == null) {
        _itemsStale = true;
      } else {
        unawaited(_invoke('update', {'items': items}));
      }
    } catch (error) {
      Logger.shared.warn(LogCategory.ui, 'glass bar pictures not drawn', {'error': '${error.runtimeType}'});
    }
  }

  Map<String, Object?> get _state => {
    'selected': widget.selected.index,
    'badges': [for (final tab in HomeTab.values) _badge(tab)],
    'tint': TabIconTheme.selectedInk.toARGB32(),
    'tap': _tap,
  };

  /// Sends what the bar shows when it differs from what it was last sent.
  void _push() {
    if (_channel == null) return;
    final state = _state;
    final text = '$state';
    if (text == _pushed) return;
    _pushed = text;
    unawaited(_invoke('update', state));
  }

  Future<void> _invoke(String method, Map<String, Object?> arguments) async {
    try {
      await _channel?.invokeMethod<void>(method, arguments);
    } on PlatformException catch (error) {
      Logger.shared.warn(LogCategory.ui, 'glass bar call failed', {'method': method, 'code': error.code});
    } on MissingPluginException {
      Logger.shared.warn(LogCategory.ui, 'glass bar call failed', {'method': method, 'code': 'missing'});
    }
  }

  Future<void> _onCall(MethodCall call) async {
    if (call.method != 'select') return;
    final arguments = call.arguments;
    if (arguments is! Map) return;
    final index = arguments['index'];
    final tap = arguments['tap'];
    if (index is! int || tap is! int || index < 0 || index >= HomeTab.values.length) return;
    _tap = tap;
    widget.onTap?.call(HomeTab.values[index]);
  }

  void _created(int id) {
    if (!mounted) return;
    _channel = MethodChannel('${GlassBar.viewType}/$id')..setMethodCallHandler(_onCall);
    setState(() => _made = true);
    if (_itemsStale) {
      _itemsStale = false;
      unawaited(_invoke('update', {'items': _items}));
    }
    _push();
    widget.onNative?.call();
  }

  @override
  Widget build(BuildContext context) {
    final capsule = IgnorePointer(
      child: Padding(
        padding: const EdgeInsets.all(GlassBarTheme.room),
        child: DecoratedBox(
          key: const ValueKey('glass-bar-plain'),
          decoration: ShapeDecoration(
            color: GlassBarTheme.plainFill,
            shape: StadiumBorder(
              side: BorderSide(color: GlassBarTheme.plainRim, width: GlassBarTheme.plainRimWidth),
            ),
          ),
        ),
      ),
    );
    final items = _items;
    if (!_native || items == null) return capsule;
    return Stack(
      fit: StackFit.expand,
      children: [
        // Kept while plain, only left out of the frame: a view made again would leave the bar bare for the frames
        // it takes to come up.
        Offstage(
          offstage: widget.plain,
          // Nothing is clipped away: this only leaves touches in the room round the capsule to the page.
          child: ClipPath(
            clipper: const _CapsuleClipper(),
            clipBehavior: Clip.none,
            child: UiKitView(
              key: const ValueKey('glass-bar-native'),
              viewType: GlassBar.viewType,
              creationParams: <String, Object?>{
                'inset': GlassBarTheme.room,
                'margin': GlassBarTheme.barMargin,
                'items': items,
                ..._state,
              },
              creationParamsCodec: const StandardMessageCodec(),
              // The bar takes every touch that starts on it at once: its lens follows the finger.
              gestureRecognizers: const {Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new)},
              onPlatformViewCreated: _created,
            ),
          ),
        ),
        if (widget.plain || !_made) capsule,
      ],
    );
  }
}

class _CapsuleClipper extends CustomClipper<Path> {
  const _CapsuleClipper();

  @override
  Path getClip(Size size) {
    final capsule = (Offset.zero & size).deflate(GlassBarTheme.room);
    return Path()..addRRect(RRect.fromRectAndRadius(capsule, Radius.circular(capsule.height / 2)));
  }

  @override
  bool shouldReclip(_CapsuleClipper oldClipper) => false;
}

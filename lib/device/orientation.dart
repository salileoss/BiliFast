import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:flutter/foundation.dart';

import '../app/form_factor.dart';
import '../video/player_prefs.dart';
import 'device_controls.dart';
import 'orientation_host.dart';

enum Presentation {
  inline,
  landscape,

  /// 竖屏: a vertical video full screen, the phone upright.
  vertical;

  bool get fullScreen => this != inline;
}

/// What the page's video takes for full screen.
enum _Takes {
  /// Hangs on a shape not known yet: turns are only recorded, and a full screen asked for waits for it.
  awaited,

  /// 竖屏, and the phone's turns don't take it to landscape.
  vertical,

  /// Landscape, turning with the phone: every video while 竖屏 takes no upright one.
  landscape,
}

/// Full screen is the same page laid out again, never a new route. The rules live here; the host only applies masks
/// and reports the phone's orientation. Without a host (Windows) every move applies at once.
///
/// The iPad (read from [FormFactor.device] at each move) turns freely on every screen and is never asked to rotate:
/// full screen is entered and left only by the controls, in whichever way the iPad is held, and has no 竖屏 (an
/// upright video's full screen is [Presentation.landscape]). Its lock only shows as on.
///
/// On the iPhone an upright video's full screen is 竖屏 unless 竖屏模式设置 (173) turns that off; then it is landscape,
/// pillarboxed, and turns with the phone as a wide one does. With it on, until the page's video has a shape a turn
/// moves nothing and full screen waits for it, so the shape decides as if it had been known all along.
class OrientationController extends ChangeNotifier {
  OrientationController({
    DeviceControls? controls,
    OrientationHost? host,
    Logger? logger,
    bool Function()? verticalFullScreen,
  }) : controls = controls ?? NoDeviceControls(),
       _host = host,
       _logger = logger ?? Logger.shared,
       _readVerticalFullScreen = verticalFullScreen ?? (() => PlayerPrefs.shared.verticalFullScreen) {
    if (host != null) {
      _subscriptions = [
        host.deviceOrientations.listen(_deviceOrientationChanged),
        host.refusals.listen((refusal) => _refused(refusal.request, refusal.error)),
      ];
    }
  }

  final DeviceControls controls;
  final OrientationHost? _host;
  final Logger _logger;
  final bool Function() _readVerticalFullScreen;
  List<StreamSubscription<Object?>> _subscriptions = const [];

  Presentation get presentation => _presentation;
  Presentation _presentation = Presentation.inline;

  /// The lock: turning the phone does nothing while it is on; it ends with the page, or when another page begins. On
  /// the iPhone's landscape full screen it is 锁屏 as well, where only the padlocks answer (`PlayerUi.screenLocked`),
  /// and leaving landscape ends it. The iPad's turns never change the presentation, so there it changes nothing.
  bool get locked => _locked;
  bool _locked = false;

  /// Null while the page's video has no shape yet; with no page, false.
  bool? get videoIsVertical => _videoIsVertical;
  bool? _videoIsVertical = false;

  /// Whether an upright video's full screen is 竖屏: on the iPhone, as 竖屏模式设置 was when the page began, so a change
  /// in 设置 applies from the next page. With no page, as it is now, which the next begin will read.
  bool get uprightTakesVertical => !_pad && (_owner == null ? _readVerticalFullScreen() : _verticalChosen);
  bool _verticalChosen = true;

  /// The page's video goes to 竖屏 for full screen rather than landscape, and the phone's turns don't take it there.
  bool get takesVertical => _takes == _Takes.vertical;

  bool get _shapeAwaited => _takes == _Takes.awaited;

  _Takes get _takes => !uprightTakesVertical
      ? _Takes.landscape
      : switch (_videoIsVertical) {
          null => _Takes.awaited,
          true => _Takes.vertical,
          false => _Takes.landscape,
        };

  /// Full screen was asked for while [_shapeAwaited]; taken once the shape is known, unless another move comes first.
  bool _fullScreenOwed = false;

  /// Whether turns are drawn by Flutter rather than animated by the system: the 开发者 choice 旋转动画, armed only
  /// while a page owns the orientation, since only that page draws them. Always off without a host.
  bool get turnTakeover => _turnTakeover;
  bool _turnTakeover = false;
  int _takeoverSends = 0;

  /// The 开发者 choice (自绘 when true), armed or not.
  bool get turnTakeoverChosen => _takeoverChosen;
  bool _takeoverChosen = false;

  /// What the host was last sent.
  bool _sent = false;

  /// A send failed, so the host may be in either state: the next sync goes out whatever it carries.
  bool _sentUnknown = false;

  /// The taken-over turns as the system starts them; empty without a host or while [turnTakeover] is off.
  Stream<TurnStart> get turns => _host?.turns ?? const Stream.empty();

  /// The 开发者 choice; the host has it while a page owns the orientation.
  Future<void> setTurnTakeover(bool enabled) {
    _takeoverChosen = enabled;
    return _syncTakeover();
  }

  /// Queued with the requests, so a request made after a change goes out after it: an exit with no page to draw it
  /// gets the system's turn rather than a still picture.
  Future<void> _syncTakeover() {
    final host = _host;
    final armed = _takeoverChosen && _owner != null && !_pad;
    if (host == null || (armed == _sent && !_sentUnknown)) return Future.value();
    _turnTakeover = armed;
    _sent = armed;
    _sentUnknown = false;
    final send = ++_takeoverSends;
    return _hostQueue = _hostQueue.then((_) async {
      try {
        await host.setTurnTakeover(armed);
      } catch (error) {
        if (send == _takeoverSends) {
          _turnTakeover = false;
          _sentUnknown = true;
        }
        _hostFailed(error);
      }
    });
  }

  /// The first frame of taken-over [turn] is drawn, so the host can drop its still picture.
  void turnDrawn(int turn) => _host?.turnDrawn(turn).catchError(_hostFailed);

  Object? _owner;
  bool _observing = false;
  PhoneOrientation? _lastDeviceOrientation;

  /// Landscape was entered by the button with the phone flat or upright. Lifting it off the table reports portrait
  /// before anyone has turned it, so portrait only exits once the phone has really been landscape.
  bool _awaitingLandscape = false;

  /// Bumped by every move, so a late refusal cannot undo a newer one.
  int _requests = 0;
  ({int request, Presentation previous, Presentation next})? _lastMove;
  Future<void> _hostQueue = Future.value();

  /// The most recent begin wins. A page shown again calls it too, so its own vertical flag comes back and
  /// 竖屏模式设置 is read again. [videoIsVertical] is null until the page's video has a shape.
  void begin(Object owner, {required bool? videoIsVertical}) {
    var exited = false;
    final wasAwaited = identical(_owner, owner) && _shapeAwaited;
    if (!identical(_owner, owner)) {
      _dropOwedFullScreen('covered');
      if (_owner != null) {
        // The previous page is covered or being popped: its lock and full screen are not this page's. Neither page
        // draws that exit, so it goes out unowned.
        _locked = false;
        _owner = null;
        if (_presentation != Presentation.inline) {
          exitToInline();
          exited = true;
        }
      }
      _owner = owner;
    }
    // After such an exit the takeover waits for this page's first move: armed now, it could reach the host before
    // the exit's turn has started.
    if (!exited) unawaited(_syncTakeover());
    _videoIsVertical = videoIsVertical;
    _verticalChosen = _readVerticalFullScreen();
    if (!_observing) {
      _observing = true;
      if (!_pad) _host?.setOrientationEvents(true).catchError(_hostFailed);
    }
    notifyListeners();
    if (wasAwaited && !_shapeAwaited) _waitOver();
  }

  void setVideoIsVertical(bool? vertical, {required Object owner}) {
    if (!identical(_owner, owner)) return;
    final wasAwaited = _shapeAwaited;
    _videoIsVertical = vertical;
    notifyListeners();
    if (wasAwaited && !_shapeAwaited) _waitOver();
  }

  /// Nothing waits on the shape any more, whether it came in or 竖屏 stopped taking upright videos: a full screen
  /// asked for meanwhile is taken now, else the phone's last turn is taken as it would have been then.
  void _waitOver() {
    if (_fullScreenOwed) return enterFullScreen();
    if (_lastDeviceOrientation case final orientation?) _deviceOrientationChanged(orientation);
  }

  void _dropOwedFullScreen(String why) {
    if (!_fullScreenOwed) return;
    _fullScreenOwed = false;
    _logger.info(LogCategory.ui, 'full screen dropped', {'why': why});
  }

  /// Does nothing unless [owner] began last.
  void end(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = null;
    unawaited(_syncTakeover());
    if (_observing) {
      _observing = false;
      _lastDeviceOrientation = null;
      if (!_pad) _host?.setOrientationEvents(false).catchError(_hostFailed);
    }
    _locked = false;
    _videoIsVertical = false;
    _dropOwedFullScreen('ended');
    if (_presentation != Presentation.inline) exitToInline();
    notifyListeners();
  }

  void toggleLock() {
    _locked = !_locked;
    notifyListeners();
    // Locked landscape keeps the side it is on, so the mask changes with the lock.
    if (_presentation == Presentation.landscape) _apply(_requests);
  }

  void enterLandscape() {
    _awaitingLandscape = !(_lastDeviceOrientation?.isLandscape ?? false);
    _move(Presentation.landscape);
    final host = _host;
    if (host == null || !_awaitingLandscape || _pad) return;
    // The last event may be older than the phone's turn, so ask.
    final request = _requests;
    host.deviceOrientation().then((orientation) {
      if (request == _requests && orientation.isLandscape) _awaitingLandscape = false;
    }, onError: _hostFailed);
  }

  void enterVertical() => _move(_pad ? Presentation.landscape : Presentation.vertical);

  /// The full screen the page's video takes: 竖屏 for an upright one on the iPhone unless 竖屏模式设置 is off, else
  /// landscape. Asked for before the video's shape is known, it waits for it.
  void enterFullScreen() {
    switch (_takes) {
      case _Takes.awaited:
        _fullScreenOwed = true;
        _logger.info(LogCategory.ui, 'full screen waits for the shape');
      case _Takes.vertical:
        enterVertical();
      case _Takes.landscape:
        enterLandscape();
    }
  }

  void exitToInline() => _move(Presentation.inline);

  @override
  void dispose() {
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
    super.dispose();
  }

  void _deviceOrientationChanged(PhoneOrientation orientation) {
    // Events still in flight after end belong to no page.
    if (!_observing) return;
    _lastDeviceOrientation = orientation;
    if (orientation.isLandscape) _awaitingLandscape = false;
    if (_locked || _pad) return;
    switch (_presentation) {
      case Presentation.inline when orientation.isLandscape && _takes == _Takes.landscape:
        _move(Presentation.landscape);
      // Whatever the video, so landscape never holds one whose own full screen is 竖屏.
      case Presentation.landscape when orientation == PhoneOrientation.portrait && !_awaitingLandscape:
        exitToInline();
      default:
        break;
    }
  }

  /// Asks the host again even when the presentation is unchanged, so a refused rotation can be retried.
  void _move(Presentation next) {
    _fullScreenOwed = false;
    unawaited(_syncTakeover());
    final previous = _presentation;
    if (next != previous) {
      _logger.info(LogCategory.ui, 'presentation', {'from': previous.name, 'to': next.name});
      _present(next);
    }
    if (next == Presentation.inline) _awaitingLandscape = false;
    final request = ++_requests;
    _lastMove = (request: request, previous: previous, next: next);
    _apply(request);
  }

  void _refused(int request, String error) {
    _logger.warn(LogCategory.ui, 'orientation request refused', {'error': error});
    _revert(request, 'rotation refused');
  }

  /// A failed request leaves the screen as it was, so the presentation goes back to match it.
  void _revert(int request, String reason) {
    final move = _lastMove;
    if (move == null || request != _requests || move.request != request) return;
    // Going back inline is never undone: the page may be closing, and portrait is the safe state.
    if (_presentation != move.next || move.next == Presentation.inline || move.previous == move.next) return;
    _logger.info(LogCategory.ui, 'presentation', {'from': move.next.name, 'to': move.previous.name, 'reason': reason});
    _present(move.previous);
    if (move.previous == Presentation.inline) _awaitingLandscape = false;
    _apply(request);
  }

  void _present(Presentation next) {
    final wasFullScreen = _presentation.fullScreen;
    _presentation = next;
    // The iPhone's lock is 锁屏 in landscape, where only its padlocks show. Leaving landscape any other way (the
    // failure screen's back, a page going inline) would carry it, unseen, into the small player and the next full
    // screen.
    if (next != Presentation.landscape && !_pad) _locked = false;
    if (next.fullScreen != wasFullScreen) {
      (next.fullScreen ? controls.enterFullScreen() : controls.leaveFullScreen()).catchError(_controlsFailed);
    }
    notifyListeners();
  }

  /// Requests go out in order, so the last one sent is always the latest presentation's.
  void _apply(int request) {
    final host = _host;
    if (host == null || _pad) return;
    final presentation = _presentation;
    final locked = _locked;
    _hostQueue = _hostQueue.then((_) async {
      try {
        await host.requestOrientations(request, await _mask(host, presentation, locked: locked));
      } catch (error) {
        _hostFailed(error);
        _revert(request, 'request failed');
      }
    });
  }

  static Future<OrientationMask> _mask(OrientationHost host, Presentation presentation, {required bool locked}) async {
    switch (presentation) {
      case Presentation.inline || Presentation.vertical:
        return OrientationMask.portrait;
      case Presentation.landscape:
        // Locked in landscape keeps the side it is on rather than flipping with the phone.
        if (!locked) return OrientationMask.landscape;
        return switch (await host.interfaceOrientation()) {
          ScreenOrientation.landscapeLeft => OrientationMask.landscapeLeft,
          ScreenOrientation.landscapeRight => OrientationMask.landscapeRight,
          _ => OrientationMask.landscape,
        };
    }
  }

  static bool get _pad => FormFactor.device.isPad;

  void _hostFailed(Object error) => _logger.warn(LogCategory.ui, 'orientation host failed', {'error': '$error'});

  void _controlsFailed(Object error) =>
      _logger.warn(LogCategory.ui, 'full screen device controls failed', {'error': '$error'});
}

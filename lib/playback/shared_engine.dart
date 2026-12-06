import 'dart:async';

import 'package:bili_core/devlog.dart';
import 'package:bili_core/engine.dart';

/// A node as this run's playbacks last reported it: its state (healthy, untested, blocked or banned; null when no
/// report gave one), and its last measured first byte and speed, 0 until measured.
typedef SeenNode = ({String? state, double firstByteMs, double bps});

/// The one engine isolate and local server every page's controller plays through, as the Swift app's AVPlayers
/// shared one engine. Each controller holds an [EngineLease] on it. Once the isolate is gone, the next [lease] starts
/// one replacement, which every controller's own recovery (a lease asked for again) then moves onto. 设置's CDN 节点
/// is kept here, so a replacement starts on it too.
final class SharedEngine {
  SharedEngine(this._start, {Logger? logger}) : _logger = logger ?? Logger.shared;

  final Future<PlaybackEngine> Function() _start;
  final Logger _logger;
  PlaybackEngine? _engine;
  Future<PlaybackEngine>? _starting;
  NodeMode? _nodeMode;
  ({PlaybackEngine engine, Future<bool> answer})? _probe;
  bool _lost = false;
  bool _disposed = false;

  /// The lease whose [EngineLease.warmFast] is the engine's latest, and that call: a newer one replaces it on the
  /// engine, so only its lease may cancel it.
  ({EngineLease lease, int call})? _warming;
  int _warmCalls = 0;

  /// The engine running now; null before the first start finished and once it is gone.
  PlaybackEngine? get running => _engine;

  final _seen = <String, SeenNode>{};

  /// Every node the playbacks on this run's shared engines have reported in their stats, by node; for 开发者's 状态.
  Map<String, SeenNode> get seenNodes => Map.unmodifiable(_seen);

  /// A new session's report reads 0 for a node it hasn't measured yet, so earlier measurements are kept until a new
  /// one comes.
  void _noteStats(EngineSnapshot snapshot) {
    final timings = {for (final timing in snapshot.nodes) timing.node: timing.firstByteMs};
    for (final node in {...timings.keys, for (final status in snapshot.nodeStates) status.node}) {
      final status = NodeStatus.best(node, snapshot.nodeStates);
      final known = _seen[node];
      final firstByte = timings[node] ?? 0;
      final bps = status?.bps ?? 0;
      _seen[node] = (
        state: status?.state ?? known?.state,
        firstByteMs: firstByte.isFinite && firstByte > 0 ? firstByte : known?.firstByteMs ?? 0,
        bps: bps > 0 ? bps : known?.bps ?? 0,
      );
    }
  }

  /// The running engine, started first when there is none. Callers while a start is out share it.
  Future<PlaybackEngine> current() {
    if (_disposed) return Future.error(const RipperError(RipperErrorKind.closed));
    final engine = _engine;
    if (engine != null) return Future.value(engine);
    return _starting ??= _startOne();
  }

  Future<PlaybackEngine> _startOne() async {
    try {
      final engine = await _start();
      if (_disposed) {
        unawaited(engine.dispose().catchError((Object _) {}));
        throw const RipperError(RipperErrorKind.closed);
      }
      _engine = engine;
      if (_nodeMode case final mode?) engine.setNodeMode(mode);
      // An engine's fatal reports end when it does, a crashed isolate's included.
      engine.fatals.listen(null, onDone: () => _gone(engine), onError: (Object _) {});
      engine.stats.listen(_noteStats, onError: (Object _) {});
      if (_lost) {
        _lost = false;
        _logger.info(LogCategory.engine, 'shared engine replaced');
      }
      return engine;
    } finally {
      _starting = null;
    }
  }

  /// One controller's hold on the running engine, started first when none runs.
  Future<EngineLease> lease() async => EngineLease._(this, await current());

  void _gone(PlaybackEngine engine) {
    if (!identical(_engine, engine)) return;
    _engine = null;
    _lost = !_disposed;
    if (_lost) _logger.error(LogCategory.engine, 'shared engine closed, the next page starts a new one');
    unawaited(engine.dispose().catchError((Object _) {}));
  }

  /// 设置's CDN 节点, for the engine running now and any that replaces it.
  void setNodeMode(NodeMode mode) {
    _nodeMode = mode;
    _engine?.setNodeMode(mode);
  }

  /// A memory warning: every playback on the engine trims its prefetch, once however many pages are open.
  void dropCache() => _engine?.dropCache();

  /// The phone's network path changed: the engine's node health starts over, once for every page.
  Future<void> networkChanged({required bool interfaceChanged}) async {
    final engine = _engine;
    if (engine == null) return;
    try {
      await engine.networkChanged(interfaceChanged: interfaceChanged);
    } catch (error) {
      _logger.warn(LogCategory.engine, 'network change not taken', {'error': '$error'});
    }
  }

  /// One probe of the local server at a time: the pages that ask while one is out (every page at once, on coming
  /// back to the foreground) share its answer.
  Future<bool> _ensureServing(PlaybackEngine engine) {
    final probe = _probe;
    if (probe != null && identical(probe.engine, engine)) return probe.answer;
    final answer = engine.ensureServing();
    final asked = (engine: engine, answer: answer);
    _probe = asked;
    void done() {
      if (identical(_probe, asked)) _probe = null;
    }

    unawaited(answer.then<void>((_) => done(), onError: (Object _) => done()));
    return answer;
  }

  Future<void> dispose() async {
    _disposed = true;
    final engine = _engine;
    _engine = null;
    await engine?.dispose();
  }
}

/// One controller's hold on the [SharedEngine]: every call goes to the engine it was given. [dispose] releases the
/// sources this lease prepared and leaves the engine running for the other pages. A call that finds the engine gone
/// tells the shared engine, so the next lease starts a new one.
final class EngineLease implements PlaybackEngine {
  EngineLease._(this._shared, this.engine);

  final SharedEngine _shared;

  /// The engine running when the lease was taken.
  final PlaybackEngine engine;
  final _tokens = <String>{};
  bool _released = false;

  /// Sources prepared through this lease and not yet released.
  Set<String> get tokens => Set.unmodifiable(_tokens);

  Future<T> _call<T>(Future<T> Function() call) async {
    if (_released) throw const RipperError(RipperErrorKind.closed);
    try {
      return await call();
    } on RipperError catch (error) {
      if (error.kind == RipperErrorKind.closed) _shared._gone(engine);
      rethrow;
    }
  }

  @override
  Future<PreparedSource> prepare(PlaybackRequest request) async {
    final source = await _call(() => engine.prepare(request));
    // Let go while it was preparing: nothing will release this source through the lease now, so it goes at once.
    if (_released) {
      unawaited(engine.release(source.token).catchError((Object _) {}));
    } else {
      _tokens.add(source.token);
    }
    return source;
  }

  @override
  Future<PreparedSource> prepareLocal(LocalPlaybackRequest request) async {
    final source = await _call(() => engine.prepareLocal(request));
    if (_released) {
      unawaited(
        engine.release(source.token).catchError((Object error) {
          _shared._logger.debug(LogCategory.engine, 'release failed', {'error': '${error.runtimeType}'});
        }),
      );
    } else {
      _tokens.add(source.token);
    }
    return source;
  }

  @override
  Future<void> startDownload(DownloadRequest request) => _call(() => engine.startDownload(request));

  @override
  Future<DownloadGaps> stopDownload(String id) => _call(() => engine.stopDownload(id));

  @override
  Future<void> replaceDownloadUrls(
    String id,
    TrackKind track, {
    required String primary,
    required List<String> backups,
  }) => _call(() => engine.replaceDownloadUrls(id, track, primary: primary, backups: backups));

  @override
  Stream<DownloadEvent> get downloads => engine.downloads;

  @override
  Future<void> release(String token) {
    if (_released) return Future.value();
    _tokens.remove(token);
    return _call(() => engine.release(token));
  }

  /// A token released while its file is made (a new part, the page gone, this lease let go) answers as closed: that is
  /// the token's end, not the engine's, so the other pages' playback isn't torn down for it.
  @override
  Future<Uri> prepareFast(String token) async {
    if (_released) throw const RipperError(RipperErrorKind.closed);
    try {
      return await engine.prepareFast(token);
    } on RipperError catch (error) {
      if (error.kind == RipperErrorKind.closed && !_released && _tokens.contains(token)) _shared._gone(engine);
      rethrow;
    }
  }

  @override
  Future<void> warmFast(PlaybackRequest request) async {
    if (_released) throw const RipperError(RipperErrorKind.closed);
    final call = ++_shared._warmCalls;
    _shared._warming = (lease: this, call: call);
    try {
      await engine.warmFast(request);
    } finally {
      if (_shared._warming?.call == call) _shared._warming = null;
    }
  }

  /// Only this lease's own warm, still the engine's latest: another page's that replaced it is left running.
  @override
  void cancelWarmFast() {
    if (_released || !identical(_shared._warming?.lease, this)) return;
    _shared._warming = null;
    engine.cancelWarmFast();
  }

  @override
  Future<void> primed(String token) async {
    if (_released) throw const RipperError(RipperErrorKind.closed);
    try {
      await engine.primed(token);
    } on RipperError catch (error) {
      if (error.kind == RipperErrorKind.closed && !_released && _tokens.contains(token)) _shared._gone(engine);
      rethrow;
    }
  }

  @override
  Future<void> replaceUrls(String token, TrackKind track, {required String primary, required List<String> backups}) =>
      _call(() => engine.replaceUrls(token, track, primary: primary, backups: backups));

  @override
  Future<void> networkChanged({required bool interfaceChanged}) =>
      _call(() => engine.networkChanged(interfaceChanged: interfaceChanged));

  @override
  void updatePlayhead(String token, {required double seconds, required double rate}) {
    if (!_released) engine.updatePlayhead(token, seconds: seconds, rate: rate);
  }

  @override
  void reportBuffer(String token, {required double aheadSeconds, required bool playing}) {
    if (!_released) engine.reportBuffer(token, aheadSeconds: aheadSeconds, playing: playing);
  }

  @override
  void reportStall(String token) {
    if (!_released) engine.reportStall(token);
  }

  /// Nothing: a memory warning drops the shared engine's cache once ([SharedEngine.dropCache], from AppPlayback),
  /// not once per page.
  @override
  void dropCache() {}

  @override
  void dropPrefetch(String token) {
    if (!_released) engine.dropPrefetch(token);
  }

  @override
  void setIdle(String token, bool idle) {
    if (!_released) engine.setIdle(token, idle);
  }

  @override
  void hint(String token, double? seconds) {
    if (!_released) engine.hint(token, seconds);
  }

  @override
  void preconnect(List<String> urls) {
    if (!_released) engine.preconnect(urls);
  }

  @override
  void promote(String token, {required double startSeconds}) {
    if (!_released) engine.promote(token, startSeconds: startSeconds);
  }

  /// The CDN 节点 is the app's, not a page's.
  @override
  void setNodeMode(NodeMode mode) => _shared.setNodeMode(mode);

  @override
  Stream<FatalReport> get fatals => engine.fatals;

  @override
  Stream<EngineSnapshot> get stats => engine.stats;

  @override
  Future<bool> ensureServing() => _call(() => _shared._ensureServing(engine));

  @override
  int get serverGeneration => engine.serverGeneration;

  @override
  Future<void> dispose() async {
    if (_released) return;
    cancelWarmFast();
    _released = true;
    final tokens = List.of(_tokens);
    _tokens.clear();
    for (final token in tokens) {
      try {
        await engine.release(token);
      } catch (error) {
        // A gone engine took them with it.
        if (error is RipperError && error.kind == RipperErrorKind.closed) continue;
        _shared._logger.warn(LogCategory.engine, 'release failed', {'error': '$error'});
      }
    }
  }
}

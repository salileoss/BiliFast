import 'dart:async';
import 'dart:isolate';

import '../api/models.dart';
import '../devlog/log_event.dart';
import '../devlog/logger.dart';
import '../local_http/local_server.dart';
import '../local_http/playback_router.dart';
import '../shared/clock.dart';
import 'auto_concurrency.dart';
import 'cancel.dart';
import 'flat_source.dart';
import 'fragment_cache.dart';
import 'local_source.dart';
import 'log_forwarding.dart';
import 'node_catalog.dart';
import 'node_memory.dart';
import 'node_memory_store.dart';
import 'offline_download.dart';
import 'offline_types.dart';
import 'playback_builder.dart';
import 'playback_engine.dart';
import 'ripper_config.dart';
import 'ripper_session.dart';
import 'transport.dart';

final class EngineOptions {
  const EngineOptions({
    this.nodeMode = NodeMode.overseas,
    this.policy = MediaURLPolicy.bilibili,
    this.config = const RipperConfig(),
    this.statsInterval = const Duration(seconds: 1),
    this.directPrepareSeconds = 20,
    this.forwardDebugLogs = false,
    this.nodeMemoryPath,
    this.flatFormat = const FlatFormat(),
  });

  /// The nodes sessions start on; [PlaybackEngine.setNodeMode] changes them for the sessions prepared after it.
  final NodeMode nodeMode;
  final MediaURLPolicy policy;
  final RipperConfig config;
  final Duration statsInterval;

  /// The whole direct-mode header fetch (`PlaybackController.directPrepareSeconds`).
  final double directPrepareSeconds;

  /// The engine's debug events (every piece and attempt) reach the UI isolate's log too; for dev builds.
  final bool forwardDebugLogs;

  /// Where the engine keeps what it measured about each node between launches ([NodeMemory]); null forgets it all
  /// at the end of each session, as Swift did.
  final String? nodeMemoryPath;

  /// What [PlaybackEngine.prepareFast]'s file is made with; tests give fakes.
  final FlatFormat flatFormat;
}

/// [PlaybackEngine] over a background isolate that owns the transport, the sessions and the local server.
final class IsolatePlaybackEngine implements PlaybackEngine {
  IsolatePlaybackEngine._(this._events);

  /// [transportFactory] runs inside the engine isolate. A second transport from it carries direct mode's
  /// header requests, so they don't ride the engine's warm connections (as in Swift).
  static Future<IsolatePlaybackEngine> start({
    required RangeTransport Function() transportFactory,
    EngineOptions options = const EngineOptions(),
  }) async {
    final engine = IsolatePlaybackEngine._(ReceivePort('engine'));
    engine._events.listen(engine._receive);
    try {
      engine._isolate = await Isolate.spawn(
        _engineMain,
        _Boot(engine._events.sendPort, transportFactory, options),
        debugName: 'engine',
        errorsAreFatal: false,
        onExit: engine._events.sendPort,
        onError: engine._events.sendPort,
      );
      await engine._ready.future;
    } catch (_) {
      engine._shutdown();
      rethrow;
    }
    return engine;
  }

  final ReceivePort _events;
  Isolate? _isolate;
  SendPort? _commands;
  final _ready = Completer<void>();
  final _pending = <int, Completer<Object?>>{};
  int _nextId = 0;
  bool _closed = false;
  final _stats = StreamController<EngineSnapshot>.broadcast();
  final _fatals = StreamController<FatalReport>.broadcast();
  final _downloads = StreamController<DownloadEvent>.broadcast();

  @override
  Stream<EngineSnapshot> get stats => _stats.stream;

  @override
  Stream<DownloadEvent> get downloads => _downloads.stream;

  @override
  Stream<FatalReport> get fatals => _fatals.stream;

  @override
  Future<PreparedSource> prepare(PlaybackRequest request) async =>
      await _call((id) => _Prepare(id, request)) as PreparedSource;

  @override
  Future<void> release(String token) => _call((id) => _Release(id, token));

  @override
  Future<Uri> prepareFast(String token) async => await _call((id) => _PrepareFast(id, token)) as Uri;

  @override
  Future<void> primed(String token) => _call((id) => _Primed(id, token));

  @override
  Future<void> warmFast(PlaybackRequest request) => _call((id) => _WarmFast(id, request));

  @override
  void cancelWarmFast() => _notify(const _CancelWarmFast());

  @override
  Future<void> replaceUrls(String token, TrackKind track, {required String primary, required List<String> backups}) =>
      _call((id) => _ReplaceUrls(id, token, track, primary, backups));

  @override
  Future<void> networkChanged({required bool interfaceChanged}) => _call((id) => _NetworkChanged(id, interfaceChanged));

  @override
  void updatePlayhead(String token, {required double seconds, required double rate}) =>
      _notify(_Playhead(token, seconds, rate));

  @override
  void reportBuffer(String token, {required double aheadSeconds, required bool playing}) =>
      _notify(_Buffer(token, aheadSeconds, playing));

  @override
  void reportStall(String token) => _notify(_Stall(token));

  @override
  void dropCache() => _notify(const _DropCache());

  @override
  void dropPrefetch(String token) => _notify(_DropPrefetch(token));

  @override
  void setIdle(String token, bool idle) => _notify(_SetIdle(token, idle));

  @override
  void hint(String token, double? seconds) => _notify(_Hint(token, seconds));

  @override
  void preconnect(List<String> urls) => _notify(_Preconnect(List.of(urls)));

  @override
  void promote(String token, {required double startSeconds}) => _notify(_Promote(token, startSeconds));

  @override
  void setNodeMode(NodeMode mode) => _notify(_SetNodeMode(mode));

  @override
  Future<bool> ensureServing() async {
    final restarted = await _call(_EnsureServing.new) as bool;
    if (restarted) _serverGeneration++;
    return restarted;
  }

  int _serverGeneration = 0;

  @override
  int get serverGeneration => _serverGeneration;

  @override
  Future<PreparedSource> prepareLocal(LocalPlaybackRequest request) async =>
      await _call((id) => _PrepareLocal(id, request)) as PreparedSource;

  @override
  Future<void> startDownload(DownloadRequest request) => _call((id) => _StartDownload(id, request));

  @override
  Future<DownloadGaps> stopDownload(String id) async =>
      await _call((callId) => _StopDownload(callId, id)) as DownloadGaps;

  @override
  Future<void> replaceDownloadUrls(
    String id,
    TrackKind track, {
    required String primary,
    required List<String> backups,
  }) => _call((callId) => _ReplaceDownloadUrls(callId, id, track, primary, backups));

  /// For tests and the developer menu: stops the local server's listener, as iOS does to a suspended app,
  /// so [ensureServing] has something to repair.
  Future<void> debugStopServer() => _call(_StopServer.new);

  @override
  Future<void> dispose() async {
    if (_closed) return;
    try {
      await _call(_Dispose.new).timeout(const Duration(seconds: 3));
    } catch (_) {
      // Shut down below either way.
    }
    _shutdown();
  }

  /// Sent on the commands port too, so a notice is handled before any command sent after it.
  void _notify(_Notice notice) {
    final commands = _commands;
    if (_closed || commands == null) return;
    commands.send(notice);
  }

  Future<Object?> _call(_Command Function(int id) make) {
    final commands = _commands;
    if (_closed || commands == null) return Future.error(const RipperError(RipperErrorKind.closed));
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    commands.send(make(id));
    return completer.future;
  }

  void _receive(Object? message) {
    switch (message) {
      case _Ready(:final commands):
        _commands = commands;
        if (!_ready.isCompleted) _ready.complete();
      case _StartFailed(:final error, :final stack):
        if (!_ready.isCompleted) _ready.completeError(error, StackTrace.fromString(stack));
      case _Reply(:final id, :final value, :final error, :final stack):
        final completer = _pending.remove(id);
        if (completer == null) return;
        if (error != null) {
          completer.completeError(error, StackTrace.fromString(stack ?? ''));
        } else {
          completer.complete(value);
        }
      case _Stats(:final snapshot):
        if (!_stats.isClosed) _stats.add(snapshot);
      case final FatalReport report:
        if (!_fatals.isClosed) _fatals.add(report);
      case final DownloadEvent event:
        if (!_downloads.isClosed) _downloads.add(event);
      case _Logs(:final events):
        ForwardingLogSink.replay(events);
      case [final error, final stack]:
        Logger.shared.error(LogCategory.engine, 'engine isolate error', {'error': '$error', 'stack': '$stack'});
      case null:
        if (!_closed) Logger.shared.error(LogCategory.engine, 'engine isolate exited');
        if (!_ready.isCompleted) _ready.completeError(const RipperError(RipperErrorKind.closed));
        _shutdown();
    }
  }

  void _shutdown() {
    _closed = true;
    final pending = _pending.values.toList();
    _pending.clear();
    for (final completer in pending) {
      completer.completeError(const RipperError(RipperErrorKind.closed));
    }
    _events.close();
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    if (!_stats.isClosed) _stats.close();
    if (!_fatals.isClosed) _fatals.close();
    if (!_downloads.isClosed) _downloads.close();
  }
}

final class _Boot {
  const _Boot(this.events, this.transportFactory, this.options);

  final SendPort events;
  final RangeTransport Function() transportFactory;
  final EngineOptions options;
}

sealed class _Command {
  const _Command(this.id);

  final int id;
}

final class _Prepare extends _Command {
  const _Prepare(super.id, this.request);

  final PlaybackRequest request;
}

final class _Primed extends _Command {
  const _Primed(super.id, this.token);

  final String token;
}

final class _PrepareFast extends _Command {
  const _PrepareFast(super.id, this.token);

  final String token;
}

final class _WarmFast extends _Command {
  const _WarmFast(super.id, this.request);

  final PlaybackRequest request;
}

final class _Release extends _Command {
  const _Release(super.id, this.token);

  final String token;
}

final class _ReplaceUrls extends _Command {
  const _ReplaceUrls(super.id, this.token, this.track, this.primary, this.backups);

  final String token;
  final TrackKind track;
  final String primary;
  final List<String> backups;
}

final class _NetworkChanged extends _Command {
  const _NetworkChanged(super.id, this.interfaceChanged);

  final bool interfaceChanged;
}

final class _PrepareLocal extends _Command {
  const _PrepareLocal(super.id, this.request);

  final LocalPlaybackRequest request;
}

final class _StartDownload extends _Command {
  const _StartDownload(super.id, this.request);

  final DownloadRequest request;
}

final class _StopDownload extends _Command {
  const _StopDownload(super.id, this.download);

  final String download;
}

final class _ReplaceDownloadUrls extends _Command {
  const _ReplaceDownloadUrls(super.id, this.download, this.track, this.primary, this.backups);

  final String download;
  final TrackKind track;
  final String primary;
  final List<String> backups;
}

final class _EnsureServing extends _Command {
  const _EnsureServing(super.id);
}

final class _StopServer extends _Command {
  const _StopServer(super.id);
}

final class _Dispose extends _Command {
  const _Dispose(super.id);
}

/// Fire and forget: no id, no reply.
sealed class _Notice {
  const _Notice();
}

final class _Playhead extends _Notice {
  const _Playhead(this.token, this.seconds, this.rate);

  final String token;
  final double seconds;
  final double rate;
}

final class _Buffer extends _Notice {
  const _Buffer(this.token, this.aheadSeconds, this.playing);

  final String token;
  final double aheadSeconds;
  final bool playing;
}

final class _Stall extends _Notice {
  const _Stall(this.token);

  final String token;
}

final class _DropCache extends _Notice {
  const _DropCache();
}

final class _DropPrefetch extends _Notice {
  const _DropPrefetch(this.token);

  final String token;
}

final class _SetIdle extends _Notice {
  const _SetIdle(this.token, this.idle);

  final String token;
  final bool idle;
}

final class _Hint extends _Notice {
  const _Hint(this.token, this.seconds);

  final String token;
  final double? seconds;
}

final class _Preconnect extends _Notice {
  const _Preconnect(this.urls);

  final List<String> urls;
}

final class _Promote extends _Notice {
  const _Promote(this.token, this.seconds);

  final String token;
  final double seconds;
}

final class _CancelWarmFast extends _Notice {
  const _CancelWarmFast();
}

final class _SetNodeMode extends _Notice {
  const _SetNodeMode(this.mode);

  final NodeMode mode;
}

final class _Ready {
  const _Ready(this.commands);

  final SendPort commands;
}

final class _StartFailed {
  const _StartFailed(this.error, this.stack);

  final Object error;
  final String stack;
}

final class _Reply {
  const _Reply(this.id, {this.value, this.error, this.stack});

  final int id;
  final Object? value;
  final Object? error;
  final String? stack;
}

final class _Stats {
  const _Stats(this.snapshot);

  final EngineSnapshot snapshot;
}

final class _Logs {
  const _Logs(this.events);

  final List<LogEvent> events;
}

/// Errors go as themselves, so the caller can switch on PlaybackError and RipperError; one that can't cross
/// isolates (it holds a native resource) goes as [fallback], a RemoteError with its text.
void _sendOr(SendPort port, Object message, Object Function() fallback) {
  try {
    port.send(message);
  } catch (_) {
    port.send(fallback());
  }
}

Future<void> _engineMain(_Boot boot) async {
  final sink = ForwardingLogSink(
    (events) => boot.events.send(_Logs(events)),
    forwardDebug: boot.options.forwardDebugLogs,
  );
  Logger.shared.add(sink);
  final host = _EngineHost(boot, sink);
  try {
    await host.start();
  } catch (error, stack) {
    sink.flush();
    Logger.shared.remove(sink);
    _sendOr(boot.events, _StartFailed(error, '$stack'), () => _StartFailed(RemoteError('$error', '$stack'), '$stack'));
    host.closeTransports();
    return;
  }
  final commands = ReceivePort('engine commands');
  host.onDisposed = commands.close;
  commands.listen((message) {
    switch (message) {
      case final _Command command:
        unawaited(host.handle(command));
      case final _Notice notice:
        host.notice(notice);
    }
  });
  boot.events.send(_Ready(commands.sendPort));
}

typedef _FastInput = ({PlaybackMode mode, PreparedPlayback prepared, FlatReader reader, FlatWindow? window});

/// A [PlaybackEngine.warmFast] running: the files it reads, by path and stream id, the playback it reads through or
/// whose build it waits on (none on headers of its own), and why it was stopped, for the log.
final class _FastWarm {
  _FastWarm(this.cancel, this.streams, this.through);

  final CancelToken cancel;
  final Set<(String, int)> streams;
  final String? through;
  String? stoppedFor;

  void stop(String reason) {
    stoppedFor ??= reason;
    cancel.cancel();
  }
}

final class _EngineHost {
  _EngineHost(this._boot, this._sink);

  final _Boot _boot;
  final ForwardingLogSink _sink;
  final _router = PlaybackRouter();
  late final LocalServer _server;
  late final RangeTransport _transport;
  RangeTransport? _directTransport;
  final _root = CancelToken();

  /// The connection count is app-wide, as in Swift: every session of this engine follows it.
  final _auto = AutoConcurrency();
  final _sessions = <String, RipperSession>{};
  final _budget = EngineBudget();

  /// Sessions prepared warm and not yet promoted: never the stats' playback, and their bytes not its speed.
  final _warmTokens = <String>{};
  final _directTokens = <String>{};
  final _localTokens = <String>{};

  /// What each playback's `fast.mp4` is built from, should it be asked for.
  final _fastInputs = <String, _FastInput>{};

  /// `fast.mp4`'s address per playback, built or building; a failed build is dropped, so a later ask tries again.
  final _fast = <String, Future<Uri>>{};
  final _fastBuilds = <String, CancelToken>{};

  /// `fast.mp4`'s heads of the last few files, whichever playback read them.
  final _kept = FragmentCache();

  _FastWarm? _warming;

  /// Direct mode's `fast.mp4` reads, which no session ends, and the playhead they keep within.
  final _directReads = <String, CancelToken>{};
  final _directWindows = <String, PlayheadWindow>{};
  final _lastDelivered = <String, int>{};
  String? _newest;
  Timer? _statsTimer;
  double _lastTickAt = 0;
  bool _disposed = false;
  void Function()? onDisposed;
  late final NodeMemoryStore? _store = switch (_options.nodeMemoryPath) {
    final String path => NodeMemoryStore(path),
    null => null,
  };
  late final NodeMemory? _memory = _store?.load();
  var _ticks = 0;
  late NodeMode _nodeMode = _options.nodeMode;
  late final _offline = OfflineDownloads(
    transport: _transport,
    auto: _auto,
    mode: () => _nodeMode,
    config: _options.config,
    policy: _options.policy,
    memory: _memory,
    emit: _boot.events.send,
  );

  EngineOptions get _options => _boot.options;

  Future<void> _refreshSignature() async {
    final memory = _memory;
    if (memory != null) memory.signature = await NodeMemoryStore.networkSignature();
  }

  void _saveMemory() {
    final memory = _memory;
    if (memory != null) _store?.save(memory);
  }

  Future<void> start() async {
    _transport = _boot.transportFactory();
    _server = await LocalServer.start(_router);
    Logger.shared.info(LogCategory.engine, 'engine started', {'transport': _transport.name, 'port': _server.port});
  }

  void closeTransports() {
    try {
      _transport.close();
    } catch (_) {
      // Never built.
    }
    _directTransport?.close();
  }

  Future<void> handle(_Command command) async {
    final port = _boot.events;
    try {
      final value = await _run(command);
      port.send(_Reply(command.id, value: value));
    } catch (error, stack) {
      _sendOr(
        port,
        _Reply(command.id, error: error, stack: '$stack'),
        () => _Reply(command.id, error: RemoteError('$error', '$stack'), stack: '$stack'),
      );
    }
    if (command is _Dispose) {
      Logger.shared.remove(_sink);
      onDisposed?.call();
    }
  }

  void notice(_Notice notice) {
    if (_disposed) return;
    switch (notice) {
      case _Playhead(:final token, :final seconds, :final rate):
        _sessions[token]?.updatePlayhead(seconds: seconds, rate: rate);
        _directWindows[token]?.update(seconds: seconds, rate: rate);
      case _Buffer(:final token, :final aheadSeconds, :final playing):
        _sessions[token]?.reportBuffer(aheadSeconds: aheadSeconds, playing: playing);
      case _Stall(:final token):
        _sessions[token]?.reportStall();
      case _DropCache():
        for (final session in _sessions.values) {
          session.dropCache();
        }
      case _DropPrefetch(:final token):
        _sessions[token]?.dropPrefetch();
      case _SetIdle(:final token, :final idle):
        _sessions[token]?.setIdle(idle);
      case _Hint(:final token, :final seconds):
        _sessions[token]?.hint(seconds);
      case _Preconnect(:final urls):
        _preconnect(urls);
      case _Promote(:final token, :final seconds):
        _promote(token, seconds);
      case _CancelWarmFast():
        _warming?.stop('cancelled');
      case _SetNodeMode(:final mode):
        _nodeMode = mode;
        Logger.shared.info(LogCategory.engine, 'node mode', {
          'mode': switch (mode) {
            MainlandNodes() => 'mainland',
            AutoNodes() => 'auto',
            OverseasNodes() => 'overseas',
            CustomNodes(:final nodes) => 'custom ${nodes.length}',
          },
        });
    }
  }

  /// Auto warms at most three hosts, favouring the current network's measurements. Regional modes keep one
  /// connection per node, three to Akamai, whose HTTP/1.1 requests each need their own connection.
  void _preconnect(List<String> urls) {
    if (urls.isEmpty) return;
    final policy = _options.policy;
    final mode = _nodeMode;
    final all = [
      if (mode is! CustomNodes) ...urls.where(policy.allowsURL),
      ...NodeCatalog.representationURLs(
        primary: urls.first,
        backups: urls.skip(1).toList(),
        mode: mode,
        policy: policy,
      ),
    ];
    final byNode = <String, Uri>{};
    for (final url in all) {
      final node = NodeCatalog.nodeKey(url);
      final uri = Uri.tryParse(url);
      if (node.isNotEmpty && uri != null) byNode.putIfAbsent(node, () => uri);
    }
    var targets = byNode.values.toList();
    if (mode is AutoNodes) {
      final priors = _memory?.priors;
      final ranked = [
        for (var index = 0; index < targets.length; index++)
          (uri: targets[index], order: index, prior: priors?.of(NodeCatalog.nodeKey('${targets[index]}'))),
      ];
      double finishMs(NodePrior? prior) =>
          prior == null || prior.bps <= 0 ? double.infinity : prior.ttfbMs + 8192 * 1000 / prior.bps;
      ranked.sort((a, b) {
        final compared = finishMs(a.prior).compareTo(finishMs(b.prior));
        return compared == 0 ? a.order.compareTo(b.order) : compared;
      });
      targets = [for (final entry in ranked.take(3)) entry.uri];
    }
    final started = MonotonicClock.system.nowMs();
    final warming = [
      for (final uri in targets)
        for (var copy = 0; copy < (mode is! AutoNodes && NodeCatalog.isAkamai('$uri') ? 3 : 1); copy++)
          warmConnection(_transport, uri),
    ];
    unawaited(
      Future.wait(warming).then((answered) {
        Logger.shared.info(LogCategory.engine, 'preconnect', {
          'nodes': targets.length,
          'requests': warming.length,
          'answered': answered.where((ok) => ok).length,
          'ms': (MonotonicClock.system.nowMs() - started).roundToDouble(),
        });
      }),
    );
  }

  Future<Object?> _run(_Command command) async {
    if (_disposed) throw const RipperError(RipperErrorKind.closed);
    switch (command) {
      case _Prepare(:final request):
        return request.mode == PlaybackMode.btr ? _prepareRipper(request) : _prepareDirect(request);
      case _PrepareFast(:final token):
        return _prepareFast(token);
      case _WarmFast(:final request):
        await _warmFast(request);
      case _Primed(:final token):
        await _primed(token);
      case _Release(:final token):
        _release(token);
      case _ReplaceUrls(:final token, :final track, :final primary, :final backups):
        _sessions[token]?.replaceUrls(track, primary: primary, backups: backups);
      case _NetworkChanged(:final interfaceChanged):
        await _refreshSignature();
        for (final session in _sessions.values) {
          session.networkChanged(interfaceChanged: interfaceChanged);
        }
        _offline.networkChanged(interfaceChanged: interfaceChanged);
      case _PrepareLocal(:final request):
        return _prepareLocal(request);
      case _StartDownload(:final request):
        await _offline.start(request);
      case _StopDownload(:final download):
        return _offline.stop(download);
      case _ReplaceDownloadUrls(:final download, :final track, :final primary, :final backups):
        _offline.replaceUrls(download, track, primary: primary, backups: backups);
      case _EnsureServing():
        return _ensureServing();
      case _StopServer():
        await _server.close();
      case _Dispose():
        await _dispose();
    }
    return null;
  }

  Future<PreparedSource> _prepareRipper(PlaybackRequest request) async {
    final choice = request.choice;
    await _refreshSignature();
    final session = RipperSession(
      sources: {
        TrackKind.video: (primary: choice.video.baseURL, backups: choice.video.backupURLs),
        TrackKind.audio: (primary: choice.audio.baseURL, backups: choice.audio.backupURLs),
      },
      mode: _nodeMode,
      transport: _transport,
      auto: _auto,
      config: _options.config,
      policy: _options.policy,
      memory: _memory,
      warm: request.warm,
    );
    try {
      final prepared = await PlaybackBuilder.prepare(
        choice,
        fetchHeaders: (kind, stream) async {
          final headers = await session.loadHeaders(kind, through: stream.indexRange.end);
          return (bytes: headers.bytes, total: headers.totalSize);
        },
      );
      if (_disposed) throw const RipperError(RipperErrorKind.closed);
      session
        ..setSegments(TrackKind.video, prepared.video.segments)
        ..setSegments(TrackKind.audio, prepared.audio.segments);
      final start = request.startSeconds;
      final segmentBytes = session.segmentBytesAt(TrackKind.video, start) ?? 0;
      final primes = _options.config.primeStart && (!request.warm || segmentBytes <= PlaybackRequest.warmPrimeMaxBytes);
      if (primes) {
        session
          ..prime(TrackKind.video, seconds: start)
          ..prime(TrackKind.audio, seconds: start);
      }
      final token = _router.register(
        PlaybackBuilder.ripperAssets(prepared, read: session.read, peakBandwidth: _options.config.peakBandwidth),
      );
      _sessions[token] = session;
      _fastInputs[token] = (
        mode: PlaybackMode.btr,
        prepared: prepared,
        reader: SessionFlatReader(session),
        window: SessionFlatWindow(session),
      );
      session.onFatal = (error) {
        if (identical(_sessions[token], session)) {
          _boot.events.send(FatalReport(token: token, message: loggableError(error)));
        }
      };
      _lastDelivered[token] = session.deliveredBytes;
      if (request.warm) {
        _warmTokens.add(token);
      } else {
        _newest = token;
      }
      _startStats();
      return PreparedSource(
        token: token,
        master: _server.url(token, 'master.m3u8'),
        video: _server.url(token, 'v.mp4'),
        audio: _server.url(token, 'a.mp4'),
        mode: PlaybackMode.btr,
        rewroteHEV1: prepared.rewroteHEV1,
        sourceEntry: prepared.sourceEntry,
        mediaHeaders: const {},
        warm: request.warm ? (segmentBytes: segmentBytes, primed: primes) : null,
      );
    } catch (_) {
      session.close();
      rethrow;
    }
  }

  void _promote(String token, double seconds) {
    if (!_warmTokens.remove(token)) return;
    final session = _sessions[token];
    if (session == null) return;
    session.promote();
    if (_options.config.primeStart) {
      session
        ..prime(TrackKind.video, seconds: seconds)
        ..prime(TrackKind.audio, seconds: seconds);
    }
    _newest = token;
    // With only the warm session left, the stats had stopped.
    _startStats();
  }

  Future<PreparedSource> _prepareDirect(PlaybackRequest request) async {
    final transport = _directTransport ??= _boot.transportFactory();
    final seconds = _options.directPrepareSeconds;
    final PreparedPlayback prepared;
    try {
      prepared = await PlaybackBuilder.within(
        seconds,
        (cancel) => PlaybackBuilder.prepareDirect(request.choice, transport: transport, cancel: cancel),
        cancel: _root,
      );
    } on CandidateTimeout {
      Logger.shared.error(LogCategory.player, 'direct headers timed out', {'seconds': seconds});
      throw const PlaybackError(PlaybackErrorKind.noSource);
    }
    if (_disposed) throw const RipperError(RipperErrorKind.closed);
    final token = _router.register(PlaybackBuilder.directAssets(prepared));
    _directTokens.add(token);
    final reads = _directReads[token] = CancelToken(_root);
    _fastInputs[token] = (
      mode: PlaybackMode.direct,
      prepared: prepared,
      reader: DirectFlatReader(transport, prepared, reads: reads),
      // From the load's second until the first playhead report, or the player would read the file through at once.
      window: _directWindows[token] = PlayheadWindow(_options.config)..jumped(request.startSeconds),
    );
    return PreparedSource(
      token: token,
      master: _server.url(token, 'master.m3u8'),
      video: Uri.parse(prepared.video.mediaUrl),
      audio: Uri.parse(prepared.audio.mediaUrl),
      mode: PlaybackMode.direct,
      rewroteHEV1: prepared.rewroteHEV1,
      sourceEntry: prepared.sourceEntry,
      mediaHeaders: request.mediaHeaders,
    );
  }

  Future<PreparedSource> _prepareLocal(LocalPlaybackRequest request) async {
    final prepared = await LocalSource.prepare(request);
    if (_disposed) throw const RipperError(RipperErrorKind.closed);
    final token = _router.register(LocalSource.assets(prepared, request));
    _localTokens.add(token);
    _fastInputs[token] = (mode: PlaybackMode.local, prepared: prepared, reader: LocalFlatReader(request), window: null);
    return PreparedSource(
      token: token,
      master: _server.url(token, 'master.m3u8'),
      video: _server.url(token, 'v.mp4'),
      audio: _server.url(token, 'a.mp4'),
      mode: PlaybackMode.local,
      rewroteHEV1: prepared.rewroteHEV1,
      sourceEntry: prepared.sourceEntry,
      mediaHeaders: const {},
    );
  }

  Future<Uri> _prepareFast(String token) {
    if (_fast[token] case final address?) return address;
    final input = _fastInputs[token];
    if (input == null) return Future.error(const RipperError(RipperErrorKind.closed));
    // Both would fetch each head neither has kept yet: the build reads the rest itself, from what the warm kept.
    if (_warming case final warming? when _readsAny(warming.streams, input.prepared)) warming.stop('prepare');
    final cancel = _fastBuilds[token] = CancelToken(_root);
    final address = _fast[token] = _buildFast(token, input, cancel);
    address.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_fast[token], address)) _fast.remove(token);
      },
    );
    return address;
  }

  Future<Uri> _buildFast(String token, _FastInput input, CancelToken cancel) async {
    final started = MonotonicClock.system.nowMs();
    double ms() => (MonotonicClock.system.nowMs() - started).roundToDouble();
    try {
      final source = await FlatSource.build(
        input.prepared,
        input.reader,
        window: input.window,
        format: _options.flatFormat,
        cancel: cancel,
        // A 离线缓存 part's heads are on the phone already.
        kept: input.mode == PlaybackMode.local ? null : _kept.forPlayback(input.prepared),
      );
      if (cancel.isCancelled || !_router.addMedia(token, 'fast.mp4', source.media)) {
        throw const RipperError(RipperErrorKind.closed);
      }
      Logger.shared.info(LogCategory.engine, 'fast index', {
        'mode': input.mode.name,
        'segments': source.segments,
        'reused': source.reused,
        'fetched': source.fetched,
        'cached': source.cached,
        'headBytes': source.fetchedBytes,
        'ms': ms(),
      });
      return _server.url(token, 'fast.mp4');
    } catch (error) {
      // No failure: the playback was released (the part changed) while it was being built.
      if (error == const RipperError(RipperErrorKind.closed)) {
        Logger.shared.debug(LogCategory.engine, 'fast index dropped', {'mode': input.mode.name, 'ms': ms()});
      } else {
        Logger.shared.warn(LogCategory.engine, 'fast index failed', {
          'mode': input.mode.name,
          'error': loggableError(error),
          'ms': ms(),
        });
      }
      rethrow;
    } finally {
      if (identical(_fastBuilds[token], cancel)) _fastBuilds.remove(token);
      cancel.dispose();
    }
  }

  static (String, int) _streamOf(DashStream stream) => (FragmentCache.pathOf(stream.baseURL), stream.id);

  static bool _readsAny(Set<(String, int)> streams, PreparedPlayback prepared) =>
      streams.contains(_streamOf(prepared.video.stream)) || streams.contains(_streamOf(prepared.audio.stream));

  /// [PlaybackEngine.warmFast]: through a playback of the same files when there is one, its heads read as the build
  /// reads them, behind the playback's own reads and ahead of its prefetch; else from headers of its own, on a warm
  /// session with a connection for each head read at once or the 直连 transport, let go once done. Beside a build of
  /// any of its files, it reads nothing ([_warmBeside]).
  Future<void> _warmFast(PlaybackRequest request) async {
    _warming?.stop('replaced');
    final choice = request.choice;
    final streams = {_streamOf(choice.video), _streamOf(choice.audio)};
    for (final token in _fastBuilds.keys) {
      if ((_fastInputs[token], _fast[token]) case (final input?, final build?)
          when _readsAny(streams, input.prepared)) {
        return _warmBeside(token, input, build, streams);
      }
    }
    final playing = _fastInputs.entries
        .where(
          (entry) =>
              entry.value.mode != PlaybackMode.local &&
              streams.containsAll([
                _streamOf(entry.value.prepared.video.stream),
                _streamOf(entry.value.prepared.audio.stream),
              ]),
        )
        .lastOrNull;
    final warming = _warming = _FastWarm(CancelToken(_root), streams, playing?.key);
    final cancel = warming.cancel;
    final through = playing == null ? 'own' : 'playback';
    final started = MonotonicClock.system.nowMs();
    double ms() => (MonotonicClock.system.nowMs() - started).roundToDouble();
    var mode = request.mode == PlaybackMode.btr ? PlaybackMode.btr : PlaybackMode.direct;
    RipperSession? own;
    void Function()? unlink;
    Map<TrackKind, KeptStream>? kept;
    try {
      final _FastInput input;
      if (playing != null) {
        input = playing.value;
      } else if (mode == PlaybackMode.btr) {
        // A pool of its own, so its head reads never hold the player's back: a few KB each, beside the playback's
        // segments on the transport they share.
        final session = own = RipperSession(
          sources: {
            TrackKind.video: (primary: choice.video.baseURL, backups: choice.video.backupURLs),
            TrackKind.audio: (primary: choice.audio.baseURL, backups: choice.audio.backupURLs),
          },
          mode: _nodeMode,
          transport: _transport,
          auto: _auto,
          config: _options.config,
          policy: _options.policy,
          memory: _memory,
          warm: true,
          warmConnections: FlatSource.concurrency,
        );
        unlink = cancel.onCancel(session.close);
        final prepared = await PlaybackBuilder.prepare(
          choice,
          fetchHeaders: (kind, stream) async {
            final headers = await session.loadHeaders(kind, through: stream.indexRange.end);
            return (bytes: headers.bytes, total: headers.totalSize);
          },
        );
        session
          ..setSegments(TrackKind.video, prepared.video.segments)
          ..setSegments(TrackKind.audio, prepared.audio.segments);
        input = (mode: PlaybackMode.btr, prepared: prepared, reader: SessionFlatReader(session), window: null);
      } else {
        final transport = _directTransport ??= _boot.transportFactory();
        final prepared = await PlaybackBuilder.within(
          _options.directPrepareSeconds,
          (token) => PlaybackBuilder.prepareDirect(choice, transport: transport, cancel: token),
          cancel: cancel,
        );
        input = (
          mode: PlaybackMode.direct,
          prepared: prepared,
          reader: DirectFlatReader(transport, prepared, reads: cancel),
          window: null,
        );
      }
      mode = input.mode;
      if (cancel.isCancelled) throw const RipperError(RipperErrorKind.closed);
      final prepared = input.prepared;
      Logger.shared.info(LogCategory.engine, 'fast warm start', {
        'mode': mode.name,
        'through': through,
        'segments': prepared.video.segments.length + prepared.audio.segments.length,
      });
      final heads = await FlatSource.warm(
        prepared,
        input.reader,
        kept: kept = _kept.forPlayback(prepared),
        format: _options.flatFormat,
        cancel: cancel,
      );
      Logger.shared.info(LogCategory.engine, 'fast warm', {
        'mode': mode.name,
        'through': through,
        'segments': heads.segments,
        'reused': heads.reused,
        'fetched': heads.fetched,
        'cached': heads.cached,
        'headBytes': heads.fetchedBytes,
        'ms': ms(),
      });
    } catch (error) {
      if (cancel.isCancelled || error == const RipperError(RipperErrorKind.closed) || error is CancelledException) {
        Logger.shared.debug(LogCategory.engine, 'fast warm dropped', {
          'mode': mode.name,
          'through': through,
          // Unnamed when nothing here stopped it: its reads were closed under it (a transport closing).
          'reason': warming.stoppedFor ?? 'closed',
          if (kept != null) 'kept': kept.values.fold<int>(0, (sum, stream) => sum + stream.fragments),
          'ms': ms(),
        });
        throw const RipperError(RipperErrorKind.closed);
      }
      final failure = switch (error) {
        PlaybackError() => error,
        CandidateTimeout() => const PlaybackError(PlaybackErrorKind.noSource),
        _ => PlaybackError(PlaybackErrorKind.noSource, loggableError(error)),
      };
      Logger.shared.warn(LogCategory.engine, 'fast warm failed', {
        'mode': mode.name,
        'error': loggableError(failure),
        'ms': ms(),
      });
      throw failure;
    } finally {
      unlink?.call();
      own?.close();
      if (identical(_warming, warming)) _warming = null;
      cancel.dispose();
    }
  }

  /// [token]'s build fetches the heads already: a warm reading beside it would fetch again each one the build hasn't
  /// kept yet, on the build's own connections. It waits for the build instead, and ends as kept whatever the build's
  /// end, since a failure is the build's to log and a later ask builds again. A build its playback's release dropped
  /// drops the warm as released, as a warm through that playback is, so the app asks again for the heads left.
  Future<void> _warmBeside(String token, _FastInput input, Future<Uri> build, Set<(String, int)> streams) async {
    final warming = _warming = _FastWarm(CancelToken(_root), streams, token);
    final cancel = warming.cancel;
    final started = MonotonicClock.system.nowMs();
    double ms() => (MonotonicClock.system.nowMs() - started).roundToDouble();
    try {
      await cancel.guard(build);
    } catch (error) {
      if (!cancel.isCancelled && error == const RipperError(RipperErrorKind.closed)) warming.stop('released');
    } finally {
      if (identical(_warming, warming)) _warming = null;
      cancel.dispose();
    }
    if (cancel.isCancelled) {
      Logger.shared.debug(LogCategory.engine, 'fast warm dropped', {
        'mode': input.mode.name,
        'through': 'build',
        'reason': warming.stoppedFor ?? 'closed',
        'ms': ms(),
      });
      throw const RipperError(RipperErrorKind.closed);
    }
    Logger.shared.info(LogCategory.engine, 'fast warm', {
      'mode': input.mode.name,
      'through': 'build',
      'segments': input.prepared.video.segments.length + input.prepared.audio.segments.length,
      'ms': ms(),
    });
  }

  /// 直连 and 离线缓存 prime nothing.
  Future<void> _primed(String token) async {
    if (_sessions[token] case final session?) {
      await session.primed();
    } else if (!_directTokens.contains(token) && !_localTokens.contains(token)) {
      throw const RipperError(RipperErrorKind.closed);
    }
  }

  void _release(String token) {
    // Its head reads are the session's, closed below. A 直连 warm's reads are its own, and go on.
    if (_warming case final warming? when warming.through == token && _sessions.containsKey(token)) {
      warming.stop('released');
    }
    _router.unregister(token);
    _warmTokens.remove(token);
    _directTokens.remove(token);
    _localTokens.remove(token);
    _fastInputs.remove(token);
    _fast.remove(token);
    _fastBuilds.remove(token)?.cancel();
    _directReads.remove(token)?.cancel();
    _directWindows.remove(token)?.close();
    _lastDelivered.remove(token);
    if (_sessions.remove(token) case final session?) {
      session.close();
      _saveMemory();
      if (_auto.onChange == null) {
        _sessions.entries.where((entry) => !_warmTokens.contains(entry.key)).lastOrNull?.value.followAgain();
      }
    }
    if (_sessions.isEmpty) _stopStats();
  }

  /// iOS can silently take a suspended app's listening socket; a server that no longer answers is bound again.
  Future<bool> _ensureServing() async {
    if (await _server.answers()) return false;
    Logger.shared.warn(LogCategory.server, 'not answering, starting a new listener', {'port': _server.port});
    try {
      await _server.restart();
    } catch (error) {
      Logger.shared.error(LogCategory.server, 'restart failed', {'error': '$error'});
      throw const PlaybackError(PlaybackErrorKind.serverDown);
    }
    Logger.shared.info(LogCategory.server, 'restarted', {'port': _server.port});
    return true;
  }

  void _startStats() {
    if (_statsTimer != null) return;
    _lastTickAt = MonotonicClock.system.nowMs();
    _statsTimer = Timer.periodic(_options.statsInterval, (_) => _tick());
  }

  void _stopStats() {
    _statsTimer?.cancel();
    _statsTimer = null;
  }

  /// Download speed counts the engine's delivered bytes, as the Swift overlay did, a warm session's aside.
  void _tick() {
    _budget.check(_sessions.values);
    final newestToken = _sessions.containsKey(_newest)
        ? _newest
        : _sessions.keys.where((token) => !_warmTokens.contains(token)).lastOrNull;
    final newest = _sessions[newestToken];
    if (newest == null) {
      _stopStats();
      return;
    }
    final now = MonotonicClock.system.nowMs();
    var delta = 0;
    for (final MapEntry(key: token, value: session) in _sessions.entries) {
      final delivered = session.deliveredBytes;
      if (!_warmTokens.contains(token)) delta += delivered - (_lastDelivered[token] ?? 0);
      _lastDelivered[token] = delivered;
    }
    final seconds = (now - _lastTickAt) / 1000;
    _lastTickAt = now;
    final bps = seconds > 0 ? delta / seconds : 0.0;
    _boot.events.send(_Stats(newest.stats(downloadBps: bps, transport: _transport.name, token: newestToken)));
    if (++_ticks % 30 == 0) _saveMemory();
  }

  Future<void> _dispose() async {
    _disposed = true;
    _stopStats();
    _warming?.stop('disposed');
    _root.cancel();
    for (final token in [..._sessions.keys, ..._directTokens, ..._localTokens]) {
      _router.unregister(token);
    }
    await _offline.dispose();
    for (final session in _sessions.values) {
      session.close();
    }
    if (_sessions.isNotEmpty) _saveMemory();
    _sessions.clear();
    _warmTokens.clear();
    _directTokens.clear();
    _localTokens.clear();
    _fastInputs.clear();
    _fast.clear();
    _fastBuilds.clear();
    _directReads.clear();
    for (final window in _directWindows.values) {
      window.close();
    }
    _directWindows.clear();
    await _server.close();
    closeTransports();
    Logger.shared.info(LogCategory.engine, 'engine stopped');
    _sink.flush();
  }
}

import 'dart:async';

import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/shared/theme.dart';
import 'package:flutter/widgets.dart';

/// Records commands and lets a test push events, for widget and controller tests on the PC.
final class FakePlayer implements BiliPlayer {
  FakePlayer({this.capabilities = const PlayerCapabilities(pictureInPicture: true, frameCapture: true)});

  @override
  final PlayerCapabilities capabilities;

  final calls = <String>[];
  PlayerSource? loaded;

  /// Every load's source, oldest first.
  final sources = <PlayerSource>[];
  bool disposed = false;

  @override
  bool muted = false;
  final _events = StreamController<PlayerEvent>.broadcast(sync: true);

  void emit(PlayerEvent event) => _events.add(event);

  @override
  Stream<PlayerEvent> get events => _events.stream;

  @override
  Widget buildView() => const ColoredBox(color: BiliColors.videoBackground, key: ValueKey('fake-video'));

  @override
  Future<void> load(PlayerSource source) async {
    _record('load ${source.master}');
    loaded = source;
    sources.add(source);
    emit(const StatusChanged(PlayerStatus.loading));
  }

  @override
  Future<void> unload() async => _record('unload');

  /// The last [queue]'s source, second and id; a test emits [HandedOver] or [QueueDropped] for it.
  ({PlayerSource source, double at, double rate, int id})? queued;

  /// What the next [cancelQueue] answers: true when the queued item had already taken over.
  bool cancelAdopts = false;

  @override
  Future<void> queue(PlayerSource source, {required double at, required double rate, required int id}) async {
    _record('queue ${source.master} at $at');
    queued = (source: source, at: at, rate: rate, id: id);
    if (!capabilities.handOver) emit(QueueDropped(id, 'unsupported'));
  }

  /// When set, the next [cancelQueue] answers only once this completes, with its value, so a test can deliver events
  /// before the answer.
  Completer<bool>? cancelAnswer;

  @override
  Future<bool> cancelQueue() async {
    _record('cancelQueue');
    if (cancelAnswer case final answer?) {
      cancelAnswer = null;
      return answer.future;
    }
    final adopted = cancelAdopts;
    cancelAdopts = false;
    return adopted;
  }

  @override
  Future<void> play() async => _record('play');

  @override
  Future<void> pause() async => _record('pause');

  @override
  Future<void> seek(double seconds, {bool precise = false}) async =>
      _record('seek $seconds${precise ? ' precise' : ''}');

  @override
  Future<void> setRate(double rate) async => _record('rate $rate');

  /// Thrown by every setMuted while set.
  Object? muteError;

  @override
  Future<void> setMuted(bool muted) async {
    _record('muted $muted');
    if (muteError case final error?) throw error;
    this.muted = muted;
  }

  @override
  Future<void> setKeepAwake(bool on) async => _record('keep awake $on');

  @override
  Future<void> setFit(FitMode fit) async => _record('fit ${fit.name}');

  @override
  Future<void> setMirrored(bool mirrored) async => _record('mirrored $mirrored');

  /// Kept apart from the calls, so a test's expected calls need not list them.
  final forwardBuffers = <Duration>[];

  @override
  Future<void> setForwardBuffer(Duration ahead) async => forwardBuffers.add(ahead);

  @override
  Future<void> startPictureInPicture() async => _record('pip start');

  @override
  Future<void> stopPictureInPicture() async => _record('pip stop');

  @override
  Future<void> setAutoPictureInPicture(bool enabled) async => _record('pip auto $enabled');

  @override
  Future<void> setRestorable(bool restorable) async => _record('restorable $restorable');

  /// Thrown by every setBackgroundPlayback and setNowPlaying while set, after the call is recorded.
  Object? backgroundError;

  @override
  Future<void> setBackgroundPlayback(bool enabled) async {
    _record('background $enabled');
    if (backgroundError case final error?) throw error;
  }

  /// What the last [setNowPlaying] asked for.
  NowPlayingInfo? nowPlaying;

  @override
  Future<void> setNowPlaying(NowPlayingInfo? info) async {
    _record('now playing ${info?.title}');
    if (backgroundError case final error?) throw error;
    nowPlaying = info;
  }

  @override
  Future<bool> captureFrame() async {
    _record('capture');
    return capabilities.frameCapture;
  }

  @override
  Future<void> dispose() async {
    if (disposed) return;
    disposed = true;
    await _events.close();
  }

  void _record(String call) {
    if (disposed) throw StateError('player disposed');
    calls.add(call);
  }
}

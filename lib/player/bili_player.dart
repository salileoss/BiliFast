import 'package:flutter/widgets.dart';

enum FitMode {
  fit('适应'),
  fill('填充'),
  stretch('拉伸'),
  ratio16x9('16:9'),
  ratio4x3('4:3');

  const FitMode(this.label);

  final String label;
}

enum PlayerStatus { idle, loading, buffering, playing, paused, ended }

final class PlayerCapabilities {
  const PlayerCapabilities({
    required this.pictureInPicture,
    required this.frameCapture,
    this.fastNeedsFile = false,
    this.handOver = false,
  });

  static const none = PlayerCapabilities(pictureInPicture: false, frameCapture: false);

  final bool pictureInPicture;
  final bool frameCapture;

  /// Above 2.0× the player plays every frame and the sound only from a plain file (`PlaybackEngine.prepareFast`):
  /// from the HLS playlists AVPlayer shows keyframes only there.
  final bool fastNeedsFile;

  /// [BiliPlayer.queue] can go over to another item without the picture or the sound stopping.
  final bool handOver;
}

final class PlayerSource {
  const PlayerSource({
    required this.master,
    this.video,
    this.audio,
    this.headers = const {},
    this.startSeconds = 0,
    this.autoplay = true,
    this.holdFrame = false,
  });

  /// The HLS master playlist on the local server; above 2.0× where [PlayerCapabilities.fastNeedsFile], the plain file
  /// there instead.
  final Uri master;

  /// The media files behind the playlists, for a player that can't read the playlists (mpv's EDL fallback).
  final Uri? video;
  final Uri? audio;

  /// Sent with every request that leaves the phone (direct mode): User-Agent and Referer.
  final Map<String, String> headers;
  final double startSeconds;
  final bool autoplay;

  /// The same video again on its other item (the playlists or the 3× file): the frame on screen stays up until the
  /// new item draws, where AVPlayer would show black for about 0.3 s. Players that show no gap ignore it.
  final bool holdFrame;
}

sealed class PlayerEvent {
  const PlayerEvent();
}

final class PositionChanged extends PlayerEvent {
  const PositionChanged({required this.seconds, required this.hostMs, required this.rate});

  final double seconds;

  /// `MonotonicClock.system` when the reading reached Dart; danmaku extrapolates from it.
  final double hostMs;
  final double rate;
}

final class DurationChanged extends PlayerEvent {
  const DurationChanged(this.seconds);

  final double seconds;
}

final class BufferedChanged extends PlayerEvent {
  const BufferedChanged(this.ranges);

  final List<({double start, double end})> ranges;
}

/// Raw player state. The 0.75 s 卡顿 rule (`StallFilter`) is applied above the player, the same on every
/// platform.
final class StatusChanged extends PlayerEvent {
  const StatusChanged(this.status);

  final PlayerStatus status;
}

final class RateChanged extends PlayerEvent {
  const RateChanged(this.rate);

  final double rate;
}

final class SizeChanged extends PlayerEvent {
  const SizeChanged({required this.width, required this.height});

  final int width;
  final int height;
}

/// Queue [id]'s item took over; from here every event is its own. [seconds] is its playhead as the event left the
/// player; [gapMs] is how long the picture stood still across the hand-over (-1 when it couldn't be measured).
final class HandedOver extends PlayerEvent {
  const HandedOver({required this.id, required this.seconds, required this.gapMs});

  final int id;
  final double seconds;
  final double gapMs;
}

/// Queue [id]'s item won't take over, for [why]; the item playing plays on.
final class QueueDropped extends PlayerEvent {
  const QueueDropped(this.id, this.why);

  final int id;
  final String why;
}

final class PlayerFailed extends PlayerEvent {
  const PlayerFailed(this.message, {this.domain, this.code, this.formatRejected = false});

  final String message;
  final String? domain;
  final int? code;

  /// The player refused the stream's format or codec, so another codec may play.
  final bool formatRejected;
}

final class PictureInPictureChanged extends PlayerEvent {
  const PictureInPictureChanged(this.active);

  final bool active;
}

/// The small window's restore button was tapped.
final class PictureInPictureRestore extends PlayerEvent {
  const PictureInPictureRestore();
}

/// A lock-screen, Control Center, headphone or car button.
enum RemoteCommandKind { play, pause, toggle, seek, next, previous }

/// A [RemoteCommandKind] pressed for this player while it is the one the lock screen shows; [seconds] is the position
/// asked for, with [RemoteCommandKind.seek] only.
final class RemoteCommand extends PlayerEvent {
  const RemoteCommand(this.kind, {this.seconds});

  final RemoteCommandKind kind;
  final double? seconds;
}

/// A call, Siri or an alarm took the sound. The player has already paused itself when one [began]; when it ends,
/// [shouldResume] is iOS's hint to play again.
final class AudioInterruption extends PlayerEvent {
  const AudioInterruption({required this.began, this.shouldResume = false});

  final bool began;
  final bool shouldResume;
}

/// What the lock screen and Control Center show for a player. The position, duration and rate come from the player.
@immutable
final class NowPlayingInfo {
  const NowPlayingInfo({
    required this.title,
    required this.artist,
    this.artworkPath,
    this.hasPrevious = false,
    this.hasNext = false,
  });

  final String title;

  /// The uploader's name.
  final String artist;

  /// A picture file on the phone, drawn at its own aspect (the official app shows the 16:9 cover).
  final String? artworkPath;

  /// Whether ⏮ and ⏭ are enabled.
  final bool hasPrevious;
  final bool hasNext;

  @override
  bool operator ==(Object other) =>
      other is NowPlayingInfo &&
      other.title == title &&
      other.artist == artist &&
      other.artworkPath == artworkPath &&
      other.hasPrevious == hasPrevious &&
      other.hasNext == hasNext;

  @override
  int get hashCode => Object.hash(title, artist, artworkPath, hasPrevious, hasNext);
}

/// AVPlayer access-log / error-log entries and the like, for DevLog's `player` category.
final class PlayerLog extends PlayerEvent {
  const PlayerLog(this.kind, this.fields);

  final String kind;
  final Map<String, Object?> fields;
}

/// One video player. Each platform has its own: AVPlayer in a native view on iOS, media_kit on Windows,
/// ExoPlayer on Android later. Everything above this interface is shared.
///
/// Rules every implementation keeps (test/support/player_contract.dart):
/// - [events] is a broadcast stream that closes on [dispose];
/// - [load] emits `StatusChanged(PlayerStatus.loading)` before it completes;
/// - picture in picture and [captureFrame] are harmless no-ops when [capabilities] says unsupported,
///   and [captureFrame] then returns false;
/// - every command after [dispose] throws [StateError].
abstract interface class BiliPlayer {
  PlayerCapabilities get capabilities;

  Stream<PlayerEvent> get events;

  /// The video surface. It takes no touches: Flutter's gestures sit above it.
  Widget buildView();

  Future<void> load(PlayerSource source);

  /// Readies [source] at [at] behind the item playing, which plays on and keeps sending its events; when its playhead
  /// reaches [at] the player goes over to [source] without the picture or the sound stopping and emits [HandedOver],
  /// or emits [QueueDropped] when it can't (the caller then [load]s); both carry [id], so an answer for an older queue
  /// is told apart. [load], [unload] and [cancelQueue] drop a queued item without an event; a [seek] in flight holds
  /// it until the seek lands. Where [PlayerCapabilities.handOver] is false it emits `QueueDropped(id, 'unsupported')`.
  /// The new item starts at [rate], so no rate change follows the hand-over. [PlayerSource.startSeconds] and
  /// [PlayerSource.holdFrame] are not used.
  Future<void> queue(PlayerSource source, {required double at, required double rate, required int id});

  /// Drops the queued item; true when it had already taken over (its [HandedOver] sent or on its way), so the caller
  /// adopts it rather than going on as if the old item played.
  Future<bool> cancelQueue();

  /// Drops the loaded item, so nothing more is buffered or decoded for it; the next [load] plays as usual.
  Future<void> unload();

  Future<void> play();

  Future<void> pause();

  Future<void> seek(double seconds, {bool precise = false});

  Future<void> setRate(double rate);

  /// Silences the sound without changing the volume it comes back at.
  Future<void> setMuted(bool muted);

  /// What the last [setMuted] asked for.
  bool get muted;

  /// Keeps the screen on while set, app-wide (the speed test runs with nobody touching the phone).
  Future<void> setKeepAwake(bool on);

  Future<void> setFit(FitMode fit);

  Future<void> setMirrored(bool mirrored);

  /// How far ahead the player buffers, now and for later loads: less for a muted card or a held player. A no-op
  /// where the player has no such setting (Windows).
  Future<void> setForwardBuffer(Duration ahead);

  Future<void> startPictureInPicture();

  Future<void> stopPictureInPicture();

  /// Start picture in picture by itself when the app goes to the background while playing.
  Future<void> setAutoPictureInPicture(bool enabled);

  /// A page kept for the small window can come back for this player, so its restore button waits for the page.
  Future<void> setRestorable(bool restorable);

  /// 后台听视频: on, playback carries on with the app in the background or the screen locked; off, the platform pauses
  /// it there. Picture in picture plays either way. A no-op where there is no background (Windows).
  Future<void> setBackgroundPlayback(bool enabled);

  /// Makes this player the one the lock screen and Control Center show, with [info]; null takes it off them. Its
  /// buttons come back as [RemoteCommand] events. A no-op where there is no lock screen.
  Future<void> setNowPlaying(NowPlayingInfo? info);

  /// Saves the current frame to the photo library.
  Future<bool> captureFrame();

  Future<void> dispose();
}

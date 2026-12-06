import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import '../dash_hls/flat_mp4.dart';
import '../dash_hls/fragment_index.dart';
import '../local_http/playback_router.dart';
import '../shared/byte_range.dart';
import '../shared/media_segment.dart';
import 'cancel.dart';
import 'fragment_cache.dart';
import 'local_source.dart';
import 'offline_types.dart';
import 'playback_builder.dart';
import 'playback_engine.dart';
import 'ripper_config.dart';
import 'ripper_session.dart';
import 'transport.dart';

typedef FlatSlice = ({FlatPiece piece, ByteRange source});

/// What reading a playback's heads took: segments in all, those [KeptStream]s already had, head requests made, the
/// segments that needed none, and the bytes those requests brought.
typedef FlatHeads = ({int segments, int reused, int fetched, int cached, int fetchedBytes});

/// What `fast.mp4` is made with: [FragmentIndex] and [FlatMp4], unless a test gives fakes.
final class FlatFormat {
  const FlatFormat({
    this.defaultsOf = FragmentIndex.defaultsOf,
    this.moofEnd = FragmentIndex.moofEnd,
    this.parse = FragmentIndex.parse,
    this.build = FlatMp4.build,
    this.slices = _slices,
  });

  final SampleDefaults Function(Uint8List init) defaultsOf;
  final int? Function(Uint8List head) moofEnd;
  final FragmentSamples Function(Uint8List head, {SampleDefaults defaults}) parse;
  final FlatLayout Function({required FlatTrack video, required FlatTrack audio}) build;
  final List<FlatSlice> Function(FlatLayout layout, ByteRange range) slices;

  static List<FlatSlice> _slices(FlatLayout layout, ByteRange range) => layout.slices(range);
}

/// Where `fast.mp4`'s bytes come from, by playback mode.
abstract interface class FlatReader {
  /// [range] of [track]'s file, inside [segment], for the index, beside the player's reads; not `fetched` when it
  /// took no request.
  Future<({Uint8List bytes, bool fetched})> head(
    TrackKind track,
    MediaSegment segment,
    ByteRange range,
    CancelToken cancel,
  );

  /// [slice] of [track]'s file, inside [segment]. Pause, resume and cancel reach the read underneath.
  Stream<List<int>> read(TrackKind track, MediaSegment segment, ByteRange slice);
}

/// How far past the playhead `fast.mp4`'s reads may open segments. AVPlayer reads a plain file to its end as fast as
/// it is served, whatever its forward buffer says: unheld, it would pull a whole video through the CDN.
abstract interface class FlatWindow {
  /// Whether a segment starting at [seconds] may be read now.
  bool reaches(double seconds);

  /// A read jumped past everything read so far, to a segment starting at [seconds]: a seek, which the app's report of
  /// the playhead may not have reached yet.
  void jumped(double seconds);

  /// Completes when the playhead next moves.
  Future<void> get moved;
}

/// BTR: the session's prefetch look-ahead, from a read's jump too until the session's playhead next moves.
final class SessionFlatWindow implements FlatWindow {
  SessionFlatWindow(this.session);

  final RipperSession session;
  double? _jump;

  @override
  bool reaches(double seconds) {
    final jump = _jump;
    return session.reaches(seconds) || (jump != null && session.reaches(seconds, from: jump));
  }

  @override
  void jumped(double seconds) {
    _jump = seconds;
    session.playheadMoved.then<void>((_) {
      if (_jump == seconds) _jump = null;
    });
  }

  @override
  Future<void> get moved => session.playheadMoved;
}

/// 直连 has no session: the engine passes the playhead on ([PlaybackEngine.updatePlayhead]), and the window is the
/// look-ahead a session would prefetch under [config]. Until the first report or jump it holds nothing back.
final class PlayheadWindow implements FlatWindow {
  PlayheadWindow(this.config);

  final RipperConfig config;
  double? _playhead;
  double _rate = 1;
  Completer<void>? _moved;

  void update({required double seconds, required double rate}) {
    _playhead = seconds;
    _rate = rate > 0 ? rate : 1;
    _signal();
  }

  @override
  void jumped(double seconds) {
    _playhead = seconds;
    _signal();
  }

  /// The playback is released: reads waiting on the window go on, to find their reads cancelled.
  void close() {
    _closed = true;
    _signal();
  }

  bool _closed = false;

  void _signal() {
    final moved = _moved;
    _moved = null;
    moved?.complete();
  }

  @override
  bool reaches(double seconds) {
    final playhead = _playhead;
    return _closed || playhead == null || seconds - playhead <= RipperSession.lookAheadOf(config, _rate);
  }

  @override
  Future<void> get moved => (_moved ??= Completer<void>()).future;
}

/// BTR: through the session, whose cache, prefetch and hints are keyed on whole segments, so they serve `fast.mp4` as
/// they serve the playlists.
final class SessionFlatReader implements FlatReader {
  const SessionFlatReader(this.session);

  final RipperSession session;

  @override
  Future<({Uint8List bytes, bool fetched})> head(
    TrackKind track,
    MediaSegment segment,
    ByteRange range,
    CancelToken cancel,
  ) => session.readAside(track, range, cancel: cancel);

  @override
  Stream<List<int>> read(TrackKind track, MediaSegment segment, ByteRange slice) =>
      _within(() => session.read(track, segment.range, handBack: true), whole: segment.range, slice: slice);
}

/// 直连: from the address that answered the header request, as the player would read it; the transport carries the
/// media headers.
final class DirectFlatReader implements FlatReader {
  DirectFlatReader(this.transport, PreparedPlayback prepared, {required this.reads})
    : _urls = {
        TrackKind.video: Uri.parse(prepared.video.mediaUrl),
        TrackKind.audio: Uri.parse(prepared.audio.mediaUrl),
      };

  final RangeTransport transport;

  /// Cancels every read, as the playback's release does.
  final CancelToken reads;
  final Map<TrackKind, Uri> _urls;

  @override
  Future<({Uint8List bytes, bool fetched})> head(
    TrackKind track,
    MediaSegment segment,
    ByteRange range,
    CancelToken cancel,
  ) async => (bytes: await _collect(_fetch(_urls[track]!, range, cancel), range, cancel), fetched: true);

  @override
  Stream<List<int>> read(TrackKind track, MediaSegment segment, ByteRange slice) => _fetch(_urls[track]!, slice, reads);

  /// The body of [range] once the address answers it exactly; cancelling the subscription cancels the request.
  Stream<List<int>> _fetch(Uri url, ByteRange range, CancelToken parent) {
    final cancel = CancelToken(parent);
    StreamSubscription<List<int>>? body;
    late final StreamController<List<int>> controller;
    void fail(Object error, [StackTrace? stack]) {
      controller.addError(cancel.isCancelled ? const CancelledException() : _ownError(error), stack);
      controller.close();
      cancel.dispose();
    }

    controller = StreamController<List<int>>(
      onListen: () async {
        final TransportResponse response;
        try {
          response = await transport.fetch(url, range, cancel: cancel);
        } catch (error, stack) {
          fail(error, stack);
          return;
        }
        if (cancel.isCancelled ||
            response.status != 206 ||
            ContentRange.parse(response.headers['content-range'])?.range != range) {
          // A body nobody reads keeps its connection busy.
          response.body.listen(null).cancel().ignore();
          fail(RipperError.badResponse(response.status));
          return;
        }
        final listening = body = response.body.listen(
          controller.add,
          onError: fail,
          onDone: () {
            controller.close();
            cancel.dispose();
          },
          cancelOnError: true,
        );
        if (controller.isPaused) listening.pause();
      },
      onPause: () => body?.pause(),
      onResume: () => body?.resume(),
      onCancel: () {
        cancel.cancel();
        return body?.cancel();
      },
    );
    return controller.stream;
  }

  /// cupertino_http's error text carries the signed URL, and the local server logs a body's error.
  static Object _ownError(Object error) => switch (error) {
    CancelledException() || RipperError() || PlaybackError() => error,
    _ => PlaybackError(PlaybackErrorKind.noSource, '${error.runtimeType}'),
  };
}

/// 离线缓存: from the part's files.
final class LocalFlatReader implements FlatReader {
  const LocalFlatReader(this.request);

  final LocalPlaybackRequest request;

  @override
  Future<({Uint8List bytes, bool fetched})> head(
    TrackKind track,
    MediaSegment segment,
    ByteRange range,
    CancelToken cancel,
  ) async => (bytes: await _collect(LocalSource.read(request, track, range), range, cancel), fetched: false);

  @override
  Stream<List<int>> read(TrackKind track, MediaSegment segment, ByteRange slice) =>
      LocalSource.read(request, track, slice);
}

/// `fast.mp4` for one playback ([PlaybackEngine.prepareFast]): a plain MP4 whose `moov` indexes the playback's own
/// segments, laid end to end in its `mdat` and read through a [FlatReader] as the player asks for them. It keeps the
/// layout only; the parsed `moof`s go once it is built.
final class FlatSource {
  FlatSource._(
    this.layout,
    this._reader,
    this._slices,
    this._window,
    this._openings, {
    required this.fetched,
    required this.cached,
    required this.reused,
    required this.fetchedBytes,
  }) : _reached = layout.head.length;

  /// The first bytes of a segment read for its `moof`; a longer `moof` is read on.
  static const firstHead = 8 * 1024;

  /// Head reads at once, both tracks together. Each is a few KiB, so time goes to round trips: 4 at once took a 53 min
  /// video's 621 heads 13–19 s on the phone. They queue behind the player's reads in the session.
  static const concurrency = 12;

  /// How much of each track's first segment [KeptStream.opening] holds. Every new player item of `fast.mp4` opens at
  /// the file's start and reads about this far before it seeks: 70–260 ms from the CDN on the phone, each time.
  static const openingBytes = 1024 * 1024;

  static const _memoryChunk = 64 * 1024;

  final FlatLayout layout;
  final FlatReader _reader;
  final List<FlatSlice> Function(FlatLayout layout, ByteRange range) _slices;

  /// Null reads everything as soon as asked (离线缓存's files).
  final FlatWindow? _window;

  /// The end of the furthest slice any read has opened, in the plain file.
  int _reached;

  /// Each track's [KeptStream.opening], by its first segment's first byte in the track's file.
  final Map<TrackKind, ({int start, Uint8List bytes})> _openings;

  /// Head reads that took a request, the segments that needed none, those [KeptStream]s had, and the bytes the
  /// requests brought.
  final int fetched;
  final int cached;
  final int reused;
  final int fetchedBytes;

  int get segments => layout.pieces.length;

  MediaResource get media => MediaResource(totalSize: layout.totalSize, prefix: layout.head, read: read);

  /// Reads each segment's `moof` through [reader] and lays the file out; its reads then keep within [window]. Segments
  /// [kept] has need no read, and what is read goes into it. Throws [PlaybackError] ([PlaybackErrorKind.noSidx] for a
  /// `moof` or init segment the format can't use, or segments it can't lay out, [PlaybackErrorKind.noSource] when a
  /// read fails), or [RipperError] ([RipperErrorKind.closed]) once [cancel] is cancelled or the playback closed.
  static Future<FlatSource> build(
    PreparedPlayback prepared,
    FlatReader reader, {
    FlatWindow? window,
    FlatFormat format = const FlatFormat(),
    CancelToken? cancel,
    Map<TrackKind, KeptStream>? kept,
  }) async {
    final group = CancelToken(cancel);
    try {
      final (:fragments, :counts) = await _heads(prepared, reader, format, kept, concurrency, group);
      FlatTrack track(TrackKind kind, PreparedTrack prepared) =>
          FlatTrack(init: prepared.headers, segments: prepared.segments, fragments: fragments[kind]!);
      final FlatLayout layout;
      try {
        layout = format.build(
          video: track(TrackKind.video, prepared.video),
          audio: track(TrackKind.audio, prepared.audio),
        );
      } on ArgumentError catch (error) {
        throw PlaybackError(PlaybackErrorKind.noSidx, '$error');
      } on StateError catch (error) {
        throw PlaybackError(PlaybackErrorKind.noSidx, '$error');
      }
      return FlatSource._(
        layout,
        reader,
        format.slices,
        window,
        {
          for (final (kind, track) in [(TrackKind.video, prepared.video), (TrackKind.audio, prepared.audio)])
            if ((kept?[kind]?.opening, track.segments.firstOrNull) case (final bytes?, final first?))
              kind: (start: first.range.start, bytes: bytes),
        },
        fetched: counts.fetched,
        cached: counts.cached,
        reused: counts.reused,
        fetchedBytes: counts.fetchedBytes,
      );
    } catch (error) {
      throw _failure(error, closed: cancel?.isCancelled ?? false);
    } finally {
      group.dispose();
    }
  }

  /// Reads the heads [kept] lacks for [prepared]'s segments into it, [concurrency] at a time as [build] does: a pick
  /// a few seconds after the open needs them all by then. Lays nothing out; what was read stays in [kept] whatever
  /// happens after. Throws as [build] does.
  static Future<FlatHeads> warm(
    PreparedPlayback prepared,
    FlatReader reader, {
    required Map<TrackKind, KeptStream> kept,
    FlatFormat format = const FlatFormat(),
    CancelToken? cancel,
  }) async {
    final group = CancelToken(cancel);
    try {
      return (await _heads(prepared, reader, format, kept, concurrency, group)).counts;
    } catch (error) {
      throw _failure(error, closed: cancel?.isCancelled ?? false);
    } finally {
      group.dispose();
    }
  }

  /// Each segment's `moof`, [concurrency] head reads at a time; the first failure cancels [group] and is thrown.
  static Future<({Map<TrackKind, List<FragmentSamples>> fragments, FlatHeads counts})> _heads(
    PreparedPlayback prepared,
    FlatReader reader,
    FlatFormat format,
    Map<TrackKind, KeptStream>? kept,
    int concurrency,
    CancelToken group,
  ) async {
    final tracks = {TrackKind.video: prepared.video, TrackKind.audio: prepared.audio};
    final fragments = {
      for (final MapEntry(key: kind, value: track) in tracks.entries)
        kind: List<FragmentSamples?>.filled(track.segments.length, null),
    };
    // In time order across both tracks, as the player will want them.
    final jobs = [
      for (var index = 0; index < max(prepared.video.segments.length, prepared.audio.segments.length); index++)
        for (final kind in TrackKind.values)
          if (index < tracks[kind]!.segments.length) (kind, index),
    ];
    var fetched = 0;
    var cached = 0;
    var reused = 0;
    var fetchedBytes = 0;
    Object? failure;
    final defaults = {
      for (final MapEntry(key: kind, value: track) in tracks.entries) kind: format.defaultsOf(track.headers),
    };
    var next = 0;
    Future<void> work() async {
      try {
        while (next < jobs.length && failure == null) {
          final (kind, index) = jobs[next++];
          final segment = tracks[kind]!.segments[index];
          final keeper = kept?[kind];
          if (keeper?.fragmentAt(segment.range.start) case final samples?) {
            fragments[kind]![index] = samples;
            reused += 1;
            continue;
          }
          var requests = 0;
          Future<Uint8List> head(ByteRange range) async {
            final read = await reader.head(kind, segment, range, group);
            if (read.fetched) {
              requests += 1;
              fetchedBytes += read.bytes.length;
            }
            return read.bytes;
          }

          final opens = keeper != null && index == 0 && keeper.opening == null;
          final fragment = await _fragment(
            segment,
            head,
            format,
            defaults[kind]!,
            first: opens ? openingBytes : firstHead,
            // A copy: the session's bytes can be a view of the whole segment.
            opened: opens ? (bytes) => keeper.opening = Uint8List.fromList(bytes) : null,
          );
          keeper?.keep(segment.range.start, fragment);
          fragments[kind]![index] = fragment;
          fetched += requests;
          if (requests == 0) cached += 1;
        }
      } catch (error) {
        if (failure == null) {
          failure = error;
          group.cancel();
        }
      }
    }

    await Future.wait([for (var worker = 0; worker < min(concurrency, jobs.length); worker++) work()]);
    if (failure case final error?) throw error;
    return (
      fragments: {
        for (final MapEntry(key: kind, value: list) in fragments.entries)
          kind: [for (final fragment in list) fragment!],
      },
      counts: (segments: jobs.length, reused: reused, fetched: fetched, cached: cached, fetchedBytes: fetchedBytes),
    );
  }

  /// [range] past the layout's head, as the local server asks for it: one segment's read open at a time, the next
  /// opened only once the consumer has taken the last one's bytes, so a read the player cancels early opens nothing
  /// it won't use, and only once the window reaches it. A read that starts past every slice opened so far is a seek
  /// the playhead may not have caught up with: the window moves to its first slice's segment, which AVPlayer's
  /// 64 KiB-aligned starts make the tail of the piece before the one it wants.
  Stream<List<int>> read(ByteRange range) {
    final slices = _slices(layout, range);
    if (range.start > _reached && slices.isNotEmpty) _window?.jumped(slices.first.piece.segment.startTime);
    late final StreamController<List<int>> controller;
    StreamSubscription<List<int>>? upstream;
    var next = 0;
    var waiting = false;
    void open() {
      if (next == slices.length) {
        controller.close();
        return;
      }
      if (controller.isPaused) {
        waiting = true;
        return;
      }
      final (:piece, :source) = slices[next];
      final window = _window;
      if (window != null && !window.reaches(piece.segment.startTime)) {
        window.moved.then<void>((_) => open());
        return;
      }
      next += 1;
      _reached = max(_reached, piece.offset + source.end - piece.segment.range.start + 1);
      upstream = _open(piece.video ? TrackKind.video : TrackKind.audio, piece.segment, source).listen(
        controller.add,
        onError: (Object error, StackTrace stack) {
          controller.addError(error, stack);
          controller.close();
        },
        onDone: () {
          upstream = null;
          open();
        },
        cancelOnError: true,
      );
    }

    // Synchronous, so a consumer that pauses on each chunk has paused before the segment's read can end.
    controller = StreamController<List<int>>(
      sync: true,
      onListen: open,
      onPause: () => upstream?.pause(),
      onResume: () {
        if (!waiting) {
          upstream?.resume();
          return;
        }
        waiting = false;
        open();
      },
      onCancel: () {
        next = slices.length;
        final running = upstream;
        upstream = null;
        return running?.cancel();
      },
    );
    return controller.stream;
  }

  /// [source] of [kind]'s [segment], from the track's [KeptStream.opening] as far as it reaches.
  Stream<List<int>> _open(TrackKind kind, MediaSegment segment, ByteRange source) {
    final opening = _openings[kind];
    if (opening == null ||
        opening.start != segment.range.start ||
        source.start >= opening.start + opening.bytes.length) {
      return _reader.read(kind, segment, source);
    }
    return _fromOpening(kind, segment, source, opening.bytes);
  }

  /// The rest past [opening] is opened only once the consumer has taken all of it, which a player item that seeks
  /// away seldom does.
  Stream<List<int>> _fromOpening(TrackKind kind, MediaSegment segment, ByteRange source, Uint8List opening) async* {
    final start = segment.range.start;
    final end = min(source.end, start + opening.length - 1);
    for (var at = source.start; at <= end; at += _memoryChunk) {
      yield Uint8List.sublistView(opening, at - start, min(end + 1, at + _memoryChunk) - start);
    }
    if (end < source.end) yield* _reader.read(kind, segment, ByteRange(end + 1, source.end));
  }

  /// [head] reads the segment's bytes from its first on: [first] of them, handed to [opened], then the rest of the
  /// `moof` when it runs longer.
  static Future<FragmentSamples> _fragment(
    MediaSegment segment,
    Future<Uint8List> Function(ByteRange range) head,
    FlatFormat format,
    SampleDefaults defaults, {
    int first = firstHead,
    void Function(Uint8List bytes)? opened,
  }) async {
    final start = segment.range.start;
    final length = segment.range.length;
    var bytes = await head(ByteRange(start, start + min<int>(first, length) - 1));
    opened?.call(bytes);
    while (true) {
      final end = format.moofEnd(bytes);
      if (end != null) {
        if (end > length) throw const FormatException('moof runs past its segment');
        if (end > bytes.length) bytes = _join(bytes, await head(ByteRange(start + bytes.length, start + end - 1)));
        return format.parse(bytes, defaults: defaults);
      }
      if (bytes.length >= length) throw const FormatException('no moof in the segment');
      bytes = _join(bytes, await head(ByteRange(start + bytes.length, start + min<int>(length, bytes.length * 2) - 1)));
    }
  }

  static Uint8List _join(Uint8List front, Uint8List back) => Uint8List(front.length + back.length)
    ..setAll(0, front)
    ..setAll(front.length, back);

  /// What [build] throws for [error]. The detail is never a transport's own text, which can carry the signed URL.
  static Object _failure(Object error, {required bool closed}) {
    if (closed || error is CancelledException || error == const RipperError(RipperErrorKind.closed)) {
      return const RipperError(RipperErrorKind.closed);
    }
    return switch (error) {
      FormatException(:final message) => PlaybackError(PlaybackErrorKind.noSidx, message),
      PlaybackError() => error,
      RipperError() => PlaybackError(PlaybackErrorKind.noSource, '$error'),
      _ => PlaybackError(PlaybackErrorKind.noSource, '${error.runtimeType}'),
    };
  }
}

/// [slice] of a read of [whole]. A slice that ends inside it cancels the read there; one that runs to its end lets the
/// read end by itself, so the session keeps the segment and prefetches after it as after any read.
Stream<List<int>> _within(Stream<List<int>> Function() open, {required ByteRange whole, required ByteRange slice}) {
  late final StreamController<List<int>> controller;
  StreamSubscription<List<int>>? upstream;
  var position = whole.start;
  controller = StreamController<List<int>>(
    onListen: () {
      upstream = open().listen(
        (chunk) {
          final from = max(slice.start, position) - position;
          final to = min(slice.end + 1, position + chunk.length) - position;
          position += chunk.length;
          if (to > from) {
            controller.add(switch (chunk) {
              _ when from == 0 && to == chunk.length => chunk,
              final Uint8List bytes => Uint8List.sublistView(bytes, from, to),
              _ => chunk.sublist(from, to),
            });
          }
          if (position > slice.end && slice.end < whole.end) {
            upstream?.cancel().ignore();
            controller.close();
          }
        },
        onError: (Object error, StackTrace stack) {
          controller.addError(error, stack);
          controller.close();
        },
        onDone: controller.close,
        cancelOnError: true,
      );
    },
    onPause: () => upstream?.pause(),
    onResume: () => upstream?.resume(),
    onCancel: () => upstream?.cancel(),
  );
  return controller.stream;
}

/// [stream] read to the end, exactly [range]'s length; [cancel] cancels the subscription.
Future<Uint8List> _collect(Stream<List<int>> stream, ByteRange range, CancelToken cancel) {
  final builder = BytesBuilder(copy: false);
  final done = Completer<Uint8List>();
  void Function() unlink = () {};
  final subscription = stream.listen(
    builder.add,
    onError: (Object error, StackTrace stack) {
      unlink();
      if (!done.isCompleted) done.completeError(error, stack);
    },
    onDone: () {
      unlink();
      if (done.isCompleted) return;
      if (builder.length == range.length) {
        done.complete(builder.takeBytes());
      } else {
        done.completeError(RipperError.lengthMismatch(got: builder.length, expected: range.length));
      }
    },
    cancelOnError: true,
  );
  unlink = cancel.onCancel(() {
    subscription.cancel().ignore();
    if (!done.isCompleted) done.completeError(const CancelledException());
  });
  return done.future;
}

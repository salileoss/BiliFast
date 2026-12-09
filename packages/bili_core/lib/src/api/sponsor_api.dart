import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../devlog/log_event.dart';
import '../devlog/logger.dart';
import '../shared/clock.dart';
import 'http.dart';
import 'sponsor_models.dart';

/// 空降助手 (BilibiliSponsorBlock): the community's segments of a video and the anonymous count of skips. Nothing of
/// the account is sent.
abstract interface class SponsorApi {
  /// The segments of part [cid] of [bvid] that skip, mute or mark a point, in start order; empty when it has none.
  /// Throws when no node answers.
  Future<List<SkipSegment>> segments(String bvid, int cid);

  /// Counts one skip the player made of the segment [uuid]. Never throws: a report that fails is dropped.
  Future<void> reportViewed(String uuid);
}

/// No segments and no reports: tests, and wherever 空降助手 isn't wired.
final class NoSponsorApi implements SponsorApi {
  const NoSponsorApi();

  @override
  Future<List<SkipSegment>> segments(String bvid, int cid) async => const [];

  @override
  Future<void> reportViewed(String uuid) async {}
}

/// No 空降助手 node answered a lookup.
final class SponsorUnavailable implements Exception {
  const SponsorUnavailable();

  @override
  String toString() => 'SponsorUnavailable: no node answered';
}

/// The public nodes over [HTTPTransport], with no cookies. A lookup sends only the first four hex digits of the BV's
/// SHA-256, so it doesn't tell the node which video is playing; a view report names the skipped segment's UUID.
final class ClientSponsorApi implements SponsorApi {
  ClientSponsorApi(this._transport, {List<Uri>? nodes, Logger? logger, MonotonicClock? clock})
    : nodes = nodes ?? defaultNodes,
      _logger = logger ?? Logger.shared,
      _clock = clock ?? MonotonicClock.system;

  /// The revival's main node, then its official mirror.
  static final defaultNodes = [Uri.parse('https://bsb.prts.cc'), Uri.parse('https://bsb.mugendaimewtype.com')];

  static const _lookupTimeout = Duration(seconds: 6);
  static const _lookupDeadline = Duration(seconds: 10);
  static const _reportTimeout = Duration(seconds: 15);
  static const _reportDeadline = Duration(seconds: 15);
  static const _cacheMs = 60 * 60 * 1000;
  static const _cacheLimit = 256;
  static const _backoffFirstMs = 15 * 60 * 1000;
  static const _backoffMaxMs = 24 * 60 * 60 * 1000;

  final List<Uri> nodes;
  final HTTPTransport _transport;
  final Logger _logger;
  final MonotonicClock _clock;

  final Map<String, _Answer> _cache = {};
  final Map<String, Future<_Answer>> _inFlight = {};
  final Map<Uri, _Standing> _standing = {};

  @override
  Future<List<SkipSegment>> segments(String bvid, int cid) async {
    final prefix = sha256.convert(utf8.encode(bvid)).toString().substring(0, 4);
    final cached = _fresh(prefix);
    final answer = cached ?? await (_inFlight[prefix] ??= _shared(prefix));
    final kept = [
      for (final segment in answer.videos[bvid] ?? const <SkipSegment>[])
        if (segment.cid == cid) segment,
    ]..sort(_byStart);
    _logger.info(LogCategory.api, 'sponsor segments', {
      'kept': kept.length,
      'node': answer.host,
      'cached': cached != null,
      if (answer.dropped > 0) 'dropped': answer.dropped,
    });
    return kept;
  }

  @override
  Future<void> reportViewed(String uuid) async {
    final order = _order();
    if (order.isEmpty) return;
    final node = order.first;
    final url = _endpoint(node, '/api/viewedVideoSponsorTime', {'UUID': uuid});
    try {
      final response = await _send(url, method: 'POST', timeout: _reportTimeout, deadline: _reportDeadline);
      if (response.status < 200 || response.status > 299) {
        _logger.warn(LogCategory.api, 'sponsor view report failed', {'node': node.host, 'status': response.status});
      } else {
        _logger.info(LogCategory.api, 'sponsor view reported', {'node': node.host});
      }
    } on Object catch (error) {
      _logger.warn(LogCategory.api, 'sponsor view report failed', {'node': node.host, 'error': _errorKind(error)});
    }
  }

  _Answer? _fresh(String prefix) {
    final answer = _cache[prefix];
    if (answer == null) return null;
    if (_clock.nowMs() - answer.atMs < _cacheMs) return answer;
    _cache.remove(prefix);
    return null;
  }

  Future<_Answer> _shared(String prefix) => _fetch(prefix).whenComplete(() {
    // A block body: handed the removed future, which is this one, whenComplete would wait on itself.
    _inFlight.remove(prefix);
  });

  Future<_Answer> _fetch(String prefix) async {
    for (final node in _order()) {
      final decoded = await _ask(node, prefix);
      if (decoded == null) continue;
      final answer = _Answer(decoded.videos, decoded.dropped, node.host, _clock.nowMs());
      _remember(prefix, answer);
      return answer;
    }
    throw const SponsorUnavailable();
  }

  /// The node's answer under [prefix], or null when it failed.
  Future<_Decoded?> _ask(Uri node, String prefix) async {
    // No query: the node then answers every category and action it serves, while a list naming one it has turned
    // off gets 400 for the whole lookup.
    final url = _endpoint(node, '/api/skipSegments/$prefix');
    final HTTPResponse response;
    try {
      response = await _send(url, timeout: _lookupTimeout, deadline: _lookupDeadline);
    } on Object catch (error) {
      _failed(node, {'error': _errorKind(error)});
      return null;
    }
    // Older servers answer 404 for a prefix with no segments.
    if (response.status == 404) {
      _standing.remove(node);
      return (videos: const <String, List<SkipSegment>>{}, dropped: 0);
    }
    if (response.status != 200) {
      _failed(node, {'status': response.status});
      return null;
    }
    final decoded = _decode(response.body);
    if (decoded == null) {
      _failed(node, {'status': response.status, 'error': 'body'});
      return null;
    }
    _standing.remove(node);
    return decoded;
  }

  /// Sends a request cancelled once [deadline] has passed since it started: the transport's [timeout] bounds each
  /// wait, so a node that trickles its answer would otherwise hold it for good. A cancelled request throws a
  /// [TimeoutException].
  Future<HTTPResponse> _send(
    Uri url, {
    String method = 'GET',
    required Duration timeout,
    required Duration deadline,
  }) async {
    final abort = Completer<void>();
    final timer = Timer(deadline, abort.complete);
    try {
      return await _transport.send(HTTPRequest(url: url, method: method, timeout: timeout, abort: abort.future));
    } on Object catch (_, stack) {
      if (!abort.isCompleted) rethrow;
      Error.throwWithStackTrace(TimeoutException('sponsor request past its deadline', deadline), stack);
    } finally {
      timer.cancel();
    }
  }

  /// The nodes to try in order: those not backing off, or else the one whose backoff ends soonest.
  List<Uri> _order() {
    if (nodes.isEmpty) return const [];
    final now = _clock.nowMs();
    final ready = [
      for (final node in nodes)
        if ((_standing[node]?.untilMs ?? 0) <= now) node,
    ];
    if (ready.isNotEmpty) return ready;
    return [nodes.reduce((best, node) => _standing[node]!.untilMs < _standing[best]!.untilMs ? node : best)];
  }

  void _failed(Uri node, Map<String, Object> fields) {
    final standing = _standing.putIfAbsent(node, _Standing.new)..failures += 1;
    final backoff = math.min(_backoffFirstMs * math.pow(2, math.min(standing.failures - 1, 16)), _backoffMaxMs);
    standing.untilMs = _clock.nowMs() + backoff;
    _logger.warn(LogCategory.api, 'sponsor node failed', {'node': node.host, ...fields});
  }

  void _remember(String prefix, _Answer answer) {
    _cache.removeWhere((_, cached) => answer.atMs - cached.atMs >= _cacheMs);
    _cache.remove(prefix);
    if (_cache.length >= _cacheLimit) _cache.remove(_cache.keys.first);
    _cache[prefix] = answer;
  }

  static Uri _endpoint(Uri node, String path, [Map<String, String>? query]) {
    final base = node.path.endsWith('/') ? node.path.substring(0, node.path.length - 1) : node.path;
    return node.replace(path: '$base$path', queryParameters: query);
  }

  static String _errorKind(Object error) => error is TimeoutException ? 'timeout' : error.runtimeType.toString();

  static int _byStart(SkipSegment a, SkipSegment b) {
    final byStart = a.start.compareTo(b.start);
    return byStart != 0 ? byStart : a.end.compareTo(b.end);
  }

  /// Null when the body isn't a JSON array. An entry or segment that doesn't parse is skipped and counted in
  /// `dropped`; a segment the client leaves out ([_leftOut]) is skipped uncounted.
  static _Decoded? _decode(Uint8List body) {
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(body));
    } on FormatException {
      return null;
    }
    if (json is! List<Object?>) return null;
    final videos = <String, List<SkipSegment>>{};
    var dropped = 0;
    for (final entry in json) {
      if (entry case {'videoID': final String bvid, 'segments': final List<Object?> segments}) {
        final kept = videos.putIfAbsent(bvid, () => []);
        for (final raw in segments) {
          if (_leftOut(raw)) continue;
          final segment = _segment(raw);
          if (segment == null) {
            dropped += 1;
          } else {
            kept.add(segment);
          }
        }
      } else {
        dropped += 1;
      }
    }
    return (videos: videos, dropped: dropped);
  }

  /// A whole-video label (action `full`), or a category or action this client doesn't know.
  static bool _leftOut(Object? raw) => switch (raw) {
    {'category': final String key} when SponsorCategory.byKey(key) == null => true,
    {'actionType': final String key} when SponsorAction.byKey(key) == null => true,
    _ => false,
  };

  static SkipSegment? _segment(Object? raw) {
    if (raw is! Map<String, Object?>) return null;
    final cid = switch (raw['cid']) {
      final int value => value,
      final String value => int.tryParse(value),
      _ => null,
    };
    final category = switch (raw['category']) {
      final String key => SponsorCategory.byKey(key),
      _ => null,
    };
    final action = switch (raw['actionType']) {
      final String key => SponsorAction.byKey(key),
      _ => null,
    };
    final uuid = raw['UUID'];
    final span = raw['segment'];
    if (cid == null || category == null || action == null || uuid is! String || uuid.isEmpty) return null;
    if (span is! List<Object?> || span.length < 2) return null;
    final start = _seconds(span[0]);
    final end = action == SponsorAction.poi ? start : _seconds(span[1]);
    if (start == null || end == null || start < 0 || end < start) return null;
    return SkipSegment(uuid: uuid, cid: cid, category: category, action: action, start: start, end: end);
  }

  static double? _seconds(Object? value) => value is num && value.isFinite ? value.toDouble() : null;
}

typedef _Decoded = ({Map<String, List<SkipSegment>> videos, int dropped});

final class _Answer {
  _Answer(this.videos, this.dropped, this.host, this.atMs);

  final Map<String, List<SkipSegment>> videos;

  /// The answer's entries and segments that didn't parse.
  final int dropped;
  final String host;
  final double atMs;
}

final class _Standing {
  int failures = 0;
  double untilMs = 0;
}

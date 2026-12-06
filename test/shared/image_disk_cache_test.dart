import 'dart:async';
import 'dart:io';

import 'package:bili_core/api.dart' show BiliClient, HTTPRequest, HTTPResponse, HTTPTransport;
import 'package:bili_core/devlog.dart';
import 'package:bilifast/shared/image_disk_cache.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

/// A signed address, so a log line carrying any of it shows.
const _a = 'https://i0.hdslb.com/bfs/archive/a.jpg@240w_180h_1c.webp?sign=SECRET1&t=1';
const _b = 'https://i1.hdslb.com/bfs/face/b.jpg@120w_120h_1c.webp?sign=SECRET2&t=2';
const _c = 'https://i2.hdslb.com/bfs/archive/c.jpg';

/// Answers each download with [size] bytes of the ask's number; [hold] keeps answers back until it completes.
final class _Fetch {
  final asked = <Uri>[];
  final headers = <Map<String, String>?>[];
  int size = 100;
  Future<void>? hold;
  Object? error;

  Future<Uint8List> call(Uri url, Map<String, String>? headers) async {
    asked.add(url);
    this.headers.add(headers);
    await hold;
    final failure = error;
    if (failure != null) throw failure;
    return Uint8List.fromList(List.filled(size, asked.length));
  }
}

/// Answers every request with [status] and [body], recording what was asked; while [hold] is pending, answers wait
/// for it. [answerDelay] holds each answer's headers back, and [bodyDelay] its body after them.
final class _Client implements HttpClient {
  _Client(this.status, this.body, {this.answerDelay = Duration.zero, this.bodyDelay = Duration.zero});

  final int status;
  final List<int> body;
  final Duration answerDelay;
  final Duration bodyDelay;
  final asked = <Uri>[];
  final sentHeaders = <String, Object>{};
  Future<void>? hold;
  int aborted = 0;

  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    asked.add(url);
    return _Request(this, hold);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Request implements HttpClientRequest {
  _Request(this._client, this._hold);

  final _Client _client;
  final Future<void>? _hold;

  @override
  late final HttpHeaders headers = _Headers(_client.sentHeaders);

  @override
  Future<HttpClientResponse> close() async {
    await _hold;
    await Future<void>.delayed(_client.answerDelay);
    return _Response(_client.status, _client.body, _client.bodyDelay);
  }

  @override
  void abort([Object? exception, StackTrace? stackTrace]) => _client.aborted++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Headers implements HttpHeaders {
  _Headers(this._sent);

  final Map<String, Object> _sent;

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) => _sent[name] = value;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(this.statusCode, this._body, this._delay);

  @override
  final int statusCode;
  final List<int> _body;
  final Duration _delay;

  @override
  int get contentLength => _body.length;

  @override
  HttpClientResponseCompressionState get compressionState => HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) =>
      Stream.fromFuture(Future<List<int>>.delayed(_delay, () => _body))
          .listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Stands in for URLSession's client under [PictureSession.over]: answers [body] once [answerDelay] has passed, its
/// body [bodyDelay] after its headers.
final class _HttpClient extends http.BaseClient {
  _HttpClient({required this.answerDelay, required this.bodyDelay});

  final Duration answerDelay;
  final Duration bodyDelay;
  final List<int> body = List.filled(2048, 7);
  final sent = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    sent.add(request);
    await Future<void>.delayed(answerDelay);
    return http.StreamedResponse(Stream.fromFuture(Future<List<int>>.delayed(bodyDelay, () => body)), HttpStatus.ok);
  }
}

/// Stands in for the iPhone's URLSession: records each request and answers [status] with [body]; while [hold] is
/// pending, answers wait for it, and [error] is thrown in place of an answer.
final class _Transport implements HTTPTransport {
  final sent = <HTTPRequest>[];
  int status = HttpStatus.ok;
  List<int> body = const [1, 2, 3];
  Future<void>? hold;
  Object? error;

  @override
  Future<HTTPResponse> send(HTTPRequest request) async {
    sent.add(request);
    await hold;
    final failure = error;
    if (failure != null) throw failure;
    return HTTPResponse(status: status, headers: const {}, body: Uint8List.fromList(body), finalURL: request.url);
  }
}

/// As cupertino_http's errors, whose text carries the address.
final class _AddressedError implements Exception {
  const _AddressedError(this.url);

  final Uri url;

  @override
  String toString() => 'ClientException: connection lost, uri=$url';
}

/// Whether the folder can be listed, and how often it was tried, by walks and trims alike.
final class _Listing {
  Object? error;
  int tries = 0;

  /// Inline, so a test sees the trim's IO in its own isolate.
  Future<TrimResult> trim(TrimPlan plan) async {
    tries += 1;
    final failure = error;
    if (failure != null) throw failure;
    return plan.run();
  }
}

/// A cache whose folder can't be listed while [listError] is set; [listings] counts the tries.
final class _Unlisted extends ImageDiskCache {
  _Unlisted({required String folder, required int capBytes, required ImageFetch fetch})
    : this._(folder, capBytes, fetch, _Listing());

  _Unlisted._(String folder, int capBytes, ImageFetch fetch, this._listing)
    : super(folder: folder, capBytes: capBytes, fetch: fetch, trimRunner: _listing.trim);

  final _Listing _listing;

  Object? get listError => _listing.error;
  set listError(Object? error) => _listing.error = error;
  int get listings => _listing.tries;

  @override
  Stream<FileSystemEntity> listFolder() {
    _listing.tries += 1;
    final error = listError;
    return error == null ? super.listFolder() : Stream.error(error);
  }
}

const _denied = FileSystemException('Directory listing failed', '', OSError('Access is denied.', 5));

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  late Directory folder;
  late MemorySink logs;
  late _Fetch fetch;
  final caches = <ImageDiskCache>[];

  ImageDiskCache cacheOf({int capBytes = ImageDiskCache.defaultCapBytes, String? at}) {
    final cache = ImageDiskCache(folder: at ?? folder.path, capBytes: capBytes, fetch: fetch.call);
    caches.add(cache);
    return cache;
  }

  _Unlisted unlisted({int capBytes = ImageDiskCache.defaultCapBytes, String? at}) {
    final cache = _Unlisted(folder: at ?? folder.path, capBytes: capBytes, fetch: fetch.call);
    caches.add(cache);
    return cache;
  }

  List<String> names() => [
    for (final entity in folder.listSync())
      if (entity is File) entity.uri.pathSegments.last,
  ]..sort();

  Iterable<LogEvent> logged(String message) => logs.events.where((event) => event.msg == message);

  Future<void> age(File file, Duration by) => file.setLastModified(DateTime.now().subtract(by));

  /// Until the [count]th download is out: the stored copy's read before it is real IO, which an event-queue pump
  /// doesn't wait for under load.
  Future<void> untilAsked(int count) async {
    while (fetch.asked.length < count) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  setUp(() async {
    folder = await Directory.systemTemp.createTemp('image_cache');
    logs = MemorySink();
    Logger.shared.add(logs);
    fetch = _Fetch();
  });

  tearDown(() async {
    for (final cache in caches) {
      await cache.settle();
      cache.dispose();
    }
    caches.clear();
    Logger.shared.remove(logs);
    for (final event in logs.events) {
      final line = [event.msg, for (final value in event.f.values) '${value.toJson()}'].join(' ');
      for (final part in ['hdslb', 'http', 'SECRET', '/bfs/']) {
        expect(line, isNot(contains(part)), reason: 'no address reaches the log: "$line"');
      }
    }
    await folder.delete(recursive: true);
  });

  test('a stored picture comes from storage, even after a relaunch, without downloading', () async {
    final first = cacheOf();
    final downloaded = await first.bytes(_a);
    await first.settle();
    expect(fetch.asked, hasLength(1));

    expect(await first.bytes(_a), downloaded);
    final relaunched = cacheOf();
    fetch.error = StateError('the network is not asked');
    expect(await relaunched.bytes(_a), downloaded);
    expect(fetch.asked, hasLength(1));
  });

  test('a miss downloads the address with its headers and stores the picture under a hash of the address', () async {
    final cache = cacheOf();
    final bytes = await cache.bytes(_a, headers: const {'Referer': 'https://www.bilibili.com'});
    await cache.settle();
    expect('${fetch.asked.single}', _a);
    expect(fetch.headers.single, {'Referer': 'https://www.bilibili.com'});
    expect(await cache.fileOf(_a).readAsBytes(), bytes);
    expect(names().single, isNot(contains('hdslb')));
    expect(cache.fileOf(_a).path, isNot(cache.fileOf(_b).path));
  });

  test('asks for one address at once share one download', () async {
    final cache = cacheOf();
    final release = Completer<void>();
    fetch.hold = release.future;
    final first = cache.bytes(_a);
    final second = cache.bytes(_a);
    await pumpEventQueue();
    expect(fetch.asked, hasLength(1));
    release.complete();
    expect(await first, await second);
    expect(fetch.asked, hasLength(1));
  });

  group('storedFile', () {
    test('answers the file only once it is written, sharing the download asked for it', () async {
      final cache = cacheOf();
      final release = Completer<void>();
      fetch.hold = release.future;
      final shown = cache.bytes(_a);
      final stored = cache.storedFile(_a, headers: const {'Referer': 'https://www.bilibili.com'});
      release.complete();
      final file = await stored;
      expect(file?.path, cache.fileOf(_a).path);
      expect(await file!.readAsBytes(), await shown);
      expect(fetch.asked, hasLength(1));
    });

    test('a stored copy answers at once, without downloading', () async {
      final cache = cacheOf();
      await cache.bytes(_a);
      await cache.settle();
      fetch.error = StateError('the network is not asked');
      expect((await cacheOf().storedFile(_a))?.path, cache.fileOf(_a).path);
      expect(fetch.asked, hasLength(1));
    });

    test('null for an empty answer, a write that fails, or a clear while downloading', () async {
      final cache = cacheOf();
      await cache.start();
      fetch.size = 0;
      final downloads = <PictureDownload>[];
      expect(await cache.storedFile(_a, onDownloaded: downloads.add), isNull);
      expect(downloads.single.bytes, 0);

      fetch.size = 100;
      Directory(cache.fileOf(_b).path).createSync();
      expect(await cache.storedFile(_b), isNull);

      final release = Completer<void>();
      fetch.hold = release.future;
      final stored = cache.storedFile(_c);
      await untilAsked(3);
      await cache.clear();
      release.complete();
      expect(await stored, isNull);
      expect(cache.fileOf(_c).existsSync(), isFalse);
    });

    test('a failed download throws as bytes does', () async {
      fetch.error = const HttpException('gone');
      await expectLater(cacheOf().storedFile(_a), throwsA(isA<HttpException>()));
    });
  });

  test('a picture is written under a temporary name and renamed, so a half-written one is never read', () async {
    final halfWritten = File('${cacheOf().fileOf(_a).path}.deadrun-0.tmp')..writeAsBytesSync([1, 2]);
    final cache = cacheOf();
    expect(await cache.bytes(_a), hasLength(100), reason: 'the half-written file is no picture');
    await cache.settle();
    expect(fetch.asked, hasLength(1));
    expect(await cache.fileOf(_a).length(), 100);
    expect(names(), [cache.fileOf(_a).uri.pathSegments.last, halfWritten.uri.pathSegments.last]..sort());

    await cacheOf().start();
    expect(halfWritten.existsSync(), isFalse, reason: 'start deletes what a run that died mid-write left');
    expect(cache.fileOf(_a).existsSync(), isTrue);
  });

  test('start makes the folder, totals it and, past the cap, deletes the oldest first to well under it', () async {
    final seed = cacheOf();
    final files = [for (var i = 0; i < 5; i++) seed.fileOf('$_c?n=$i')];
    for (final (index, file) in files.indexed) {
      file.writeAsBytesSync(List.filled(300, index));
      await age(file, Duration(hours: 5 - index));
    }
    await cacheOf(capBytes: 1000).start();
    expect(files.map((file) => file.existsSync()), [false, false, false, true, true]);
    final log = logged('image cache').single;
    expect(log.f['files']?.toJson(), 2);
    expect(log.f['trimmed']?.toJson(), 3);
    expect(log.f['mb']?.toJson(), 0.0);

    final fresh = '${folder.path}${Platform.pathSeparator}made';
    await cacheOf(at: fresh).start();
    expect(Directory(fresh).existsSync(), isTrue);
  });

  test('past the cap during a run, the oldest go in the background', () async {
    final cache = cacheOf(capBytes: 1000);
    await cache.start();
    fetch.size = 400;
    await cache.bytes(_a);
    await cache.bytes(_b);
    await cache.settle();
    await age(cache.fileOf(_a), const Duration(hours: 2));
    await age(cache.fileOf(_b), const Duration(hours: 1));
    expect(logged('image cache trimmed'), isEmpty);

    await cache.bytes(_c);
    await cache.settle();
    expect(cache.fileOf(_a).existsSync(), isFalse);
    expect(cache.fileOf(_b).existsSync(), isTrue);
    expect(cache.fileOf(_c).existsSync(), isTrue);
    expect(await cache.sizeBytes(), 800);
    expect(logged('image cache trimmed').single.f['trimmed']?.toJson(), 1);
  });

  test('a picture shown again is kept over one long unseen', () async {
    final cache = cacheOf(capBytes: 1000);
    await cache.start();
    fetch.size = 400;
    await cache.bytes(_a);
    await cache.bytes(_b);
    await cache.settle();
    await age(cache.fileOf(_a), const Duration(hours: 2));
    await age(cache.fileOf(_b), const Duration(hours: 1));
    await cache.bytes(_a);
    await cache.bytes(_c);
    await cache.settle();
    // The touch on a hit is not awaited; it lands long before the trim lists the folder.
    expect(cache.fileOf(_a).existsSync(), isTrue);
    expect(cache.fileOf(_b).existsSync(), isFalse);
  });

  test('after a start that could not list the folder, the next store counts it afresh and the cap holds', () async {
    final cache = unlisted(capBytes: 1000)..listError = _denied;
    await cache.start();
    expect(logged('image cache not read').single.f['error']?.toJson(), 'Access is denied.');
    cache.listError = null;
    fetch.size = 400;
    await cache.bytes(_a);
    await cache.settle();
    expect(logged('image cache').single.f['files']?.toJson(), 1, reason: 'counted afresh');
    await age(cache.fileOf(_a), const Duration(hours: 2));
    await cache.bytes(_b);
    await cache.settle();
    await age(cache.fileOf(_b), const Duration(hours: 1));

    await cache.bytes(_c);
    await cache.settle();
    expect(cache.fileOf(_a).existsSync(), isFalse);
    expect(await cache.sizeBytes(), 800);
  });

  test('a trim that cannot list the folder warns once and is tried again only after more stores', () async {
    final cache = unlisted(capBytes: 1000);
    await cache.start();
    cache.listError = _denied;
    final before = cache.listings;
    fetch.size = 400;
    for (var i = 0; i < 20; i++) {
      await cache.bytes('$_c?n=$i');
      await cache.settle();
    }
    expect(logged('image cache not trimmed').single.f['error']?.toJson(), 'Access is denied.');
    // The third store passed the cap and its trim failed; the next 16 were let by, and the twentieth tried again.
    expect(cache.listings - before, 2);
  });

  group('the trim, off the UI isolate', () {
    /// Forty pictures of mixed sizes and ages, a dead run's temporary file and a folder.
    void seed(Directory into) {
      final names = ImageDiskCache(folder: into.path);
      for (var i = 0; i < 40; i++) {
        final file = names.fileOf('$_c?n=$i')..writeAsBytesSync(List.filled(50 + (i * 37) % 200, i));
        file.setLastModifiedSync(DateTime.now().subtract(Duration(minutes: 10 + (i * 17) % 40 * 3)));
      }
      File('${names.fileOf(_a).path}.deadrun-0.tmp').writeAsBytesSync([1, 2]);
      Directory(names.fileOf(_b).path).createSync();
    }

    /// The trim as it ran on the UI isolate before: the oldest first, to 80% of the cap.
    Set<String> keptBefore(Directory from, int capBytes) {
      final pictures = [
        for (final entity in from.listSync())
          if (entity is File && !entity.path.endsWith('.tmp')) (entity, entity.statSync()),
      ]..sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      var total = pictures.fold(0, (sum, picture) => sum + picture.$2.size);
      final kept = {for (final (file, _) in pictures) file.uri.pathSegments.last};
      for (final (file, stat) in pictures) {
        if (total <= capBytes * 0.8) break;
        kept.remove(file.uri.pathSegments.last);
        total -= stat.size;
      }
      return kept;
    }

    test('deletes the same pictures as before, in an isolate or inline', () async {
      const capBytes = 3000;
      final inline = Directory('${folder.path}${Platform.pathSeparator}inline')..createSync();
      seed(folder);
      seed(inline);
      final expected = keptBefore(folder, capBytes);
      expect(expected.length, inInclusiveRange(10, 35), reason: 'the fixture trims some, not all');

      await cacheOf(capBytes: capBytes).start();
      final runs = <TrimPlan>[];
      final inlineCache = ImageDiskCache(
        folder: inline.path,
        capBytes: capBytes,
        trimRunner: (plan) async => (runs..add(plan)).last.run(),
      );
      caches.add(inlineCache);
      await inlineCache.start();
      expect(runs, hasLength(1));

      for (final at in [folder, inline]) {
        final files = {
          for (final entity in at.listSync())
            if (entity is File) entity.uri.pathSegments.last,
        };
        expect(files, expected, reason: "the same pictures kept, the dead run's temporary file gone");
      }
      final lines = logged('image cache').toList();
      expect(lines, hasLength(2));
      for (final line in lines) {
        expect(line.f['files']?.toJson(), expected.length);
        expect(line.f['trimmed']?.toJson(), 40 - expected.length);
      }
    });

    test('never deletes a picture written or read after its listing began', () async {
      final cache = cacheOf(capBytes: 100);
      final old = cache.fileOf(_a)..writeAsBytesSync(List.filled(300, 1));
      await age(old, const Duration(hours: 2));
      final later = cache.fileOf(_b)..writeAsBytesSync(List.filled(300, 2));
      // Stands in for a store or a read landing between the listing and the deletes.
      await later.setLastModified(DateTime.now().add(const Duration(minutes: 1)));
      await cache.start();
      expect(old.existsSync(), isFalse);
      expect(later.existsSync(), isTrue);
      final log = logged('image cache').single;
      expect(log.f['files']?.toJson(), 1);
      expect(log.f['trimmed']?.toJson(), 1);
      expect(await cache.sizeBytes(), 300);
    });

    test('sizeBytes answers the tracked total without walking the folder again', () async {
      final cache = unlisted();
      await cache.start();
      fetch.size = 250;
      await cache.bytes(_a);
      await cache.bytes(_b);
      await cache.settle();
      final listed = cache.listings;
      File('${folder.path}${Platform.pathSeparator}unseen').writeAsBytesSync(List.filled(1000, 0));
      expect(await cache.sizeBytes(), 500);
      expect(cache.listings, listed, reason: 'no walk');
    });

    test('runs through the runner given: the plan as plain data, the index and the log from its result', () async {
      final plans = <TrimPlan>[];
      final cache = ImageDiskCache(
        folder: folder.path,
        capBytes: 1000,
        fetch: fetch.call,
        trimRunner: (plan) async {
          plans.add(plan);
          return const TrimResult(files: 7, bytes: 1500, trimmed: 2);
        },
      );
      caches.add(cache);
      await cache.start();
      expect(plans.single.folder, folder.path);
      expect(plans.single.capBytes, 1000);
      expect(plans.single.leftovers, isTrue);
      expect(plans.single.runTag, isNotEmpty);
      final log = logged('image cache').single;
      expect(log.f['files']?.toJson(), 7);
      expect(log.f['trimmed']?.toJson(), 2);
      expect(await cache.sizeBytes(), 1500);

      await cache.bytes(_a);
      await cache.settle();
      expect(plans, hasLength(2), reason: 'still past the cap');
      expect(plans.last.leftovers, isFalse);
      expect(plans.last.runTag, plans.first.runTag);
      expect(logged('image cache trimmed'), hasLength(1));
    });

    test("a clear while a trim runs keeps the clear's count", () async {
      final release = Completer<void>();
      var trims = 0;
      final cache = ImageDiskCache(
        folder: folder.path,
        capBytes: 50,
        fetch: fetch.call,
        trimRunner: (plan) async {
          if (trims++ == 0) return const TrimResult(files: 0, bytes: 0, trimmed: 0);
          await release.future;
          return const TrimResult(files: 3, bytes: 999, trimmed: 0);
        },
      );
      caches.add(cache);
      await cache.start();
      await cache.storedFile(_a);
      expect(trims, 2, reason: 'the store passed the cap');
      await cache.clear();
      release.complete();
      await cache.settle();
      expect(await cache.sizeBytes(), 0);
    });

    test('pictures stored while a trim runs stay in the total, each counted once', () async {
      final beforeListing = Completer<void>();
      final listed = Completer<void>();
      final afterListing = Completer<void>();
      var trims = 0;
      final cache = ImageDiskCache(
        folder: folder.path,
        capBytes: 500,
        fetch: fetch.call,
        trimRunner: (plan) async {
          if (trims++ == 0) return plan.run();
          await beforeListing.future;
          // Counts only, so the test's pictures all stay.
          final result = TrimPlan(
            folder: plan.folder,
            capBytes: 1 << 40,
            leftovers: false,
            runTag: plan.runTag,
            freshSince: plan.freshSince,
          ).run();
          listed.complete();
          await afterListing.future;
          return result;
        },
      );
      caches.add(cache);
      await cache.start();
      fetch.size = 600;
      await cache.storedFile(_a);
      expect(trims, 2, reason: 'the store passed the cap');

      fetch.size = 400;
      await cache.storedFile(_b);
      beforeListing.complete();
      await listed.future;
      fetch.size = 300;
      await cache.storedFile(_c);
      afterListing.complete();
      await cache.settle();
      expect(await cache.sizeBytes(), 1300, reason: 'the one stored before the listing is not counted twice');
    });
  });

  test('sizeBytes totals the folder; a folder not made yet is empty', () async {
    expect(await cacheOf(at: '${folder.path}${Platform.pathSeparator}missing').sizeBytes(), 0);
    final cache = cacheOf();
    await cache.bytes(_a);
    fetch.size = 250;
    await cache.bytes(_b);
    await cache.settle();
    expect(await cache.sizeBytes(), 350);
  });

  test('a folder that cannot be listed warns with the reason; one not made yet is quietly empty', () async {
    final missing = cacheOf(at: '${folder.path}${Platform.pathSeparator}missing');
    expect(await missing.sizeBytes(), 0);
    await missing.clear();
    expect(logged('image cache cleared').single.f['files']?.toJson(), 0);
    expect(logs.events.where((event) => event.level == LogLevel.warn), isEmpty);

    final denied = unlisted()..listError = _denied;
    expect(await denied.sizeBytes(), 0);
    expect(logged('image cache size not read').single.f['error']?.toJson(), 'Access is denied.');
    await denied.clear();
    final warning = logged('image cache not cleared').single;
    expect(warning.f['error']?.toJson(), 'Access is denied.');
    expect(warning.f['files']?.toJson(), 0);
    expect(logged('image cache cleared'), hasLength(1), reason: "only the missing folder's");
  });

  test('clear deletes every stored picture, and a download in flight is not stored after it', () async {
    final cache = cacheOf();
    await cache.start();
    await cache.bytes(_a);
    await cache.settle();
    final release = Completer<void>();
    fetch.hold = release.future;
    final flying = cache.bytes(_b);
    await untilAsked(2);

    await cache.clear();
    release.complete();
    expect(await flying, hasLength(100), reason: 'the page still gets its picture');
    await cache.settle();
    expect(names(), isEmpty);
    expect(await cache.sizeBytes(), 0);
    expect(logged('image cache cleared').single.f['files']?.toJson(), 1);

    fetch.hold = null;
    await cache.bytes(_a);
    expect(fetch.asked, hasLength(3), reason: 'a cleared picture downloads again');
  });

  test('forget deletes a stored picture, so the next ask downloads it again', () async {
    final cache = cacheOf();
    await cache.bytes(_a);
    await cache.settle();
    await cache.forget(_a);
    expect(cache.fileOf(_a).existsSync(), isFalse);
    await cache.forget(_b);
    await cache.bytes(_a);
    expect(fetch.asked, hasLength(2));
  });

  test('forget waits for the store under way', () async {
    final cache = cacheOf();
    await cache.bytes(_a);
    await cache.forget(_a);
    await cache.settle();
    expect(cache.fileOf(_a).existsSync(), isFalse);
  });

  group('a download timed', () {
    const delay = Duration(milliseconds: 80);

    /// Whole ms are cut, never rounded, so a measured wait can read a ms short of [delay].
    final atLeast = greaterThanOrEqualTo(delay.inMilliseconds - 10);

    tearDown(() {
      debugNetworkImageHttpClientProvider = null;
      ImageDiskCache.session = null;
    });

    test("is handed to the ask that made it, with its size; a stored copy and another ask's download aren't", () async {
      final cache = cacheOf();
      final heard = <PictureDownload>[];
      final release = Completer<void>();
      fetch.hold = release.future;
      final first = cache.bytes(_a, onDownloaded: heard.add);
      final second = cache.bytes(_a, onDownloaded: (_) => fail('it joined the first ask'));
      release.complete();
      await Future.wait([first, second]);
      expect(heard, hasLength(1));
      expect(heard.single.bytes, 100);
      expect(heard.single.firstByteMs, heard.single.totalMs, reason: 'an injected fetch tells no headers apart');
      await cache.settle();

      await cache.bytes(_a, onDownloaded: (_) => fail('stored'));
      fetch.error = NetworkImageLoadException(statusCode: 404, uri: Uri.parse(_b));
      await expectLater(cache.bytes(_b, onDownloaded: (_) => fail('no picture came')), throwsA(anything));
      expect(heard, hasLength(1));
    });

    test('through dart:io, its first byte is when the headers came and its total when the body had', () async {
      final client = _Client(HttpStatus.ok, [1, 2, 3], answerDelay: delay, bodyDelay: delay);
      debugNetworkImageHttpClientProvider = () => client;
      final cache = ImageDiskCache(folder: folder.path);
      caches.add(cache);
      final heard = <PictureDownload>[];
      expect(await cache.bytes(_a, onDownloaded: heard.add), [1, 2, 3]);
      final (:firstByteMs, :totalMs, :bytes) = heard.single;
      expect(firstByteMs, atLeast);
      expect(totalMs - firstByteMs, atLeast);
      expect(bytes, 3);
    });

    test("through the picture session, URLSession's client tells when the headers came", () async {
      final client = _HttpClient(answerDelay: delay, bodyDelay: delay);
      ImageDiskCache.session = PictureSession.over(client);
      final cache = ImageDiskCache(folder: folder.path);
      caches.add(cache);
      final heard = <PictureDownload>[];
      expect(await cache.bytes(_c, headers: const {'User-Agent': 'test'}, onDownloaded: heard.add), client.body);
      expect('${client.sent.single.url}', _c);
      expect(client.sent.single.headers, {'User-Agent': 'test'});
      final (:firstByteMs, :totalMs, :bytes) = heard.single;
      expect(firstByteMs, atLeast);
      expect(totalMs - firstByteMs, atLeast);
      expect(bytes, 2048);

      // Over a transport that doesn't tell, the first byte is the total.
      ImageDiskCache.session = PictureSession(_Transport());
      await cache.bytes(_b, onDownloaded: heard.add);
      expect(heard.last.firstByteMs, heard.last.totalMs);
    });
  });

  group('the download', () {
    tearDown(() => debugNetworkImageHttpClientProvider = null);

    test('sends the headers and answers the body for a 200', () async {
      final client = _Client(HttpStatus.ok, [1, 2, 3]);
      debugNetworkImageHttpClientProvider = () => client;
      final cache = ImageDiskCache(folder: folder.path);
      caches.add(cache);
      expect(await cache.bytes(_a, headers: const {'User-Agent': 'test'}), [1, 2, 3]);
      expect('${client.asked.single}', _a);
      expect(client.sentHeaders, {'User-Agent': 'test'});
    });

    test('one that stalls gives up after its timeout with a TimeoutException and closes the connection', () async {
      final client = _Client(HttpStatus.ok, [1, 2, 3])..hold = Completer<void>().future;
      debugNetworkImageHttpClientProvider = () => client;
      expect(ImageDiskCache.downloadTimeout, const Duration(seconds: 30));
      await expectLater(
        ImageDiskCache.download(Uri.parse(_a), null, timeout: const Duration(milliseconds: 50)),
        throwsA(isA<TimeoutException>()),
      );
      expect(client.aborted, 1);
    });

    test('after one stalled, the next ask for that address downloads afresh', () async {
      final client = _Client(HttpStatus.ok, [1, 2, 3])..hold = Completer<void>().future;
      debugNetworkImageHttpClientProvider = () => client;
      final cache = ImageDiskCache(
        folder: folder.path,
        fetch: (url, headers) => ImageDiskCache.download(url, headers, timeout: const Duration(milliseconds: 50)),
      );
      caches.add(cache);
      await expectLater(cache.bytes(_a), throwsA(isA<TimeoutException>()));
      await cache.settle();
      client.hold = null;
      expect(await cache.bytes(_a), [1, 2, 3]);
      expect(client.asked, hasLength(2));
    });

    test('a status other than 200 throws NetworkImageLoadException and stores nothing', () async {
      debugNetworkImageHttpClientProvider = () => _Client(HttpStatus.notFound, const []);
      await expectLater(
        ImageDiskCache.download(Uri.parse(_b), null),
        throwsA(isA<NetworkImageLoadException>().having((error) => error.statusCode, 'statusCode', 404)),
      );
      final cache = ImageDiskCache(folder: folder.path);
      caches.add(cache);
      await expectLater(cache.bytes(_b), throwsA(isA<NetworkImageLoadException>()));
      await cache.settle();
      expect(names(), isEmpty);
    });
  });

  group('the picture session', () {
    const cover = 'https://i1.hdslb.com/bfs/archive/cover.jpg@633w_475h_1c_90q.jpg';
    late _Transport transport;
    late DateTime now;
    late PictureSession session;

    setUp(() {
      transport = _Transport();
      now = DateTime(2026, 10, 23, 12);
      session = PictureSession(transport, now: () => now);
    });

    tearDown(() {
      ImageDiskCache.session = null;
      debugNetworkImageHttpClientProvider = null;
    });

    test('the PC has none: pictures come through dart:io there', () {
      expect(PictureSession.platform(), isNull);
      expect(ImageDiskCache.session, isNull);
    });

    test(
      'with one, every download goes through it: a GET with the headers and a 15 s wait, the body for a 200',
      () async {
        final dartIo = _Client(HttpStatus.ok, [9]);
        debugNetworkImageHttpClientProvider = () => dartIo;
        ImageDiskCache.session = session;
        final cache = ImageDiskCache(folder: folder.path);
        caches.add(cache);
        expect(await cache.bytes(_a, headers: const {'User-Agent': 'test'}), [1, 2, 3]);
        final request = transport.sent.single;
        expect(request.method, 'GET');
        expect('${request.url}', _a);
        expect(request.headers, {'User-Agent': 'test'});
        expect(request.timeout, PictureSession.requestTimeout);
        expect(PictureSession.requestTimeout, const Duration(seconds: 15));
        expect(request.body, isNull);
        expect(dartIo.asked, isEmpty, reason: 'dart:io is not asked as well');
        expect(session.open, isTrue);
      },
    );

    test('a status other than 200 throws NetworkImageLoadException; the connection still answered', () async {
      transport.status = HttpStatus.notFound;
      await expectLater(
        session.download(Uri.parse(_b), null),
        throwsA(isA<NetworkImageLoadException>().having((error) => error.statusCode, 'statusCode', 404)),
      );
      expect(session.open, isTrue);
    });

    test('one that never answers gives up after its timeout with a TimeoutException', () async {
      transport.hold = Completer<void>().future;
      expect(ImageDiskCache.downloadTimeout, const Duration(seconds: 30));
      await expectLater(
        session.download(Uri.parse(_a), null, timeout: const Duration(milliseconds: 50)),
        throwsA(isA<TimeoutException>()),
      );
      expect(session.open, isFalse);
    });

    test(
      'past its timeout the request is cancelled too, as URLSession only gives up on a wait between chunks',
      () async {
        transport.hold = Completer<void>().future;
        var cancelled = false;
        final download = session.download(Uri.parse(_a), null, timeout: const Duration(milliseconds: 200));
        unawaited(transport.sent.single.abort!.then((_) => cancelled = true));
        await pumpEventQueue();
        expect(cancelled, isFalse);
        await expectLater(download, throwsA(isA<TimeoutException>()));
        await pumpEventQueue();
        expect(cancelled, isTrue);
      },
    );

    test("a failure on the way is a network failure whose text leaves the address out", () async {
      transport.error = _AddressedError(Uri.parse(_a));
      final failure = await session.download(Uri.parse(_a), null).then<Object?>((_) => null, onError: (Object e) => e);
      expect(failure, isA<PictureDownloadException>().having((error) => error.reason, 'reason', '_AddressedError'));
      expect(failure, isA<IOException>(), reason: 'kept on disk: a network failure is no bad picture');
      expect('$failure', isNot(contains('hdslb')));
    });

    group('warmed as a refresh starts', () {
      test(
        'sends a HEAD with the picture headers for the given picture before any download, at most one at once',
        () async {
          final hold = Completer<void>();
          transport.hold = hold.future;
          final sent = session.warm(picture: cover);
          expect(sent, isNotNull);
          final head = transport.sent.single;
          expect(head.method, 'HEAD');
          expect('${head.url}', cover);
          expect(head.headers, BiliClient.mediaHeaders);
          expect(head.headers.keys.map((name) => name.toLowerCase()), isNot(contains('cookie')));
          expect(session.warming, isTrue);
          expect(session.warm(picture: cover), isNull, reason: 'one is out');
          expect(transport.sent, hasLength(1));

          hold.complete();
          expect(await sent, isTrue);
          expect(session.warming, isFalse);
          expect(session.open, isTrue);
          expect(logged('picture warm failed'), isEmpty);
        },
      );

      test('skipped while the connection answered within 10 s; sent again after', () async {
        expect(session.warm(picture: cover), isNotNull);
        await pumpEventQueue();
        now = now.add(const Duration(seconds: 9));
        expect(session.warm(picture: cover), isNull);
        await session.download(Uri.parse(cover), null);
        now = now.add(const Duration(seconds: 9));
        expect(session.warm(picture: cover), isNull, reason: 'a download answered 9 s ago');
        now = now.add(PictureSession.keepAlive);
        expect(session.warm(picture: cover), isNotNull);
        expect([for (final request in transport.sent) request.method], ['HEAD', 'GET', 'HEAD']);
      });

      test('asks for the last picture downloaded on i1 without a query, in place of the one given', () async {
        const face = 'https://i1.hdslb.com/bfs/face/f.jpg@120w_120h_1c.webp';
        await session.download(Uri.parse(face), null);
        await session.download(Uri.parse('https://i1.hdslb.com/bfs/face/signed.jpg?sign=x'), null);
        await session.download(Uri.parse('https://archive.biliimg.com/bfs/archive/x.jpg'), null);
        now = now.add(PictureSession.keepAlive);
        expect(session.warm(picture: cover), isNotNull);
        expect('${transport.sent.last.url}', face);
      });

      test('with nothing downloaded and no picture given (at launch), the host itself; a 404 still opens it', () async {
        transport.status = HttpStatus.notFound;
        final sent = session.warm();
        expect(sent, isNotNull);
        final head = transport.sent.single;
        expect(head.method, 'HEAD');
        expect('${head.url}', 'https://${PictureSession.host}/');
        expect(head.headers, BiliClient.mediaHeaders);
        expect(await sent, isTrue);
        expect(session.open, isTrue);
        expect(logged('picture warm failed'), isEmpty);
      });

      test('skipped for a picture on another host', () {
        expect(session.warm(picture: 'https://i0.hdslb.com/bfs/archive/a.jpg'), isNull);
        expect(session.warm(picture: 'https://archive.biliimg.com/bfs/archive/a.jpg'), isNull);
        expect(session.warm(picture: 'http://i1.hdslb.com/bfs/archive/a.jpg'), isNull);
        expect(transport.sent, isEmpty);
      });

      test('a failed warm or download leaves the connection closed, so the next refresh warms it', () async {
        transport.error = _AddressedError(Uri.parse(cover));
        expect(await session.warm(picture: cover), isFalse);
        expect(session.warming, isFalse);
        expect(session.open, isFalse);
        expect(await session.warm(picture: cover), isFalse);

        transport.error = null;
        await session.download(Uri.parse(cover), null);
        expect(session.open, isTrue);
        transport.error = _AddressedError(Uri.parse(cover));
        await expectLater(session.download(Uri.parse(cover), null), throwsA(isA<PictureDownloadException>()));
        expect(session.open, isFalse);
        expect(session.warm(picture: cover), isNotNull);
      });

      test('a failed warm warns once per reason, the reason without the address', () async {
        transport.error = _AddressedError(Uri.parse(cover));
        await session.warm(picture: cover);
        await session.warm(picture: cover);
        transport.error = TimeoutException('head');
        await session.warm(picture: cover);
        await session.warm(picture: cover);
        final warnings = logged('picture warm failed').toList();
        expect(
          [for (final warning in warnings) warning.f['reason']?.toJson()],
          ['_AddressedError', 'TimeoutException'],
        );
        expect(warnings.map((warning) => (warning.level, warning.cat)), everyElement((LogLevel.warn, LogCategory.api)));
        expect(warnings.map((warning) => warning.f.keys.toList()), everyElement(['reason']));
      });

      test('an Error in a warm is a bug, not a failed warm: it is thrown, not logged', () async {
        transport.error = StateError('bug');
        await expectLater(session.warm(picture: cover), throwsStateError);
        expect(session.warming, isFalse);
        expect(logged('picture warm failed'), isEmpty);
      });
    });
  });

  test('a picture that cannot be stored still shows, and the failure warns once with a reason', () async {
    final blocker = File('${folder.path}${Platform.pathSeparator}blocker')..writeAsStringSync('a file, not a folder');
    final cache = cacheOf(at: '${blocker.path}${Platform.pathSeparator}images');
    await cache.start();
    expect(logged('image cache not read'), hasLength(1));
    expect(await cache.bytes(_a), hasLength(100));
    expect(await cache.bytes(_b), hasLength(100));
    await cache.settle();
    final warning = logged('image not stored').single;
    expect(warning.level, LogLevel.warn);
    expect('${warning.f['error']?.toJson()}', isNotEmpty);
  });

  test('a store failure warns once per reason, and the next trim line counts the pictures not stored', () async {
    final cache = cacheOf(capBytes: 250);
    await cache.start();
    // A folder where each picture's file should be: the rename into place fails.
    Directory(cache.fileOf(_a).path).createSync();
    Directory(cache.fileOf(_b).path).createSync();
    expect(await cache.bytes(_a), hasLength(100));
    expect(await cache.bytes(_b), hasLength(100));
    await cache.settle();
    expect(logged('image not stored'), hasLength(1), reason: 'the same reason twice');

    // A file where the folder should be: the folder can't be made again.
    folder.deleteSync(recursive: true);
    File(folder.path).writeAsStringSync('a file, not a folder');
    expect(await cache.bytes(_c), hasLength(100));
    await cache.settle();
    final reasons = [for (final warning in logged('image not stored')) '${warning.f['error']?.toJson()}'];
    expect(reasons, hasLength(2), reason: 'another reason');
    expect(reasons.toSet(), hasLength(2));

    File(folder.path).deleteSync();
    folder.createSync();
    for (var i = 0; i < 3; i++) {
      await cache.bytes('$_c?n=$i');
      await cache.settle();
    }
    expect(logged('image cache trimmed').single.f['notStored']?.toJson(), 3);
  });

  test('a low-memory warning logs images cleared with what the memory cache still holds live', () async {
    final cache = cacheOf();
    await cache.bytes(_a);
    await cache.bytes(_b);
    await cache.settle();
    await cache.start();
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      SystemChannels.system.name,
      SystemChannels.system.codec.encodeMessage(<String, Object?>{'type': 'memoryPressure'}),
      (_) {},
    );
    final log = logged('images cleared').single;
    expect(log.f['live']?.toJson(), PaintingBinding.instance.imageCache.liveImageCount);
    expect(log.f['files']?.toJson(), 2);
  });
}

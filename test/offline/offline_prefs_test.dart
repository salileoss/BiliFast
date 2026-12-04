import 'dart:convert';
import 'dart:io';

import 'package:bili_core/devlog.dart';
import 'package:bilifast/offline/offline_models.dart';
import 'package:bilifast/offline/offline_prefs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory folder;
  late String path;
  late MemorySink sink;
  late Logger logger;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('offline_prefs');
    path = '${folder.path}${Platform.pathSeparator}offline_prefs.json';
    sink = MemorySink();
    logger = Logger(session: 'test')..add(sink);
  });

  tearDown(() => folder.deleteSync(recursive: true));

  test('收藏后自动缓存 starts off and Wi-Fi only on, with no file and in memory', () async {
    for (final prefs in [OfflinePrefs.memory(), await OfflinePrefs.load(path, logger: logger)]) {
      expect(prefs.autoCacheFavourites, isFalse);
      expect(prefs.autoCacheWifiOnly, isTrue);
    }
    expect(File(path).existsSync(), isFalse, reason: 'nothing is written until it changes');
  });

  test('a change is kept for the next launch and notifies', () async {
    final prefs = await OfflinePrefs.load(path, logger: logger);
    var notified = 0;
    prefs.addListener(() => notified++);
    await prefs.setAutoCacheFavourites(true);
    await prefs.setAutoCacheWifiOnly(false);
    await prefs.setAutoCacheWifiOnly(false);
    expect(notified, 2, reason: 'the same value again changes nothing');
    expect(jsonDecode(File(path).readAsStringSync()), {'autoCacheFavourites': true, 'autoCacheWifiOnly': false});

    final again = await OfflinePrefs.load(path, logger: logger);
    expect(again.autoCacheFavourites, isTrue);
    expect(again.autoCacheWifiOnly, isFalse);
  });

  test('a refused save puts the old value back, heard, and throws; the log names no path', () async {
    File('${folder.path}${Platform.pathSeparator}blocked').writeAsStringSync('a file where the folder should be');
    final blocked = [folder.path, 'blocked', 'offline_prefs.json'].join(Platform.pathSeparator);
    final prefs = await OfflinePrefs.load(blocked, logger: logger);
    final heard = <(bool, bool)>[];
    prefs.addListener(() => heard.add((prefs.autoCacheFavourites, prefs.autoCacheWifiOnly)));

    await expectLater(prefs.setAutoCacheFavourites(true), throwsA(isA<FileSystemException>()));
    expect(prefs.autoCacheFavourites, isFalse);
    await expectLater(prefs.setAutoCacheWifiOnly(false), throwsA(isA<FileSystemException>()));
    expect(prefs.autoCacheWifiOnly, isTrue);
    expect(heard, [(true, true), (false, true), (false, false), (false, true)]);

    final lines = [
      for (final event in sink.events)
        if (event.msg == 'offline prefs not saved') event,
    ];
    expect(lines, hasLength(2));
    for (final event in lines) {
      expect(event.f['error'], isA<LogString>().having((error) => error.value, 'value', matches(r'^os error \d+$')));
    }
    expect([for (final event in sink.events) '${event.toJson()}'].join(), isNot(contains('blocked')));
  });

  test('two changes made at once both land', () async {
    final prefs = await OfflinePrefs.load(path, logger: logger);
    final first = prefs.setAutoCacheFavourites(true);
    final second = prefs.setAutoCacheWifiOnly(false);
    await Future.wait([first, second]);
    expect(jsonDecode(File(path).readAsStringSync()), {'autoCacheFavourites': true, 'autoCacheWifiOnly': false});
  });

  test('a value of the wrong type falls back alone; an unreadable file is set aside', () async {
    File(path).writeAsStringSync(jsonEncode({'autoCacheFavourites': true, 'autoCacheWifiOnly': 'yes'}));
    final prefs = await OfflinePrefs.load(path, logger: logger);
    expect(prefs.autoCacheFavourites, isTrue);
    expect(prefs.autoCacheWifiOnly, isTrue);

    File(path).writeAsStringSync('{');
    expect((await OfflinePrefs.load(path, logger: logger)).autoCacheFavourites, isFalse);
    expect(File('$path.bad').existsSync(), isTrue);
  });

  test('a request keeps its 合集 place and 收藏夹 through JSON; older entries read without them', () {
    const request = OfflineRequest(
      bvid: 'BV1',
      aid: 1,
      cid: 11,
      title: 't',
      duration: 60,
      cover: '',
      ownerMid: 2,
      ownerName: 'u',
      collection: OfflineCollection(id: 5, title: 'c', index: 3),
      favFolder: OfflineFavFolder(id: 9, title: '默认收藏夹'),
    );
    final back = OfflineRequest.fromJson(jsonDecode(jsonEncode(request.toJson())))!;
    expect(back.collection, const OfflineCollection(id: 5, title: 'c', index: 3));
    expect(back.favFolder, const OfflineFavFolder(id: 9, title: '默认收藏夹'));

    final old = OfflineRequest.fromJson({
      'bvid': 'BV1',
      'aid': 1,
      'cid': 11,
      'title': 't',
      'collection': {'id': 5, 'title': 'c'},
    })!;
    expect(old.collection?.index, isNull);
    expect(old.favFolder, isNull);
  });
}

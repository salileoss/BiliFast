import 'dart:convert';
import 'dart:io';

import 'package:bili_core/api.dart' show SponsorCategory, VideoCodec;
import 'package:bili_core/devlog.dart';
import 'package:bilifast/player/bili_player.dart';
import 'package:bilifast/sponsor/sponsor_look.dart';
import 'package:bilifast/video/player_prefs.dart';
import 'package:bilifast/video/player_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory folder;
  late String path;
  late MemorySink logs;
  late Logger logger;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('player_prefs_test');
    path = '${folder.path}${Platform.pathSeparator}player_prefs.json';
    logs = MemorySink();
    logger = Logger(session: 'test')..add(logs);
  });

  tearDown(() => folder.deleteSync(recursive: true));

  test('without a file the defaults apply: 自动连播 on, 不循环, 适应, BTR on, stats off, danmaku on, 旋转动画 '
      '自绘', () async {
    final prefs = await PlayerPrefs.load(path, logger: logger);
    expect(prefs.autoplay, isTrue);
    expect(prefs.loop, LoopMode.off);
    expect(prefs.fit, FitMode.fit);
    expect(prefs.btr, isTrue);
    expect(prefs.node, NodeChoice.auto);
    expect(prefs.showStats, isFalse);
    expect(prefs.danmakuOn, isTrue);
    expect(prefs.coinAlsoLike, isTrue);
    expect(prefs.turnTakeover, isTrue);
    expect(prefs.quality, isNull);
    expect(prefs.codec, isNull);
    expect(File(path).existsSync(), isFalse, reason: 'nothing is written until something changes');
  });

  test('legacy overseas defaults and explicit regional choices survive an upgrade', () async {
    for (final (json, expected) in [
      ('{}', NodeChoice.overseas),
      ('{"node":"overseas"}', NodeChoice.overseas),
      ('{"node":"mainland"}', NodeChoice.mainland),
      ('{"node":"auto"}', NodeChoice.auto),
    ]) {
      File(path).writeAsStringSync(json);
      final prefs = await PlayerPrefs.load(path, logger: logger);
      expect(prefs.node, expected);
      prefs.showStats = true;
      await prefs.settle();
      expect((await PlayerPrefs.load(path, logger: logger)).node, expected);
    }
  });

  test('a new install keeps Auto when another preference is saved', () async {
    final prefs = await PlayerPrefs.load(path, logger: logger)
      ..showStats = true;
    await prefs.settle();
    expect((await PlayerPrefs.load(path, logger: logger)).node, NodeChoice.auto);
  });

  test('what is set comes back on the next launch', () async {
    final prefs = await PlayerPrefs.load(path, logger: logger);
    prefs
      ..autoplay = false
      ..loop = LoopMode.single
      ..fit = FitMode.ratio4x3
      ..btr = false
      ..showStats = true
      ..danmakuOn = false
      ..coinAlsoLike = false
      ..turnTakeover = false
      ..quality = 127
      ..codec = VideoCodec.av1;
    await prefs.settle();

    final again = await PlayerPrefs.load(path, logger: logger);
    expect(again.autoplay, isFalse);
    expect(again.loop, LoopMode.single);
    expect(again.fit, FitMode.ratio4x3);
    expect(again.btr, isFalse);
    expect(again.showStats, isTrue);
    expect(again.danmakuOn, isFalse);
    expect(again.coinAlsoLike, isFalse);
    expect(again.turnTakeover, isFalse);
    expect(again.quality, 127);
    expect(again.codec, VideoCodec.av1);
  });

  test('旋转动画 is written only as 系统; put back on 自绘 it leaves the file', () async {
    final prefs = await PlayerPrefs.load(path, logger: logger)
      ..turnTakeover = false;
    await prefs.settle();
    expect(jsonDecode(File(path).readAsStringSync()), containsPair('turnTakeover', false));
    prefs.turnTakeover = true;
    await prefs.settle();
    final cleared = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
    expect(cleared.keys.where((key) => key.startsWith('turn')), isEmpty);
    expect((await PlayerPrefs.load(path, logger: logger)).turnTakeover, isTrue);
  });

  group('旋转动画 from earlier builds', () {
    for (final (json, drawn, name) in [
      ('{"turnTakeover":false}', false, '(12) 系统'),
      ('{"turnTakeover":true}', true, '(12) 自绘'),
      ('{"turnMethod":"system"}', false, '(14) 系统'),
      ('{"turnMethod":"quietRequest","turnPicture":"fade","turnSpinStart":"afterPicture"}', true, '(14) 请求前关'),
      ('{"turnMethod":"counter","turnPicture":"none"}', true, '(13) 抵消'),
      ('{"turnMethod":"system","turnPicture":"none"}', false, '(14) 系统 with a picture'),
      ('{"turnPicture":"none"}', true, 'a (13) file without a method'),
    ]) {
      test('$json reads as ${drawn ? '自绘' : '系统'}: $name', () async {
        File(path).writeAsStringSync(json);
        final prefs = await PlayerPrefs.load(path, logger: logger);
        expect(prefs.turnTakeover, drawn);
        expect(logs.events.map((event) => event.msg), isNot(contains('player prefs value ignored')));
      });
    }

    test('the next write drops the method, picture and start, keeping 系统 as the bool', () async {
      File(path).writeAsStringSync('{"turnMethod":"system","turnPicture":"fade","turnSpinStart":"afterPicture"}');
      final prefs = await PlayerPrefs.load(path, logger: logger)
        ..autoplay = false;
      await prefs.settle();
      final written = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      expect(written.keys.where((key) => key.startsWith('turn')), ['turnTakeover']);
      expect(written['turnTakeover'], isFalse);
      expect((await PlayerPrefs.load(path, logger: logger)).turnTakeover, isFalse);
    });

    test('a drawn method leaves nothing behind on the next write', () async {
      File(path).writeAsStringSync('{"turnMethod":"quietRequest","turnPicture":"cut","turnSpinStart":"immediate"}');
      final prefs = await PlayerPrefs.load(path, logger: logger)
        ..autoplay = false;
      await prefs.settle();
      final written = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      expect(written.keys.where((key) => key.startsWith('turn')), isEmpty);
    });
  });

  test('a file that is not JSON is set aside and the defaults apply', () async {
    File(path).writeAsStringSync('{not json');
    final prefs = await PlayerPrefs.load(path, logger: logger);
    expect(prefs.loop, LoopMode.off);
    expect(File('$path.bad').existsSync(), isTrue);
    expect(logs.events.map((event) => event.msg), contains('player prefs unreadable, using defaults'));
    prefs.loop = LoopMode.list;
    await prefs.settle();
    expect((await PlayerPrefs.load(path, logger: logger)).loop, LoopMode.list);
  });

  test('a value of the wrong type or an unknown name falls back alone', () async {
    File(path).writeAsStringSync(
      '{"autoplay":"yes","loop":"forever","fit":"fill","quality":"high","codec":"hevc","turnTakeover":0,'
      '"turnMethod":"system"}',
    );
    final prefs = await PlayerPrefs.load(path, logger: logger);
    expect(prefs.autoplay, isTrue);
    expect(prefs.loop, LoopMode.off);
    expect(prefs.fit, FitMode.fill);
    expect(prefs.quality, isNull);
    expect(prefs.codec, VideoCodec.hevc);
    expect(prefs.turnTakeover, isFalse, reason: 'a bool of the wrong type falls back to the method');
    final ignored = logs.events.where((event) => event.msg == 'player prefs value ignored').toList();
    expect(ignored.map((event) => event.f['key']), const [
      LogString('autoplay'),
      LogString('loop'),
      LogString('turnTakeover'),
      LogString('quality'),
    ]);
    expect(ignored.every((event) => event.level == LogLevel.warn), isTrue);
    expect(ignored.map((event) => event.f.keys.toList()), everyElement(['key']), reason: 'never the value');
  });

  test('自动播放设置\'s choices, 大卡默认声音, 竖屏 and 小窗 come back on the next launch', () async {
    final prefs = await PlayerPrefs.load(path, logger: logger)
      ..cellularAutoplay = false
      ..detailAutoplay = false
      ..detailFullScreen = true
      ..homeAutoplay = AutoplayChoice.off
      ..listAutoplay = AutoplayChoice.wifiOnly
      ..bigCardSound = true
      ..verticalFullScreen = false
      ..autoPip = false;
    await prefs.settle();

    final again = await PlayerPrefs.load(path, logger: logger);
    expect(again.cellularAutoplay, isFalse);
    expect(again.detailAutoplay, isFalse);
    expect(again.detailFullScreen, isTrue);
    expect(again.homeAutoplay, AutoplayChoice.off);
    expect(again.listAutoplay, AutoplayChoice.wifiOnly);
    expect(again.bigCardSound, isTrue);
    expect(again.verticalFullScreen, isFalse);
    expect(again.autoPip, isFalse);
    expect(logs.events.map((event) => event.msg), isNot(contains('player prefs value ignored')));
  });

  test('a bad value for one of the new keys falls back alone, logged by its key only', () async {
    File(path).writeAsStringSync(
      '{"homeAutoplay":"never","listAutoplay":2,"verticalFullScreen":"no","autoPip":0,"cellularAutoplay":false,'
      '"bigCardSound":true}',
    );
    final prefs = await PlayerPrefs.load(path, logger: logger);
    expect(prefs.homeAutoplay, AutoplayChoice.always);
    expect(prefs.listAutoplay, AutoplayChoice.always);
    expect(prefs.verticalFullScreen, isTrue);
    expect(prefs.autoPip, isTrue);
    expect(prefs.cellularAutoplay, isFalse, reason: 'a good neighbour is kept');
    expect(prefs.bigCardSound, isTrue, reason: 'a good neighbour is kept');
    final ignored = logs.events.where((event) => event.msg == 'player prefs value ignored').toList();
    expect(ignored.map((event) => event.f['key']), const [
      LogString('homeAutoplay'),
      LogString('listAutoplay'),
      LogString('verticalFullScreen'),
      LogString('autoPip'),
    ]);
    expect(ignored.map((event) => event.f.keys.toList()), everyElement(['key']), reason: 'never the value');
  });

  test('a file from before 后台听视频 reads it and its 自动连播 on', () async {
    File(path).writeAsStringSync('{"autoplay":true,"loop":"off","fit":"fit","btr":true,"autoPip":false}');
    final prefs = await PlayerPrefs.load(path, logger: logger);
    expect(prefs.backgroundListen, isTrue);
    expect(prefs.backgroundNext, isTrue);
    expect(prefs.autoPip, isFalse);
    expect(logs.events.map((event) => event.msg), isNot(contains('player prefs value ignored')));
  });

  test('后台听视频 and its 自动连播 off come back on the next launch, and leave the file when turned on', () async {
    final prefs = await PlayerPrefs.load(path, logger: logger)
      ..backgroundListen = false
      ..backgroundNext = false;
    await prefs.settle();
    final written = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
    expect(written, allOf(containsPair('backgroundListen', false), containsPair('backgroundNext', false)));

    final again = await PlayerPrefs.load(path, logger: logger);
    expect(again.backgroundListen, isFalse);
    expect(again.backgroundNext, isFalse);
    again
      ..backgroundListen = true
      ..backgroundNext = true;
    await again.settle();
    final cleared = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
    expect(cleared.keys.where((key) => key.startsWith('background')), isEmpty);
    final third = await PlayerPrefs.load(path, logger: logger);
    expect(third.backgroundListen, isTrue);
    expect(third.backgroundNext, isTrue);
  });

  for (final (json, key, listen, next) in [
    ('{"backgroundListen":"off","backgroundNext":false}', 'backgroundListen', true, false),
    ('{"backgroundListen":false,"backgroundNext":0}', 'backgroundNext', false, true),
  ]) {
    test('$json: $key falls back alone, logged by its key only', () async {
      File(path).writeAsStringSync(json);
      final prefs = await PlayerPrefs.load(path, logger: logger);
      expect(prefs.backgroundListen, listen);
      expect(prefs.backgroundNext, next);
      final ignored = logs.events.where((event) => event.msg == 'player prefs value ignored').toList();
      expect(ignored.map((event) => event.f['key']), [LogString(key)]);
      expect(ignored.map((event) => event.f.keys.toList()), everyElement(['key']), reason: 'never the value');
    });
  }

  group('其它设置, 弹幕/字幕设置 and 清晰度设置', () {
    test('defaults without a file', () async {
      final prefs = await PlayerPrefs.load(path, logger: logger);
      expect(prefs.showViewers, isTrue);
      expect(prefs.rememberDanmaku, isFalse);
      expect(prefs.preferHdr, isTrue);
    });

    test('come back on the next launch, and leave the file at their defaults', () async {
      final prefs = await PlayerPrefs.load(path, logger: logger)
        ..showViewers = false
        ..rememberDanmaku = true
        ..preferHdr = false;
      await prefs.settle();
      final written = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      expect(
        written,
        allOf(
          containsPair('showViewers', false),
          containsPair('rememberDanmaku', true),
          containsPair('preferHdr', false),
        ),
      );

      final again = await PlayerPrefs.load(path, logger: logger);
      expect(again.showViewers, isFalse);
      expect(again.rememberDanmaku, isTrue);
      expect(again.preferHdr, isFalse);
      again
        ..showViewers = true
        ..rememberDanmaku = false
        ..preferHdr = true;
      await again.settle();
      final cleared = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      expect(cleared.keys, isNot(anyOf(contains('showViewers'), contains('rememberDanmaku'), contains('preferHdr'))));
    });

    for (final (saved, read) in [(125, 127), (126, 127), (127, 127), (120, 120), (80, 80)]) {
      test('a saved quality $saved reads as $read', () async {
        File(path).writeAsStringSync('{"quality":$saved}');
        final prefs = await PlayerPrefs.load(path, logger: logger);
        expect(prefs.quality, read);
      });
    }

    test('a value of the wrong type falls back alone, logged by its key only', () async {
      File(path).writeAsStringSync('{"showViewers":"no","preferHdr":false}');
      final prefs = await PlayerPrefs.load(path, logger: logger);
      expect(prefs.showViewers, isTrue);
      expect(prefs.preferHdr, isFalse);
      final ignored = logs.events.where((event) => event.msg == 'player prefs value ignored').toList();
      expect(ignored.map((event) => event.f['key']), [LogString('showViewers')]);
    });
  });

  group('Hi-Res 无损 and 章节进度条', () {
    test('off and on without a file', () async {
      final prefs = await PlayerPrefs.load(path, logger: logger);
      expect(prefs.hiRes, isFalse);
      expect(prefs.chapterBar, isTrue);
    });

    test('come back on the next launch, and leave the file at their defaults', () async {
      final prefs = await PlayerPrefs.load(path, logger: logger)
        ..hiRes = true
        ..chapterBar = false;
      await prefs.settle();
      final written = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      expect(written, allOf(containsPair('hiRes', true), containsPair('chapterBar', false)));

      final again = await PlayerPrefs.load(path, logger: logger);
      expect(again.hiRes, isTrue);
      expect(again.chapterBar, isFalse);
      again.hiRes = false;
      await again.settle();
      final once = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      expect(once.containsKey('hiRes'), isFalse);
      expect(once, containsPair('chapterBar', false));
      again.chapterBar = true;
      await again.settle();
      final cleared = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      expect(cleared.keys, isNot(anyOf(contains('hiRes'), contains('chapterBar'))));
      final third = await PlayerPrefs.load(path, logger: logger);
      expect(third.hiRes, isFalse);
      expect(third.chapterBar, isTrue);
    });

    for (final (json, key, hiRes, chapterBar) in [
      ('{"hiRes":"on","chapterBar":false}', 'hiRes', false, false),
      ('{"hiRes":true,"chapterBar":0}', 'chapterBar', true, true),
    ]) {
      test('$json: $key falls back alone, logged by its key only', () async {
        File(path).writeAsStringSync(json);
        final prefs = await PlayerPrefs.load(path, logger: logger);
        expect(prefs.hiRes, hiRes);
        expect(prefs.chapterBar, chapterBar);
        final ignored = logs.events.where((event) => event.msg == 'player prefs value ignored').toList();
        expect(ignored.map((event) => event.f['key']), [LogString(key)]);
        expect(ignored.map((event) => event.f.keys.toList()), everyElement(['key']), reason: 'never the value');
      });
    }
  });

  test('in memory nothing touches the disk', () async {
    final prefs = PlayerPrefs.memory(logger: logger)..autoplay = false;
    await prefs.settle();
    expect(prefs.autoplay, isFalse);
    expect(folder.listSync(), isEmpty);
  });

  group('空降助手', () {
    test('its switches and modes come back on the next launch; at their defaults they write no key', () async {
      final prefs = await PlayerPrefs.load(path, logger: logger)
        ..autoplay = false;
      await prefs.settle();
      final defaults = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      expect(defaults.keys.where((key) => key.startsWith('sponsor')), isEmpty);
      expect(prefs.sponsorOn, isFalse);
      expect(prefs.sponsorBar, isTrue);
      expect(prefs.sponsorReport, isTrue);
      for (final category in SponsorCategory.values) {
        expect(prefs.sponsorMode(category), category.defaultMode);
      }

      prefs
        ..sponsorOn = true
        ..sponsorBar = false
        ..sponsorReport = false
        ..setSponsorMode(SponsorCategory.intro, SkipMode.auto)
        ..setSponsorMode(SponsorCategory.jumpscare, SkipMode.off);
      await prefs.settle();
      final written = jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      expect(
        written,
        allOf(containsPair('sponsorOn', true), containsPair('sponsorBar', false), containsPair('sponsorReport', false)),
      );
      expect(written['sponsorModes'], {'intro': 'auto', 'jumpscare': 'off'}, reason: 'only the ones changed');

      final again = await PlayerPrefs.load(path, logger: logger);
      expect(again.sponsorOn, isTrue);
      expect(again.sponsorBar, isFalse);
      expect(again.sponsorReport, isFalse);
      expect(again.sponsorMode(SponsorCategory.intro), SkipMode.auto);
      expect(again.sponsorMode(SponsorCategory.jumpscare), SkipMode.off);
      expect(again.sponsorMode(SponsorCategory.sponsor), SkipMode.auto);
      expect(logs.events.map((event) => event.msg), isNot(contains('player prefs value ignored')));
    });

    test('a bad value is dropped alone, logged by its key, never its value', () async {
      File(path).writeAsStringSync(
        jsonEncode({
          'sponsorOn': 'yes',
          'sponsorBar': false,
          'sponsorModes': {'chapter': 'auto', 'intro': 'skip', 'jumpscare': 'manual', 'outro': 3, 'sponsor': 'off'},
        }),
      );
      final prefs = await PlayerPrefs.load(path, logger: logger);
      expect(prefs.sponsorOn, isFalse);
      expect(prefs.sponsorBar, isFalse, reason: 'a good neighbour is kept');
      expect(prefs.sponsorMode(SponsorCategory.sponsor), SkipMode.off, reason: 'a good mode is kept');
      expect(prefs.sponsorMode(SponsorCategory.intro), SkipMode.manual);
      expect(prefs.sponsorMode(SponsorCategory.jumpscare), SkipMode.auto, reason: '惊吓片段 has no manual mode');
      expect(prefs.sponsorMode(SponsorCategory.outro), SkipMode.manual);
      final ignored = logs.events.where((event) => event.msg == 'player prefs value ignored').toList();
      expect(ignored.map((event) => event.f['key']), const [LogString('sponsorOn'), LogString('sponsorModes')]);
      expect(ignored.map((event) => event.f.keys.toList()), everyElement(['key']), reason: 'never the value');
    });

    test('sponsorModes that is a list is ignored, its modes at their defaults', () async {
      File(path).writeAsStringSync('{"sponsorOn":true,"sponsorModes":["sponsor","off"]}');
      final prefs = await PlayerPrefs.load(path, logger: logger);
      expect(prefs.sponsorOn, isTrue);
      for (final category in SponsorCategory.values) {
        expect(prefs.sponsorMode(category), category.defaultMode);
      }
      final ignored = logs.events.where((event) => event.msg == 'player prefs value ignored').toList();
      expect(ignored.map((event) => event.f['key']), const [LogString('sponsorModes')]);
    });

    test('each of its settings, and none of the others, says it changed', () {
      final prefs = PlayerPrefs.memory(logger: logger);
      var changes = 0;
      prefs.sponsorChanges.addListener(() => changes += 1);
      prefs
        ..autoplay = false
        ..chapterBar = false;
      expect(changes, 0);
      prefs
        ..sponsorOn = true
        ..sponsorBar = false
        ..sponsorReport = false
        ..setSponsorMode(SponsorCategory.sponsor, SkipMode.manual);
      expect(changes, 4);
    });
  });
}

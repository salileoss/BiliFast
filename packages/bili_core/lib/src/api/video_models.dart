import 'json.dart';
import 'models.dart';

final class VideoOwner {
  const VideoOwner({required this.mid, required this.name, required this.face});

  factory VideoOwner.fromJson(Object? json) {
    final object = JsonObject.from(json);
    return VideoOwner(
      mid: object.integer('mid') ?? 0,
      name: object.string('name') ?? '',
      face: object.string('face') ?? '',
    );
  }

  static const empty = VideoOwner(mid: 0, name: '', face: '');

  final int mid;
  final String name;
  final String face;

  @override
  bool operator ==(Object other) => other is VideoOwner && other.mid == mid && other.name == name && other.face == face;

  @override
  int get hashCode => Object.hash(mid, name, face);
}

final class VideoStat {
  const VideoStat({
    required this.view,
    required this.danmaku,
    required this.reply,
    required this.favorite,
    required this.coin,
    required this.share,
    required this.like,
  });

  factory VideoStat.fromJson(Object? json) {
    final object = JsonObject.from(json);
    return VideoStat(
      view: object.count('view'),
      danmaku: object.count('danmaku'),
      reply: object.count('reply'),
      favorite: object.count('favorite', 'fav'),
      coin: object.count('coin'),
      share: object.count('share'),
      like: object.count('like'),
    );
  }

  static const zero = VideoStat(view: 0, danmaku: 0, reply: 0, favorite: 0, coin: 0, share: 0, like: 0);

  final int view;
  final int danmaku;
  final int reply;
  final int favorite;
  final int coin;
  final int share;
  final int like;

  @override
  bool operator ==(Object other) =>
      other is VideoStat &&
      other.view == view &&
      other.danmaku == danmaku &&
      other.reply == reply &&
      other.favorite == favorite &&
      other.coin == coin &&
      other.share == share &&
      other.like == like;

  @override
  int get hashCode => Object.hash(view, danmaku, reply, favorite, coin, share, like);
}

final class DescPart {
  const DescPart({required this.text, this.mentionMid});

  final String text;
  final int? mentionMid;

  @override
  bool operator ==(Object other) => other is DescPart && other.text == text && other.mentionMid == mentionMid;

  @override
  int get hashCode => Object.hash(text, mentionMid);

  @override
  String toString() => 'DescPart($text, mentionMid: $mentionMid)';
}

/// Null for an entry without text, which the description simply skips.
DescPart? _descEntry(Object? json) {
  final object = JsonObject.from(json);
  final text = object.string('raw_text');
  if (text == null) return null;
  final mid = object.integer('type') == 2 ? object.integer('biz_id') : null;
  return DescPart(text: text, mentionMid: mid);
}

final class SeasonEpisode {
  const SeasonEpisode({
    required this.aid,
    required this.bvid,
    required this.cid,
    required this.title,
    required this.cover,
    required this.duration,
    required this.pubdate,
    required this.views,
    required this.danmaku,
  });

  factory SeasonEpisode.fromJson(Object? json) {
    final object = JsonObject.from(json);
    final arc = object.nested('arc');
    final page = object.nested('page');
    final bvid = object.string('bvid') ?? arc?.string('bvid');
    if (bvid == null || bvid.isEmpty) throw const DecodeError('missing bvid');
    final cid = object.integer('cid') ?? page?.integer('cid');
    if (cid == null) throw const DecodeError('missing cid');
    final stat = arc?.nested('stat');
    return SeasonEpisode(
      aid: object.integer('aid') ?? arc?.integer('aid') ?? 0,
      bvid: bvid,
      cid: cid,
      title: object.string('title') ?? arc?.string('title') ?? '',
      cover: arc?.string('pic') ?? '',
      duration: arc?.integer('duration') ?? page?.integer('duration') ?? 0,
      pubdate: arc?.integer('pubdate') ?? 0,
      views: stat?.count('view') ?? 0,
      danmaku: stat?.count('danmaku') ?? 0,
    );
  }

  final int aid;
  final String bvid;
  final int cid;
  final String title;
  final String cover;
  final int duration;
  final int pubdate;
  final int views;
  final int danmaku;

  @override
  bool operator ==(Object other) =>
      other is SeasonEpisode &&
      other.aid == aid &&
      other.bvid == bvid &&
      other.cid == cid &&
      other.title == title &&
      other.cover == cover &&
      other.duration == duration &&
      other.pubdate == pubdate &&
      other.views == views &&
      other.danmaku == danmaku;

  @override
  int get hashCode => Object.hash(aid, bvid, cid, title, cover, duration, pubdate, views, danmaku);
}

final class SeasonSection {
  const SeasonSection({required this.id, required this.title, required this.episodes});

  factory SeasonSection.fromJson(Object? json) {
    final object = JsonObject.from(json);
    return SeasonSection(
      id: object.integer('id') ?? 0,
      title: object.string('title') ?? '',
      episodes: object.lossyList('episodes', SeasonEpisode.fromJson),
    );
  }

  final int id;
  final String title;
  final List<SeasonEpisode> episodes;

  @override
  bool operator ==(Object other) =>
      other is SeasonSection && other.id == id && other.title == title && listEquals(other.episodes, episodes);

  @override
  int get hashCode => Object.hash(id, title, Object.hashAll(episodes));
}

final class UgcSeason {
  const UgcSeason({required this.id, required this.title, required this.intro, required this.sections});

  factory UgcSeason.fromJson(Object? json) {
    final object = JsonObject.from(json);
    return UgcSeason(
      id: object.integer('id') ?? 0,
      title: object.string('title') ?? '',
      intro: object.string('intro') ?? '',
      sections: object.lossyList('sections', SeasonSection.fromJson),
    );
  }

  final int id;
  final String title;
  final String intro;
  final List<SeasonSection> sections;

  @override
  bool operator ==(Object other) =>
      other is UgcSeason &&
      other.id == id &&
      other.title == title &&
      other.intro == intro &&
      listEquals(other.sections, sections);

  @override
  int get hashCode => Object.hash(id, title, intro, Object.hashAll(sections));
}

final class StaffMember {
  const StaffMember({required this.mid, required this.title, required this.name, required this.face});

  factory StaffMember.fromJson(Object? json) {
    final object = JsonObject.from(json);
    return StaffMember(
      mid: object.integer('mid') ?? 0,
      title: object.string('title') ?? '',
      name: object.string('name') ?? '',
      face: object.string('face') ?? '',
    );
  }

  final int mid;
  final String title;
  final String name;
  final String face;

  @override
  bool operator ==(Object other) =>
      other is StaffMember && other.mid == mid && other.title == title && other.name == name && other.face == face;

  @override
  int get hashCode => Object.hash(mid, title, name, face);
}

final class VideoDetail {
  const VideoDetail({
    required this.bvid,
    required this.aid,
    required this.title,
    required this.cover,
    required this.pubdate,
    required this.duration,
    required this.desc,
    required this.descParts,
    required this.copyright,
    required this.owner,
    required this.stat,
    required this.pages,
    required this.season,
    required this.staff,
    required this.width,
    required this.height,
    required this.honor,
    required this.redirectURL,
    this.argueMessage,
  });

  factory VideoDetail.fromJson(Object? json) {
    final object = JsonObject.from(json);
    final bvid = object.required(object.string('bvid'), 'bvid');
    final desc = object.string('desc') ?? '';
    final parts = [for (final part in object.lenientList('desc_v2', _descEntry)) ?part];
    final dimension = object.nested('dimension');
    final rawWidth = dimension?.integer('width') ?? 0;
    final rawHeight = dimension?.integer('height') ?? 0;
    final rotated = dimension?.integer('rotate') == 1;
    final honors = object
        .nested('honor_reply')
        ?.lenientList('honor', (json) => JsonObject.from(json).string('desc') ?? '');
    final redirect = object.string('redirect_url');
    final argue = object.nested('argue_info')?.text('argue_msg');
    return VideoDetail(
      bvid: bvid,
      aid: object.integer('aid') ?? 0,
      title: object.string('title') ?? '',
      cover: object.string('pic') ?? '',
      pubdate: object.integer('pubdate') ?? 0,
      duration: object.integer('duration') ?? 0,
      desc: desc,
      descParts: parts.isEmpty && desc.isNotEmpty ? [DescPart(text: desc)] : parts,
      copyright: object.integer('copyright') ?? 0,
      owner: attempt(() => _optional(object.map['owner'], VideoOwner.fromJson)) ?? VideoOwner.empty,
      stat: attempt(() => _optional(object.map['stat'], VideoStat.fromJson)) ?? VideoStat.zero,
      pages: object.lossyList('pages', VideoPage.fromJson),
      season: attempt(() => _optional(object.map['ugc_season'], UgcSeason.fromJson)),
      staff: object.lenientList('staff', StaffMember.fromJson),
      width: rotated ? rawHeight : rawWidth,
      height: rotated ? rawWidth : rawHeight,
      honor: honors?.where((desc) => desc.isNotEmpty).firstOrNull,
      redirectURL: redirect == null || redirect.isEmpty ? null : redirect,
      argueMessage: argue == null || argue.trim().isEmpty ? null : argue,
    );
  }

  final String bvid;
  final int aid;
  final String title;
  final String cover;
  final int pubdate;
  final int duration;
  final String desc;
  final List<DescPart> descParts;
  final int copyright;
  final VideoOwner owner;
  final VideoStat stat;
  final List<VideoPage> pages;
  final UgcSeason? season;
  final List<StaffMember> staff;

  /// The shape as displayed: already swapped when the file is stored rotated (`dimension.rotate == 1`).
  final int width;
  final int height;
  final String? honor;

  /// Set for bangumi and other pages the ordinary video page cannot show.
  final String? redirectURL;

  /// The notice the site puts under the stats, such as 个人观点，仅供参考 (`argue_info.argue_msg`); null when none.
  final String? argueMessage;

  bool get isVertical => height > width;

  @override
  bool operator ==(Object other) =>
      other is VideoDetail &&
      other.bvid == bvid &&
      other.aid == aid &&
      other.title == title &&
      other.cover == cover &&
      other.pubdate == pubdate &&
      other.duration == duration &&
      other.desc == desc &&
      listEquals(other.descParts, descParts) &&
      other.copyright == copyright &&
      other.owner == owner &&
      other.stat == stat &&
      listEquals(other.pages, pages) &&
      other.season == season &&
      listEquals(other.staff, staff) &&
      other.width == width &&
      other.height == height &&
      other.honor == honor &&
      other.redirectURL == redirectURL &&
      other.argueMessage == argueMessage;

  @override
  int get hashCode => Object.hashAll([
    bvid, aid, title, cover, pubdate, duration, desc, Object.hashAll(descParts), copyright, owner, stat, //
    Object.hashAll(pages), season, Object.hashAll(staff), width, height, honor, redirectURL, argueMessage,
  ]);
}

T? _optional<T>(Object? json, T Function(Object? json) decode) => json == null ? null : decode(json);

final class Chapter {
  const Chapter({required this.from, required this.to, required this.title, this.image});

  final double from;
  final double to;
  final String title;

  /// The frame 章节's panel shows for it (273), null when the answer has none.
  final String? image;

  @override
  bool operator ==(Object other) =>
      other is Chapter && other.from == from && other.to == to && other.title == title && other.image == image;

  @override
  int get hashCode => Object.hash(from, to, title, image);

  @override
  String toString() => 'Chapter($from-$to, $title)';
}

/// Where a part's 人像防挡 mask lives (`dm_mask`): a `.webmask` file (WebMaskIndex) on Bilibili's CDN.
final class DanmakuMaskInfo {
  const DanmakuMaskInfo({
    required this.cid,
    required this.plat,
    required this.fps,
    required this.time,
    required this.url,
  });

  /// Null when [json] is no mask, a field has the wrong type, or its address isn't one [isMaskUrl] allows; a
  /// protocol-relative address (`//host/...`) is read as https. Absent numbers read as 0.
  static DanmakuMaskInfo? fromJson(Object? json) {
    if (json is! Map<String, Object?>) return null;
    final object = JsonObject(json);
    final raw = object.text('mask_url');
    if (raw == null) return null;
    final url = Uri.tryParse(raw.startsWith('//') ? 'https:$raw' : raw);
    if (url == null || !isMaskUrl(url)) return null;
    return attempt(
      () => DanmakuMaskInfo(
        cid: object.integer('cid') ?? 0,
        plat: object.integer('plat') ?? 0,
        fps: object.integer('fps') ?? 0,
        time: object.integer('time') ?? 0,
        url: url,
      ),
    );
  }

  /// The host of [json]'s `mask_url` when it is there but not one [isMaskUrl] accepts ('?' when it doesn't parse).
  static String? refusedHost(Object? json) {
    if (json is! Map<String, Object?>) return null;
    final raw = JsonObject(json).text('mask_url');
    if (raw == null) return null;
    final url = Uri.tryParse(raw.startsWith('//') ? 'https:$raw' : raw);
    if (url != null && isMaskUrl(url)) return null;
    return url == null || url.host.isEmpty ? '?' : url.host;
  }

  /// Any Akamai customer can name an edge `upos-*`, so the mirror part is required.
  static final _uposOnAkamai = RegExp(r'^upos-[a-z0-9]+-mirror[a-z0-9]+\.akamaized\.net$');

  /// https on the standard port to Bilibili's video CDN: bilivideo.com, bilivideo.cn and the upos mirrors on Akamai.
  static bool isMaskUrl(Uri url) {
    if (url.scheme != 'https' || url.userInfo.isNotEmpty || url.port != 443) return false;
    final host = url.host.toLowerCase();
    return host.endsWith('.bilivideo.com') || host.endsWith('.bilivideo.cn') || _uposOnAkamai.hasMatch(host);
  }

  final int cid;
  final int plat;
  final int fps;

  /// The mask's version; a new one is a new file.
  final int time;

  /// A signed address: never logged, kept on disk or put in a fixture.
  final Uri url;

  @override
  bool operator ==(Object other) =>
      other is DanmakuMaskInfo &&
      other.cid == cid &&
      other.plat == plat &&
      other.fps == fps &&
      other.time == time &&
      other.url == url;

  @override
  int get hashCode => Object.hash(cid, plat, fps, time, url);

  @override
  String toString() => 'DanmakuMaskInfo(cid: $cid, plat: $plat, fps: $fps, time: $time)';
}

final class PlayerInfo {
  const PlayerInfo({
    required this.lastPlayCid,
    this.lastPlayTimeMs = 0,
    required this.chapters,
    this.mask,
    this.refusedMaskHost,
  });

  factory PlayerInfo.fromJson(Object? json) {
    final object = JsonObject.from(json);
    final points = object.lossyList('view_points', (json) {
      final point = JsonObject.from(json);
      final image = point.text('imgUrl');
      return (
        type: point.integer('type') ?? 0,
        chapter: Chapter(
          from: point.number('from') ?? 0,
          to: point.number('to') ?? 0,
          title: point.string('content') ?? '',
          image: image == null || image.isEmpty ? null : image,
        ),
      );
    });
    return PlayerInfo(
      lastPlayCid: object.integer('last_play_cid') ?? 0,
      lastPlayTimeMs: object.integer('last_play_time') ?? 0,
      // type 1 is the uploader's highlight marks, not a chapter list.
      chapters: points.firstOrNull?.type == 2
          ? [
              for (final point in points)
                if (point.type == 2) point.chapter,
            ]
          : [],
      mask: DanmakuMaskInfo.fromJson(object.map['dm_mask']),
      refusedMaskHost: DanmakuMaskInfo.refusedHost(object.map['dm_mask']),
    );
  }

  final int lastPlayCid;

  /// Where the account last stopped in [lastPlayCid], in milliseconds; 0 when it never played the video.
  final int lastPlayTimeMs;
  final List<Chapter> chapters;

  /// 人像防挡's mask for this part, when Bilibili made one (`dm_mask`).
  final DanmakuMaskInfo? mask;

  /// The host of a `dm_mask` address [DanmakuMaskInfo.isMaskUrl] refused, so the phone log can tell a refused mask
  /// from none; the host alone, never the address.
  final String? refusedMaskHost;

  @override
  bool operator ==(Object other) =>
      other is PlayerInfo &&
      other.lastPlayCid == lastPlayCid &&
      other.lastPlayTimeMs == lastPlayTimeMs &&
      listEquals(other.chapters, chapters) &&
      other.mask == mask &&
      other.refusedMaskHost == refusedMaskHost;

  @override
  int get hashCode => Object.hash(lastPlayCid, lastPlayTimeMs, Object.hashAll(chapters), mask, refusedMaskHost);
}

final class VideoCard {
  const VideoCard({
    required this.aid,
    required this.bvid,
    required this.cid,
    required this.title,
    required this.cover,
    required this.duration,
    required this.ownerMid,
    required this.ownerName,
    required this.views,
    required this.danmaku,
    required this.likes,
    this.width = 0,
    this.height = 0,
    this.firstFrame,
    this.ownerFace = '',
    this.replies = 0,
    this.coins = 0,
    this.favourites = 0,
    this.shares = 0,
  });

  factory VideoCard.fromJson(Object? json) {
    final object = JsonObject.from(json);
    final bvid = object.string('bvid');
    if (bvid == null || bvid.isEmpty) throw const DecodeError('missing bvid');
    final owner = object.nested('owner');
    final stat = object.nested('stat');
    final dimension = object.nested('dimension');
    final rawWidth = asInt(dimension?.map['width']) ?? 0;
    final rawHeight = asInt(dimension?.map['height']) ?? 0;
    final rotated = asInt(dimension?.map['rotate']) == 1;
    final firstFrame = object.text('first_frame');
    return VideoCard(
      aid: object.integer('aid') ?? 0,
      bvid: bvid,
      cid: object.integer('cid') ?? 0,
      title: object.string('title') ?? '',
      cover: object.string('pic') ?? '',
      duration: object.integer('duration') ?? 0,
      ownerMid: owner?.integer('mid') ?? 0,
      ownerName: owner?.string('name') ?? '',
      views: stat?.count('view') ?? 0,
      danmaku: stat?.count('danmaku') ?? 0,
      likes: stat?.count('like') ?? 0,
      width: rotated ? rawHeight : rawWidth,
      height: rotated ? rawWidth : rawHeight,
      firstFrame: firstFrame == null || firstFrame.isEmpty ? null : firstFrame,
      ownerFace: owner?.text('face') ?? '',
      replies: stat?.count('reply') ?? 0,
      coins: stat?.count('coin') ?? 0,
      favourites: stat?.count('favorite', 'fav') ?? 0,
      shares: stat?.count('share') ?? 0,
    );
  }

  final int aid;
  final String bvid;
  final int cid;
  final String title;
  final String cover;
  final int duration;
  final int ownerMid;
  final String ownerName;
  final int views;
  final int danmaku;
  final int likes;

  /// As shown, `rotate` applied; 0 when the answer gave no `dimension`.
  final int width;
  final int height;

  /// `first_frame`, where the answer has it.
  final String? firstFrame;
  final String ownerFace;
  final int replies;
  final int coins;
  final int favourites;
  final int shares;

  @override
  bool operator ==(Object other) =>
      other is VideoCard &&
      other.aid == aid &&
      other.bvid == bvid &&
      other.cid == cid &&
      other.title == title &&
      other.cover == cover &&
      other.duration == duration &&
      other.ownerMid == ownerMid &&
      other.ownerName == ownerName &&
      other.views == views &&
      other.danmaku == danmaku &&
      other.likes == likes &&
      other.width == width &&
      other.height == height &&
      other.firstFrame == firstFrame &&
      other.ownerFace == ownerFace &&
      other.replies == replies &&
      other.coins == coins &&
      other.favourites == favourites &&
      other.shares == shares;

  @override
  int get hashCode => Object.hash(
    aid,
    bvid,
    cid,
    title,
    cover,
    duration,
    ownerMid,
    ownerName,
    views,
    danmaku,
    likes,
    width,
    height,
    firstFrame,
    ownerFace,
    replies,
    coins,
    favourites,
    shares,
  );
}

/// The seek preview's frames (`/x/player/videoshot`): sheets of [columns] × [rows] small frames, each [cellWidth] ×
/// [cellHeight], and the time each frame shows.
final class VideoShot {
  const VideoShot({
    required this.sheets,
    required this.columns,
    required this.rows,
    required this.times,
    this.cellWidth = 160,
    this.cellHeight = 90,
  });

  factory VideoShot.fromJson(Object? json) {
    final object = JsonObject.from(json);
    String secure(String url) => url.startsWith('//')
        ? 'https:$url'
        : url.startsWith('http://')
        ? 'https://${url.substring(7)}'
        : url;
    return VideoShot(
      sheets: [
        for (final url in object.lenientList('image', (json) => json is String ? json : null))
          if (url != null && url.isNotEmpty) secure(url),
      ],
      columns: object.integer('img_x_len') ?? 0,
      rows: object.integer('img_y_len') ?? 0,
      times: [for (final time in object.lenientList('index', asInt)) ?time],
      cellWidth: object.number('img_x_size') ?? 160,
      cellHeight: object.number('img_y_size') ?? 90,
    );
  }

  final List<String> sheets;
  final int columns;
  final int rows;

  /// Asked for with `index=1`. It opens with an extra 0, so frame k shows `times[k + 1]` (as PiliPlus reads it).
  final List<int> times;
  final double cellWidth;
  final double cellHeight;

  bool get usable => sheets.isNotEmpty && columns > 0 && rows > 0 && times.length > 1;

  /// The frame nearest before [seconds], or null when there are no frames.
  ({String sheet, int column, int row})? frameAt(double seconds) {
    if (!usable) return null;
    var shown = 0;
    for (var i = 1; i < times.length && times[i] <= seconds; i++) {
      shown = i;
    }
    final perSheet = columns * rows;
    final frame = (shown - 1).clamp(0, sheets.length * perSheet - 1);
    final at = frame % perSheet;
    return (sheet: sheets[frame ~/ perSheet], column: at % columns, row: at ~/ columns);
  }
}

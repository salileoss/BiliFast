import 'package:bili_core/api.dart' show PlaySource, VideoCard, VideoDetail, VideoView;
import 'package:flutter/widgets.dart';

import '../app/form_factor.dart';
import '../app/swipe_back_route.dart';
import '../app/zoom_back_route.dart';
import 'page_playback.dart';
import 'queue/play_queue.dart';
import 'video_page.dart';

/// What opens a video page (port of VideoRoute.swift). Without a [cid] the page plays the part Bilibili saw this
/// account watch last, or the first. Without a [start] it resumes per ResumePoint: only on the part it was saved on,
/// and not within 5 s of the end. [title] (from the card, link, 最近打开 or 历史记录) shows until the video's own
/// arrives; [cover] (from cards and 最近打开 rows) flies in from the card and covers the player until the video first
/// plays. [view] is the video a pasted link already resolved, so the page doesn't ask Bilibili for it again, and
/// [detail] the signed view that resolved it, when that one answered (its 合集 and counts). [zoomSource] (推荐 cards
/// only) is the card the swipe back, 〈 and system back fly the page into. [playback] is a closed page's, brought back
/// by the small window's restore button: the page takes it over instead of opening the video. An [offline] route plays
/// the 离线缓存 part [cid] from the phone, never asking Bilibili for it (`openOfflinePage`); without a [start] it
/// resumes where the library saw it stop. [source] names where the page was opened from (a 推荐 card's carries its
/// track data). [comment] opens the page on 评论 with that thread up (a reply notification's). [cidHint] is the part a
/// card names, which chooses nothing (a video in parts still opens the part it was left on): the open only asks for its
/// streams beside the view, and keeps them if that part is the one played.
@immutable
final class VideoRoute {
  const VideoRoute({
    required this.bvid,
    this.cid,
    this.cidHint,
    this.start,
    this.title,
    this.cover,
    this.view,
    this.detail,
    this.zoomSource,
    this.playback,
    this.offline = false,
    this.source = PlaySource.unknown,
    this.comment,
    this.relatedStory,
    this.queue,
  });

  final String bvid;
  final int? cid;
  final int? cidHint;
  final double? start;
  final String? title;
  final String? cover;
  final VideoView? view;
  final VideoDetail? detail;
  final ZoomSource? zoomSource;
  final PagePlayback? playback;
  final bool offline;

  /// Where the page was opened from, for the official watch reports.
  final PlaySource source;

  final CommentFocus? comment;

  /// A card tapped in the 竖屏 sheet's 相关视频 (270): the page opens straight into 竖屏, its feed that list from the
  /// card tapped, and is pushed over the page it came from (KaiC: stacked, as the official app does).
  final RelatedStory? relatedStory;

  /// The 收藏夹 or 稍后再看 the video was opened from (296, 304): the page plays on through it and shows its sheet.
  final PlayQueue? queue;

  /// The feed card's cover and the page's player box share it, so the cover flies into the player.
  static String coverTag(String bvid) => 'cover-$bvid';

  /// The settings of every route a video page is pushed in, which [isVideoPageRoute] reads.
  static const pageSettings = RouteSettings(name: '/video');

  String get heroTag => coverTag(bvid);
}

/// Whether [route] holds a video page, told by its settings: a route pushed this frame has built no page yet.
bool isVideoPageRoute(Route<dynamic> route) => route.settings.name == VideoRoute.pageSettings.name;

/// The related list a 竖屏 page opened from the sheet's 相关视频 swipes through (20 at most), and the card tapped.
@immutable
final class RelatedStory {
  const RelatedStory({required this.cards, required this.index});

  final List<VideoCard> cards;
  final int index;
}

/// A comment thread to open with the page: its root, and the reply in it to show.
@immutable
final class CommentFocus {
  const CommentFocus({required this.root, this.reply});

  final int root;
  final int? reply;
}

/// Every way of opening a video page from elsewhere (feed cards, pasted links, 最近打开, a space) comes through here.
/// The iPad's page slides in and swipes back as a plain page, from 推荐 too (21).
Future<void> openVideoPage(BuildContext context, VideoRoute route) {
  if (route.cover case final cover? when cover.isNotEmpty) VideoPage.precacheCover(context, cover);
  Widget page(BuildContext _) => VideoPage(route: route);
  final zoom = FormFactor.of(context).isPad ? null : route.zoomSource;
  return Navigator.of(context).push(switch (zoom) {
    final source? => ZoomBackPageRoute<void>(builder: page, source: source, settings: VideoRoute.pageSettings),
    null => SwipeBackPageRoute<void>(builder: page, settings: VideoRoute.pageSettings),
  });
}

/// A video opened on a video page (a related video, a link in 简介 or a comment, the uploader sheet's videos) takes
/// that page's place, so back goes to what the first page was opened from: video pages never stack (KaiC), except a
/// related video tapped in the 竖屏 sheet's 简介, which is pushed over the page ([openVideoPage]) as the official app
/// does. The page replaced leaves as a popped one does. [page] builds the new page; tests give theirs.
Future<void> replaceVideoPage(BuildContext context, VideoRoute route, {Widget Function(VideoRoute route)? page}) {
  if (route.cover case final cover? when cover.isNotEmpty) VideoPage.precacheCover(context, cover);
  final build = page ?? (route) => VideoPage(route: route);
  final next = SwipeBackPageRoute<void>(builder: (_) => build(route), settings: VideoRoute.pageSettings);
  final navigator = Navigator.of(context);
  // pushReplacement replaces whatever route is on top; with anything over the page it goes on top instead.
  if (ModalRoute.of(context)?.isCurrent ?? false) return navigator.pushReplacement(next);
  return navigator.push(next);
}

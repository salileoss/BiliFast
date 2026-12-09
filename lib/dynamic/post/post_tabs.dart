import 'dart:ui' show lerpDouble;

import 'package:bili_core/logic.dart' show CountFormat;
import 'package:flutter/widgets.dart';

import '../../shared/theme.dart';
import 'post_author.dart';

/// The post page's two lists.
enum PostTab { comments, reactions }

/// 评论 N and 赞和转发 N over the post's lists (132, 140, 306), under the bar once the post has scrolled away (134):
/// [chosen] pink, the other grey, and one underline that follows [pages] from one tab's words to the other's, sliding
/// and stretching as the pages turn.
class PostTabs extends StatelessWidget {
  const PostTabs({
    super.key,
    required this.comments,
    required this.reactions,
    required this.chosen,
    required this.onComments,
    required this.onReactions,
    this.pages,
  });

  final int comments;
  final int reactions;
  final PostTab chosen;
  final VoidCallback onComments;
  final VoidCallback onReactions;

  /// The pages under the tabs; without them, or before they lay out, the underline sits under [chosen].
  final PageController? pages;

  static String label(String name, int count) => count > 0 ? '$name ${CountFormat.short(count)}' : name;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: DynamicPostTheme.page,
    child: SizedBox(
      height: DynamicPostTheme.tabsHeight,
      child: Stack(
        children: [
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: DynamicPostTheme.tabHairline,
            child: ColoredBox(color: DynamicPostTheme.tabRule),
          ),
          Positioned.fill(
            child: CustomMultiChildLayout(
              delegate: _TabsLayout(pages, chosen),
              children: [
                LayoutId(
                  id: PostTab.comments,
                  child: _Tab(
                    key: const ValueKey('post-tab-comments'),
                    label: label('评论', comments),
                    chosen: chosen == PostTab.comments,
                    onTap: onComments,
                  ),
                ),
                LayoutId(
                  id: PostTab.reactions,
                  child: _Tab(
                    key: const ValueKey('post-tab-reactions'),
                    label: label('赞和转发', reactions),
                    chosen: chosen == PostTab.reactions,
                    onTap: onReactions,
                  ),
                ),
                LayoutId(
                  id: _underline,
                  child: ColoredBox(key: const ValueKey('post-tab-underline'), color: DynamicPostTheme.tabChosen),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

const _underline = #underline;

/// The tabs side by side from [DynamicPostTheme.tabFirst], and the underline between their words at the pages' turn.
class _TabsLayout extends MultiChildLayoutDelegate {
  _TabsLayout(this.pages, this.chosen) : super(relayout: pages);

  final PageController? pages;
  final PostTab chosen;

  /// 0 on 评论, 1 on 赞和转发, between while the pages turn.
  double get _turn {
    final pages = this.pages;
    final page = pages != null && pages.positions.length == 1 ? pages.page : null;
    return (page ?? chosen.index.toDouble()).clamp(0.0, 1.0);
  }

  @override
  void performLayout(Size size) {
    const half = DynamicPostTheme.tabSpacing / 2;
    final tall = BoxConstraints(minHeight: size.height, maxHeight: size.height);
    var left = DynamicPostTheme.tabFirst - half;
    final words = <({double left, double width})>[];
    for (final tab in PostTab.values) {
      final width = layoutChild(tab, tall).width;
      positionChild(tab, Offset(left, 0));
      words.add((left: left + half, width: width - 2 * half));
      left += width;
    }
    final turn = _turn;
    final from = words[PostTab.comments.index], to = words[PostTab.reactions.index];
    final width = lerpDouble(from.width, to.width, turn)!;
    layoutChild(_underline, BoxConstraints.tightFor(width: width, height: DynamicPostTheme.tabUnderline));
    positionChild(
      _underline,
      Offset(
        lerpDouble(from.left, to.left, turn)!,
        size.height - DynamicPostTheme.tabHairline - DynamicPostTheme.tabUnderline,
      ),
    );
  }

  @override
  bool shouldRelayout(_TabsLayout oldDelegate) => oldDelegate.pages != pages || oldDelegate.chosen != chosen;
}

class _Tab extends StatelessWidget {
  const _Tab({super.key, required this.label, required this.chosen, required this.onTap});

  final String label;
  final bool chosen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const half = DynamicPostTheme.tabSpacing / 2;
    final style = postStyle(DynamicPostTheme.tabText, chosen ? DynamicPostTheme.tabChosen : DynamicPostTheme.tabInk);
    return Semantics(
      button: true,
      selected: chosen,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: half),
          child: Center(widthFactor: 1, child: Text(label, maxLines: 1, softWrap: false, style: style)),
        ),
      ),
    );
  }
}

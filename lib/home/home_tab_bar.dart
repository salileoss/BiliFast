import 'dart:io';

import 'package:flutter/widgets.dart';

import '../app/form_factor.dart';
import '../shared/theme.dart';
import '../skin/skin.dart';
import 'tab_bar_icons.dart';

/// The bottom bar's five places (01, 02).
enum HomeTab {
  home('首页', 0),
  follow('关注', 1),
  post('发布'),
  messages('消息', 3),
  mine('我的', 4);

  const HomeTab(this.label, [this.skinIcon]);

  final String label;

  /// Which of a 装扮's five icons (main, channel, dynamic, shop, myself) is this place's. The official app drops the
  /// middle one (dynamic) when it has fewer places, so 关注 takes channel and 消息 shop.
  final int? skinIcon;
}

/// The iPad's four places (ipad/01, 02), in the 装扮's own order: 动态 is the phone's 关注 place, and 分区 has no place
/// of its own yet.
enum PadTab {
  home(HomeTab.home, '首页', 0, 'home', 20),
  partition(null, '分区', 1, 'partition', 21),
  moments(HomeTab.follow, '动态', 2, 'moments', 21),
  mine(HomeTab.mine, '我的', 4, 'mine', 21);

  const PadTab(this.place, this.label, this.skinIcon, this._art, this.iconWidth);

  final HomeTab? place;
  final String label;
  final int skinIcon;
  final String _art;

  /// The icon's ink width on 01; its height follows the picture.
  final double iconWidth;

  /// The APK's tab bar icon; 首页 and 我的 change face when selected.
  String art({required bool selected}) {
    final selectedArt = selected && (this == home || this == mine);
    return 'assets/images/home/pad_tab_$_art${selectedArt ? '_selected' : ''}.png';
  }

  /// The key the phone's bar gives the same place, so a place is found the same way on both.
  String get key => place?.name ?? name;
}

/// One place on the bar as drawn: its key, label, 装扮 icon, stock icon and red count.
typedef _Place = ({
  String key,
  String label,
  int? skinIcon,
  bool post,
  bool selected,
  Widget Function(bool selected) icon,
  VoidCallback onTap,
  int count,
});

/// What differs between the phone's bar and the iPad's.
typedef _Shape = ({
  double height,
  double iconCentre,
  double labelTop,
  double labelText,
  double? slot,
  double? artWidth,
  double hairline,
  Color label,
  Color selected,
});

/// The bottom bar under 首页 and 我的 (01, 02): 首页, 关注, the pink +, 消息 and 我的 over the home indicator, [selected]
/// pink; on the iPad 首页, 分区, 动态 and 我的, centred (ipad/01, 02). A [skin] that [dresses] it draws its picture,
/// icons and label colours instead (109, 110), once its still pictures have decoded; until then, or for good when
/// one won't, the bar stays stock. [glass] puts the stock row in a floating capsule instead, where the system's own
/// tab bar isn't drawn.
class HomeTabBar extends StatelessWidget {
  const HomeTabBar({
    super.key,
    required this.selected,
    required this.onTap,
    this.onPartition,
    this.skin,
    this.glass = false,
    this.messageBadge = 0,
    this.followBadge = 0,
  });

  final HomeTab selected;
  final ValueChanged<HomeTab> onTap;

  /// The iPad's 分区.
  final VoidCallback? onPartition;

  /// The equipped 装扮; null, or one [dresses] refuses, leaves it stock.
  final Skin? skin;

  /// 液态玻璃底栏 (`GlassBar.shows`) where `GlassBarSurface` is its plain capsule (off iOS, and while Flutter blurs
  /// over the bar): the stock row inside that capsule, its places sharing the capsule's width and the selected one
  /// on a pill; no fill, no hairline and no 装扮. Each place takes taps over the capsule's whole height.
  final bool glass;

  /// 消息's red count (211); none at 0. The iPad's bar has no 消息.
  final int messageBadge;

  /// 关注's red count (238), drawn as [messageBadge]; none at 0.
  final int followBadge;

  /// Whether [skin] dresses the bar: its picture, both label colours and all five icons each way. Without any of
  /// them the bar stays stock.
  static bool dresses(Skin? skin) => skin != null && skin.themesBar;

  /// The bar's height over the home indicator, the hairline included.
  static double heightOf(BuildContext context) =>
      FormFactor.of(context).isPad ? PadHomeTheme.barHeight : HomeTabBarTheme.height;

  static _BarShape get _phone => (
    height: HomeTabBarTheme.height,
    iconCentre: HomeTabBarTheme.iconCentre,
    labelTop: HomeTabBarTheme.labelTop,
    labelText: HomeTabBarTheme.labelText,
    slot: null,
    artWidth: null,
    hairline: HomeTabBarTheme.hairlineWidth,
    label: HomeTabBarTheme.label,
    selected: HomeTabBarTheme.selected,
  );

  static _BarShape get _pad => (
    height: PadHomeTheme.barHeight,
    iconCentre: PadHomeTheme.barIconCentre,
    labelTop: PadHomeTheme.barLabelTop,
    labelText: PadHomeTheme.barLabelText,
    slot: PadHomeTheme.barSlot,
    artWidth: PadHomeTheme.barArtWidth,
    hairline: PadHomeTheme.hairline,
    label: PadHomeTheme.barLabelInk,
    selected: PadHomeTheme.pink,
  );

  List<_Place> _places(bool pad) => pad
      ? [
          for (final tab in PadTab.values)
            (
              key: 'home-tab-${tab.key}',
              label: tab.label,
              skinIcon: tab.skinIcon,
              post: false,
              selected: tab.place == selected,
              icon: (selected) => PadTabIcon(tab, selected: selected),
              onTap: () => tab.place == null ? onPartition?.call() : onTap(tab.place!),
              count: 0,
            ),
        ]
      : [
          for (final tab in HomeTab.values)
            (
              key: 'home-tab-${tab.name}',
              label: tab.label,
              skinIcon: tab.skinIcon,
              post: tab == HomeTab.post,
              selected: tab == selected,
              icon: (selected) => HomeTabIcon(tab, selected: selected),
              onTap: () => onTap(tab),
              count: switch (tab) {
                HomeTab.messages => messageBadge,
                HomeTab.follow => followBadge,
                _ => 0,
              },
            ),
        ];

  /// The still pictures a dressed bar draws. Animated icons wait on their own decode, over a still fallback.
  static List<File> _stills(Skin skin, List<_Place> places) => [
    skin.tailBg!,
    for (final icon in [
      for (final place in places)
        if (place.skinIcon case final index?) ...[skin.tailIcons[index], skin.tailIconsSelected[index]],
      if (places.any((place) => place.post)) ?skin.pubButton,
    ])
      if (!icon.animated) icon.file,
  ];

  @override
  Widget build(BuildContext context) {
    final pad = FormFactor.of(context).isPad;
    final places = _places(pad);
    final shape = pad ? _pad : _phone;
    if (glass) return _glass(context, places, shape);
    final skin = dresses(this.skin) ? this.skin : null;
    return SkinDecodeGate(
      pictures: skin == null ? const [] : _stills(skin, places),
      builder: (context, decoded) =>
          skin != null && decoded ? _dressed(context, skin, places, shape) : _stock(context, places, shape),
    );
  }

  /// The phone's places share the width; the iPad's keep their own width, centred.
  static Widget _slots(_Shape shape, List<Widget> children) {
    final slot = shape.slot;
    if (slot == null) return Row(children: [for (final child in children) Expanded(child: child)]);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [for (final child in children) SizedBox(width: slot, child: child)],
    );
  }

  Widget _row(BuildContext context, Skin? skin, List<_Place> places, _Shape shape) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
    child: SizedBox(
      height: shape.height,
      child: _slots(shape, [for (final place in places) _Slot(place: place, shape: shape, skin: skin)]),
    ),
  );

  static BoxDecoration _stockFill(_Shape shape) => BoxDecoration(
    color: HomeTabBarTheme.bar,
    border: Border(
      top: BorderSide(color: HomeTabBarTheme.hairline, width: shape.hairline),
    ),
  );

  Widget _stock(BuildContext context, List<_Place> places, _Shape shape) =>
      DecoratedBox(decoration: _stockFill(shape), child: _row(context, null, places, shape));

  /// The capsule's own box: [GlassBarTheme.side] from the screen's sides, [GlassBarTheme.bottom] above its bottom.
  /// The clip draws nothing away: it only keeps taps past the capsule's round ends for the page.
  Widget _glass(BuildContext context, List<_Place> places, _Shape shape) => Padding(
    padding: EdgeInsets.only(
      left: GlassBarTheme.side,
      right: GlassBarTheme.side,
      bottom: GlassBarTheme.bottom(MediaQuery.paddingOf(context).bottom),
    ),
    child: ClipPath(
      clipper: const ShapeBorderClipper(shape: StadiumBorder()),
      clipBehavior: Clip.none,
      child: SizedBox(
        height: GlassBarTheme.height,
        child: _slots(shape, [for (final place in places) _Slot(place: place, shape: shape, glass: true)]),
      ),
    ),
  );

  /// The picture's own shape sets how far it rises over the row; one too flat to reach the row's top is cropped at
  /// the sides to cover it. Above the row the bar takes taps only over the icons' tops: the rest of a rising picture
  /// leaves them to the page under it. The iPad draws it at [_Shape.artWidth], centred over the stock bar: the
  /// picture is made for a phone's width, and at the iPad's whole width it rose over a third of the screen.
  Widget _dressed(BuildContext context, Skin skin, List<_Place> places, _Shape shape) {
    final bottom = MediaQuery.paddingOf(context).bottom;
    final artWidth = shape.artWidth;
    final art = ConstrainedBox(
      key: const ValueKey('home-tab-art'),
      constraints: BoxConstraints(minHeight: shape.height + bottom),
      child: SkinDecodeGate.image(skin.tailBg!, alignment: Alignment.bottomCenter),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          height: HomeTabBarTheme.skinIconOverhang,
          child: _slots(shape, [
            for (final place in places)
              place.skinIcon == null
                  ? const SizedBox.shrink()
                  : Center(
                      child: GestureDetector(
                        key: ValueKey('${place.key}-rise'),
                        behavior: HitTestBehavior.opaque,
                        excludeFromSemantics: true,
                        onTap: place.onTap,
                        child: const SizedBox(
                          width: HomeTabBarTheme.skinIconWidth,
                          height: HomeTabBarTheme.skinIconOverhang,
                        ),
                      ),
                    ),
          ]),
        ),
        Stack(
          clipBehavior: Clip.none,
          children: [
            if (artWidth != null) Positioned.fill(child: DecoratedBox(decoration: _stockFill(shape))),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: artWidth == null
                  ? art
                  : Align(
                      alignment: Alignment.bottomCenter,
                      child: SizedBox(width: artWidth, child: art),
                    ),
            ),
            _row(context, skin, places, shape),
          ],
        ),
      ],
    );
  }
}

/// A glyph over its label, or the + alone, centred in the bar. Dressed, the 装扮's picture rises over the bar's top.
/// In the [glass] capsule the same row sits [GlassBarTheme.rowTop] under its top, over the selected place's pill.
class _Slot extends StatelessWidget {
  const _Slot({required this.place, required this.shape, this.skin, this.glass = false});

  final _Place place;
  final _Shape shape;
  final Skin? skin;
  final bool glass;

  @override
  Widget build(BuildContext context) {
    final row = _row();
    return Semantics(
      button: true,
      selected: place.selected,
      label: place.label,
      value: place.count > 0 ? TabCount.label(place.count) : null,
      child: GestureDetector(
        key: ValueKey(place.key),
        behavior: HitTestBehavior.opaque,
        onTap: place.onTap,
        child: ExcludeSemantics(
          child: glass
              ? Stack(
                  children: [
                    if (place.selected && !place.post)
                      Positioned.fill(
                        child: Padding(
                          padding: const EdgeInsets.all(GlassBarTheme.pillInset),
                          child: DecoratedBox(
                            key: const ValueKey('home-tab-pill'),
                            decoration: ShapeDecoration(color: GlassBarTheme.pill, shape: const StadiumBorder()),
                          ),
                        ),
                      ),
                    Positioned(top: GlassBarTheme.rowTop, left: 0, right: 0, height: shape.height, child: row),
                  ],
                )
              : row,
        ),
      ),
    );
  }

  Widget _row() {
    final post = place.post;
    final selected = place.selected;
    final centre = post ? HomeTabBarTheme.postCentre : shape.iconCentre;
    final skin = this.skin;
    final pub = skin?.pubButton;
    final labelColour = skin == null
        ? (selected ? shape.selected : shape.label)
        : (selected ? skin.tailColorSelected! : skin.tailColor!);
    return Stack(
      clipBehavior: skin == null ? Clip.hardEdge : Clip.none,
      children: [
        if (skin == null || (post && pub == null))
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: centre * 2,
            child: Center(child: place.icon(selected)),
          )
        else if (pub != null && post)
          _box(
            centre: HomeTabBarTheme.skinPostCentre,
            width: HomeTabBarTheme.skinPostSize,
            height: HomeTabBarTheme.skinPostSize,
            child: SkinPicture(pub),
          )
        else if (place.skinIcon case final index?)
          _box(
            centre: HomeTabBarTheme.skinIconCentre,
            width: HomeTabBarTheme.skinIconWidth,
            height: HomeTabBarTheme.skinIconHeight,
            child: SkinTabIcon(
              icon: skin.tailIcons[index],
              selectedIcon: skin.tailIconsSelected[index],
              selected: selected,
              loop: skin.equip.colors.tailIconCycle,
              rise: skin.equip.colors.tailIconAnimated,
            ),
          ),
        if (!post)
          Positioned(
            top: shape.labelTop,
            left: 0,
            right: 0,
            child: Text(
              place.label,
              textAlign: TextAlign.center,
              maxLines: 1,
              style: TextStyle(fontSize: shape.labelText, color: labelColour),
            ),
          ),
        if (place.count > 0)
          Positioned(
            top: skin == null ? MessageTabTheme.countStockTop : MessageTabTheme.countDressedTop,
            left: 0,
            right: 0,
            child: Center(
              child: Transform.translate(
                offset: const Offset(MessageTabTheme.countRight, 0),
                child: FractionalTranslation(
                  translation: const Offset(0, -0.5),
                  child: TabCount(place.count, key: ValueKey('${place.key}-count')),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// A dressed picture's box, centred on the slot's column [centre] pt under the bar's top.
  Widget _box({required double centre, required double width, required double height, required Widget child}) =>
      Positioned(
        key: ValueKey('${place.key}-skin'),
        top: centre - height / 2,
        left: 0,
        right: 0,
        height: height,
        child: Center(
          child: SizedBox(width: width, height: height, child: child),
        ),
      );
}

/// A red count as 211 draws it on a place of the bar: white numbers on a red stadium in a white ring, 99+ past 99;
/// nothing at 0. 消息's entries and sessions draw it too.
class TabCount extends StatelessWidget {
  const TabCount(this.count, {super.key});

  final int count;

  static String label(int count) => count > 99 ? '99+' : '$count';

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();
    return DecoratedBox(
      decoration: ShapeDecoration(color: MessageTabTheme.countRim, shape: const StadiumBorder()),
      child: Padding(
        padding: const EdgeInsets.all(MessageTabTheme.countRing),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: MessageTabTheme.count,
            minHeight: MessageTabTheme.count,
            maxHeight: MessageTabTheme.count,
          ),
          child: DecoratedBox(
            decoration: ShapeDecoration(color: MessageTabTheme.countFill, shape: const StadiumBorder()),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: MessageTabTheme.countPadX),
              child: Center(
                widthFactor: 1,
                child: Text(
                  label(count),
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    fontFamily: BiliFonts.family,
                    fontFamilyFallback: BiliFonts.fallback,
                    fontSize: MessageTabTheme.countText,
                    fontWeight: MessageTabTheme.countWeight,
                    height: MessageTabTheme.count / MessageTabTheme.countText,
                    leadingDistribution: TextLeadingDistribution.even,
                    color: MessageTabTheme.countInk,
                    letterSpacing: 0,
                    decoration: TextDecoration.none,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

typedef _BarShape = ({
  double height,
  double iconCentre,
  double labelTop,
  double labelText,
  double? slot,
  double? artWidth,
  double hairline,
  Color label,
  Color selected,
});

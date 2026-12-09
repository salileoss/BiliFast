/// 空降助手's segment categories that mark a stretch or a point of a video, by the key the server uses. Whole-video
/// labels (`exclusive_access`, the `aigc_*` group) are left out: the client drops them.
enum SponsorCategory {
  sponsor('sponsor'),
  selfpromo('selfpromo'),
  interaction('interaction'),
  intro('intro'),
  outro('outro'),
  preview('preview'),
  padding('padding'),
  musicOfftopic('music_offtopic'),
  filler('filler'),
  jumpscare('jumpscare'),
  poiHighlight('poi_highlight');

  const SponsorCategory(this.key);

  final String key;

  static SponsorCategory? byKey(String key) {
    for (final category in values) {
      if (category.key == key) return category;
    }
    return null;
  }
}

/// What a segment asks of the player: skip it, mute it, or (a point) offer to jump there.
enum SponsorAction {
  skip('skip'),
  mute('mute'),
  poi('poi');

  const SponsorAction(this.key);

  final String key;

  static SponsorAction? byKey(String key) {
    for (final action in values) {
      if (action.key == key) return action;
    }
    return null;
  }
}

/// One community-marked segment of a video's part, in seconds. A [SponsorAction.poi] is a point: [end] equals
/// [start].
final class SkipSegment {
  const SkipSegment({
    required this.uuid,
    required this.cid,
    required this.category,
    required this.action,
    required this.start,
    required this.end,
  });

  /// The server's id for the segment, which the view report names.
  final String uuid;
  final int cid;
  final SponsorCategory category;
  final SponsorAction action;
  final double start;
  final double end;

  @override
  bool operator ==(Object other) =>
      other is SkipSegment &&
      other.uuid == uuid &&
      other.cid == cid &&
      other.category == category &&
      other.action == action &&
      other.start == start &&
      other.end == end;

  @override
  int get hashCode => Object.hash(uuid, cid, category, action, start, end);

  @override
  String toString() => 'SkipSegment(${category.key} ${action.key} $start-$end)';
}

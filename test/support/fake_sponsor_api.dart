import 'dart:async';

import 'package:bili_core/api.dart';

/// Answers each lookup from [byPart] (keyed `bvid/cid`) and records every call; [failing] throws instead.
class FakeSponsorApi implements SponsorApi {
  FakeSponsorApi({Map<String, List<SkipSegment>>? byPart}) : byPart = byPart ?? {};

  final Map<String, List<SkipSegment>> byPart;
  final lookups = <String>[];
  final reported = <String>[];
  bool failing = false;

  @override
  Future<List<SkipSegment>> segments(String bvid, int cid) async {
    lookups.add('$bvid/$cid');
    if (failing) throw StateError('no node answered');
    return byPart['$bvid/$cid'] ?? const [];
  }

  @override
  Future<void> reportViewed(String uuid) async => reported.add(uuid);
}

/// Holds each lookup open in [gates] (keyed `bvid/cid`) until the test completes it.
class GatedSponsorApi extends FakeSponsorApi {
  final gates = <String, Completer<List<SkipSegment>>>{};

  @override
  Future<List<SkipSegment>> segments(String bvid, int cid) {
    lookups.add('$bvid/$cid');
    return (gates['$bvid/$cid'] = Completer()).future;
  }
}

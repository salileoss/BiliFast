import 'dart:async';

import 'package:bili_core/api.dart';
import 'package:bilifast/live/fake_live_api.dart';
import 'package:bilifast/live/following/live_following_model.dart';
import 'package:bilifast/shared/paging/paged_list.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../home/live/live_support.dart';

void main() {
  test('a pull during the first load joins it, and its answer sets the count', () async {
    final api = FakeLiveApi(followingPages: [LiveCardPage(page: 1, cards: liveCards(3, from: 70), total: 3)]);
    final hold = api.holds['following'] = Completer<void>();
    final model = LiveFollowingModel(api: api);
    addTearDown(model.dispose);

    model.start();
    await pumpEventQueue();
    expect(model.list.phase, PagedPhase.loadingFirst);
    final pull = model.refresh();
    hold.complete();
    await pull;
    await pumpEventQueue();

    expect(api.calls, ['following page=1']);
    expect(model.list.phase, PagedPhase.ended);
    expect(model.answered, isTrue);
    expect(model.total, 3);
  });
}

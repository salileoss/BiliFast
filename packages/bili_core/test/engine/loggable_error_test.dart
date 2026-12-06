import 'dart:async';

import 'package:bili_core/src/engine/cancel.dart';
import 'package:bili_core/src/engine/playback_engine.dart';
import 'package:bili_core/src/engine/transport.dart';
import 'package:test/test.dart';

void main() {
  test('the engine\'s own errors log in full', () {
    expect(loggableError(const RipperError.badResponse(403)), '${const RipperError.badResponse(403)}');
    expect(loggableError(const PlaybackError(PlaybackErrorKind.noSource, 'read')), contains('read'));
    expect(loggableError(const CancelledException()), '${const CancelledException()}');
    expect(loggableError(TimeoutException('slow')), contains('slow'));
  });

  test('anything else by its type alone: a transport\'s text can carry the signed URL', () {
    final error = Exception('https://upos.invalid/v.m4s?upsig=secret');
    expect(loggableError(error), '${error.runtimeType}');
    expect(loggableError(error), isNot(contains('upsig')));
  });
}

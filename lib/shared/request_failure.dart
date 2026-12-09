import 'dart:async' show TimeoutException;
import 'dart:io' show IOException;

import 'package:bili_core/api.dart';

import '../playback/playback_controller.dart' show PlaybackFailure;

/// The words for a failed request: the BiliError's or PlaybackFailure's message (a 番剧 link), a network message
/// when the connection failed or timed out, otherwise [fallback].
String requestFailureMessage(Object error, {String fallback = '加载失败，请稍后重试'}) {
  if (error is BiliError) return error.userMessage;
  if (error is PlaybackFailure) return error.userMessage;
  // package:http's ClientException, which this file does not import, from both transports.
  if (error is IOException || error is TimeoutException || '$error'.startsWith('ClientException')) {
    return '网络连接失败，请检查网络后重试';
  }
  return fallback;
}

/// A failure's log fields: its type, and Bilibili's code or the HTTP status. Never `'$error'`, as a transport
/// error's text can carry the request's URL and with it the app token.
Map<String, Object> failureLogFields(Object error) => {
  'error': '${error.runtimeType}',
  if (error case BiliAPIError(:final code)) 'code': code,
  if (error case BiliHTTPError(:final status)) 'status': status,
};

import 'dart:io' as io;

import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// "Connection reset by peer" on the first request after a pause: the server
/// closed an idle connection, and the same request sent again goes through.
void main() {
  Never refusedConnection(RequestOptions o) =>
      throw DioException.connectionError(requestOptions: o, reason: 'reset');
  Never droppedSocket(RequestOptions o) =>
      throw const io.SocketException('Connection reset by peer');
  Never droppedBody(RequestOptions o) =>
      throw const io.HttpException('Connection closed while receiving data');

  /// How many requests go out when the first [failures] get no response.
  Future<int> sent(
    Never Function(RequestOptions options) fail, {
    String method = 'GET',
    int failures = 1,
    RetryConfig config =
        const RetryConfig(baseDelayMs: 1, retryOnConnectionError: true),
    Map<String, dynamic>? extra,
    CacheConfig? cacheConfig,
  }) async {
    final adapter = ScriptedAdapter(
        (options, i) => i < failures ? fail(options) : jsonResponse({}, 200));
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: adapter,
      retryConfig: config,
      cacheConfig: cacheConfig,
    );
    await client.dio
        .request<dynamic>('/x', options: Options(method: method, extra: extra))
        .then<void>((_) {}, onError: (Object _) {});
    return adapter.callCount;
  }

  for (final (name, fail) in [
    ('a connection that fails', refusedConnection),
    ('a socket reset', droppedSocket),
    ('a body cut short', droppedBody),
  ]) {
    test('$name is retried on GET and HEAD, when asked', () async {
      expect(await sent(fail), 2);
      expect(await sent(fail, method: 'HEAD'), 2);
      expect(await sent(fail, config: const RetryConfig(baseDelayMs: 1)), 1,
          reason: 'off by default');
    });

    test('$name is never repeated for a write', () async {
      for (final method in ['POST', 'PUT', 'PATCH', 'DELETE']) {
        expect(await sent(fail, method: method), 1, reason: method);
        expect(
            await sent(fail, method: method, extra: {forceRetryKey: true}), 1,
            reason: '$method, forced');
      }
    });
  }

  test('a timeout, a refused certificate and a TLS failure are not', () async {
    expect(
        await sent((o) => throw DioException.receiveTimeout(
            timeout: const Duration(seconds: 1), requestOptions: o)),
        1);
    expect(
        await sent((o) => throw DioException(
            // dio 5.4 has the type and not the constructor.
            type: DioExceptionType.badCertificate,
            requestOptions: o)),
        1);
    expect(await sent((_) => throw const io.HandshakeException('refused')), 1);
  });

  test('the usual limits still hold', () async {
    const config = RetryConfig(
        maxAttempts: 2, baseDelayMs: 1, retryOnConnectionError: true);

    expect(await sent(refusedConnection, failures: 9, config: config), 3);
    expect(await sent(refusedConnection, extra: {noRetryKey: true}), 1);
    expect(
        await sent(refusedConnection,
            config: config.copyWith(retryableMethods: {'POST'})),
        1);
    expect(
        await sent(refusedConnection,
            failures: 99, config: config, cacheConfig: CacheConfig()),
        3,
        reason: 'the deduplicated path goes through the chain twice');
  });

  test('the option is part of the value', () {
    const on = RetryConfig(retryOnConnectionError: true);
    expect(on, isNot(const RetryConfig()));
    expect(on.hashCode, isNot(const RetryConfig().hashCode));
    expect(on.copyWith(maxAttempts: 9).retryOnConnectionError, isTrue);
    expect(on.toString(), contains('retryOnConnectionError: true'));
  });
}

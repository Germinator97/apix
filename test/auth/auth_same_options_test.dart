import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// The mark of a replay lives on `RequestOptions.extra`, which outlives a call.
///
/// An app that sent the same options again — a "Retry" button — after a token
/// refresh got the bare `401` the next time the token expired: the mark left by
/// the first replay said a refresh had already been tried.
void main() {
  ({ApiClient client, ScriptedAdapter adapter, int Function() refreshes}) wire(
    int Function(RequestOptions options, int refreshes) status, {
    RetryConfig? retryConfig,
    CacheConfig? cacheConfig,
    DeduplicationConfig? deduplicationConfig,
  }) {
    var refreshes = 0;
    final adapter = ScriptedAdapter(
        (options, i) => jsonResponse({}, status(options, refreshes)));
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: adapter,
      retryConfig: retryConfig,
      cacheConfig: cacheConfig,
      deduplicationConfig: deduplicationConfig,
      authConfig: AuthConfig(
        tokenProvider: StubTokenProvider(accessToken: 'token-0'),
        onRefresh: (provider) async {
          refreshes++;
          await provider.saveTokens('token-$refreshes', 'ref');
          return true;
        },
      ),
    );
    return (client: client, adapter: adapter, refreshes: () => refreshes);
  }

  RequestOptions request() =>
      RequestOptions(baseUrl: 'https://api.test', path: '/x');

  test('sending the same options again gets a refresh again', () async {
    var valid = 'Bearer token-1';
    final w = wire(
        (options, _) => options.headers['Authorization'] == valid ? 200 : 401);
    final options = request();

    await w.client.dio.fetch<dynamic>(options);
    expect(w.refreshes(), 1);

    valid = 'Bearer token-2';
    final again = await w.client.dio.fetch<dynamic>(options);

    expect(again.statusCode, 200);
    expect(w.refreshes(), 2);
  });

  test('and after a replay that was refused', () async {
    final w = wire((_, refreshes) => refreshes < 2 ? 401 : 200);
    final options = request();

    await expectLater(
        w.client.dio.fetch<dynamic>(options), throwsA(isA<DioException>()));
    expect(w.refreshes(), 1);

    final again = await w.client.dio.fetch<dynamic>(options);

    expect(again.statusCode, 200);
    expect(w.refreshes(), 2);
  });

  test('and its retries again', () async {
    final w = wire(
      (_, refreshes) => refreshes == 0 ? 401 : 503,
      retryConfig:
          const RetryConfig(maxAttempts: 2, baseDelayMs: 1, maxDelayMs: 1),
    );
    final options = request();

    await expectLater(
        w.client.dio.fetch<dynamic>(options), throwsA(isA<DioException>()));
    expect(w.adapter.callCount, 4, reason: 'the 401, the replay, 2 retries');

    await expectLater(
        w.client.dio.fetch<dynamic>(options), throwsA(isA<DioException>()));
    expect(w.adapter.callCount, 7, reason: 'one more send, 2 more retries');
  });

  // The mark is what stops a loop, so removing it must not come too early.
  for (final (name, cache, dedup) in [
    ('alone', null, null),
    ('with a cache', CacheConfig(), null),
    (
      'with a cache that does not deduplicate',
      CacheConfig(strategy: CacheStrategy.httpCacheAware),
      null
    ),
    ('with deduplication', null, const DeduplicationConfig()),
  ]) {
    test('a replay refused in turn does not refresh twice, $name', () async {
      final w = wire(
        // Ends the loop there would be, so that it fails instead of hanging.
        (_, refreshes) => refreshes > 5 ? 200 : 401,
        cacheConfig: cache,
        deduplicationConfig: dedup,
      );

      await expectLater(
          w.client.get<dynamic>('/x'), throwsA(isA<UnauthorizedException>()));

      expect(w.refreshes(), 1);
      expect(w.adapter.callCount, 2, reason: 'the first send, the replay');
    });
  }
}

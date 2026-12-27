import 'package:apix/apix.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// The retry count lives on `RequestOptions.extra`, which outlives a call.
void main() {
  ({ApiClient client, ScriptedAdapter adapter}) wire(
    int Function(int call) status, {
    CacheConfig? cacheConfig,
    MetricsConfig? metricsConfig,
  }) {
    final adapter =
        ScriptedAdapter((options, i) => jsonResponse({}, status(i)));
    return (
      client: ApiClientFactory.create(
        baseUrl: 'https://api.test',
        retryConfig:
            const RetryConfig(maxAttempts: 2, baseDelayMs: 1, maxDelayMs: 1),
        cacheConfig: cacheConfig,
        metricsConfig: metricsConfig,
        httpClientAdapter: adapter,
      ),
      adapter: adapter,
    );
  }

  test('sending the same options again is retried again', () async {
    final w = wire((_) => 503);
    final options = RequestOptions(baseUrl: 'https://api.test', path: '/x');

    await expectLater(
        w.client.dio.fetch<dynamic>(options), throwsA(isA<DioException>()));
    expect(w.adapter.callCount, 3);

    await expectLater(
        w.client.dio.fetch<dynamic>(options), throwsA(isA<DioException>()));
    expect(w.adapter.callCount, 6);
  });

  test('one call still stops at maxAttempts, cache or not', () async {
    for (final cache in [null, CacheConfig()]) {
      final w = wire((_) => 503, cacheConfig: cache);
      await expectLater(
          w.client.get<dynamic>('/x'), throwsA(isA<ServerException>()));
      expect(w.adapter.callCount, 3, reason: 'cache: $cache');
    }
  });

  test('a retried call is still measured once', () async {
    final seen = <RequestMetrics>[];
    final w = wire((i) => i == 0 ? 503 : 200,
        metricsConfig: MetricsConfig(onMetrics: seen.add));

    await w.client.get<dynamic>('/x');

    expect(w.adapter.callCount, 2);
    expect(seen, hasLength(1));
  });
}

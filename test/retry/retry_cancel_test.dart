import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

void main() {
  // `testWidgets` for what it checks on its own: it runs in simulated time and
  // fails when a timer outlives the test.
  for (final cacheConfig in [null, CacheConfig()]) {
    final path = cacheConfig == null ? 'direct' : 'deduplicated';

    testWidgets('cancelling during the backoff ends it at once ($path)',
        (tester) async {
      final token = CancelToken();
      final adapter = ScriptedAdapter((options, i) => jsonResponse({}, 503));
      final client = ApiClientFactory.create(
        baseUrl: 'https://api.test',
        httpClientAdapter: adapter,
        connectTimeout: Duration.zero,
        receiveTimeout: Duration.zero,
        sendTimeout: Duration.zero,
        cacheConfig: cacheConfig,
        retryConfig: const RetryConfig(baseDelayMs: 30000, jitter: 0),
      );

      Object? error;
      client
          .get<dynamic>('/x', cancelToken: token)
          .then<void>((_) {}, onError: (Object e) => error = e)
          .ignore();
      await tester.pump(const Duration(seconds: 1));
      expect(adapter.callCount, 1);
      expect(error, isNull, reason: 'waiting to retry');

      token.cancel();
      await tester.pump(const Duration(milliseconds: 1));

      expect(error, isA<CancelledException>());
      expect(adapter.callCount, 1);
    });
  }

  testWidgets('without a cancellation the wait is the whole backoff',
      (tester) async {
    final adapter =
        ScriptedAdapter((options, i) => jsonResponse({}, i == 0 ? 503 : 200));
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: adapter,
      connectTimeout: Duration.zero,
      receiveTimeout: Duration.zero,
      sendTimeout: Duration.zero,
      retryConfig: const RetryConfig(baseDelayMs: 30000, jitter: 0),
    );

    int? status;
    client
        .get<dynamic>('/x', cancelToken: CancelToken())
        .then<void>((r) => status = r.statusCode)
        .ignore();
    await tester.pump(const Duration(seconds: 29));
    expect(adapter.callCount, 1);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 1));

    expect(status, 200);
    expect(adapter.callCount, 2);
  });
}

import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

void main() {
  test('invalidate removes an entry past its TTL too', () async {
    final store = InMemoryCacheStorage();
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      cacheConfig:
          CacheConfig(strategy: CacheStrategy.networkFirst, storage: store),
      httpClientAdapter: ScriptedAdapter((options, i) =>
          throw DioException.connectionError(
              requestOptions: options, reason: 'offline')),
    );
    for (final path in ['x', 'xy']) {
      await store.set(
        'GET:https://api.test/$path',
        CacheEntry(
          data: '{"v":"old"}',
          statusCode: 200,
          createdAt: DateTime.utc(2020),
          expiresAt: DateTime.utc(2020),
        ),
      );
    }
    final cache = client.cacheInterceptor!;

    expect(await cache.invalidate('GET:https://api.test/x'), isTrue);
    expect(await cache.invalidate('GET:https://api.test/x'), isFalse);

    // It is what the offline fallback serves: left there, it came back.
    await expectLater(client.get<dynamic>('/x'), throwsA(isA<ApiException>()));
    expect((await client.get<dynamic>('/xy')).isStale, isTrue,
        reason: 'the exact key, nothing else');
  });
}

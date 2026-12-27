import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

void main() {
  Future<({InMemoryCacheStorage storage, Response<dynamic> second})> getTwice(
      CacheStrategy strategy, Map<String, List<String>> headers,
      {bool enableDeduplication = true}) async {
    final storage = InMemoryCacheStorage();
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      cacheConfig: CacheConfig(
          strategy: strategy,
          storage: storage,
          enableDeduplication: enableDeduplication),
      httpClientAdapter: ScriptedAdapter(
          (options, i) => jsonResponse({'call': i}, 200, headers: headers)),
    );
    await client.get<dynamic>('/x');
    return (storage: storage, second: await client.get<dynamic>('/x'));
  }

  for (final strategy in [
    CacheStrategy.networkFirst,
    CacheStrategy.cacheFirst,
    CacheStrategy.httpCacheAware,
  ]) {
    for (final enableDeduplication in [true, false]) {
      test(
          '${strategy.name} does not store a no-store response '
          '(deduplication: $enableDeduplication)', () async {
        final r = await getTwice(
          strategy,
          {
            'cache-control': ['private, no-store'],
          },
          enableDeduplication: enableDeduplication,
        );

        expect(await r.storage.keys(), isEmpty);
        expect(bodyOf(r.second), {'call': 1});
      });
    }

    test('${strategy.name} stores the rest, without its cookies', () async {
      final r = await getTwice(strategy, {
        'cache-control': ['max-age=60'],
        'set-cookie': ['session=synthetic-session', 'theme=dark'],
        'x-kept': ['yes'],
      });

      final entry = (await r.storage.get((await r.storage.keys()).single))!;
      expect(entry.headers!.keys, isNot(contains('set-cookie')));
      expect('${entry.headers}', isNot(contains('synthetic-session')));
      expect(entry.headers!['x-kept'], 'yes');
    });
  }

  for (final enableDeduplication in [true, false]) {
    test(
        'an entry stored before the server said no-store is dropped '
        '(deduplication: $enableDeduplication)', () async {
      final storage = InMemoryCacheStorage();
      final client = ApiClientFactory.create(
        baseUrl: 'https://api.test',
        cacheConfig: CacheConfig(
            strategy: CacheStrategy.cacheFirst,
            storage: storage,
            enableDeduplication: enableDeduplication),
        httpClientAdapter:
            ScriptedAdapter((options, i) => jsonResponse({'call': i}, 200,
                headers: {
                  'cache-control': ['no-store'],
                })),
      );
      await storage.set(
        'GET:https://api.test/x',
        CacheEntry(
          data: '{"call":"old"}',
          statusCode: 200,
          createdAt: DateTime.utc(2020),
          expiresAt: DateTime.utc(2020),
        ),
      );

      // Stale-while-revalidate: the old body is served this once.
      expect(bodyOf(await client.get<dynamic>('/x')), {'call': 'old'});
      await pumpEventQueue();

      expect(await storage.keys(), isEmpty);
      expect(bodyOf(await client.get<dynamic>('/x')), {'call': 1});
    });
  }

  test('a no-store error leaves the entry for the fallback', () async {
    final storage = InMemoryCacheStorage();
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      cacheConfig: CacheConfig(storage: storage),
      httpClientAdapter: ScriptedAdapter((options, i) => i == 0
          ? jsonResponse({'call': i}, 200)
          : jsonResponse({}, 503,
              headers: {
                'cache-control': ['no-store'],
              })),
    );
    await client.get<dynamic>('/x');

    expect(bodyOf(await client.get<dynamic>('/x')), {'call': 0});
  });

  test('the cookies still reach the caller of the network response', () async {
    final r = await getTwice(CacheStrategy.networkFirst, {
      'set-cookie': ['session=synthetic-session'],
    });
    expect(r.second.headers['set-cookie'], ['session=synthetic-session']);
  });
}

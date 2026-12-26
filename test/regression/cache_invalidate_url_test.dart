import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

void main() {
  for (final (baseUrl, path) in [
    ('https://api.test', '/users'),
    ('https://api.test/', '/users'),
    ('https://api.test/v1/', '/users'),
    ('https://api.test/v1/', 'users'),
    ('https://api.test/v1', '/users?page=1'),
  ]) {
    test('invalidateUrl($path) finds what get($path) stored on $baseUrl',
        () async {
      final client = ApiClientFactory.create(
        baseUrl: baseUrl,
        cacheConfig: CacheConfig(strategy: CacheStrategy.cacheFirst),
        httpClientAdapter:
            ScriptedAdapter((options, i) => jsonResponse({}, 200)),
      );
      await client.get<dynamic>(path);
      await client.get<dynamic>('/users-archived');

      expect(await client.cacheInterceptor!.invalidateUrl(path), isTrue);
      expect(await client.cacheInterceptor!.getCacheKeys(), hasLength(1),
          reason: 'the sibling stays');
      expect(await client.cacheInterceptor!.invalidateUrl(path), isFalse);
    });
  }

  test('a query in the URL picks one page and leaves the others', () async {
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test/',
      cacheConfig: CacheConfig(strategy: CacheStrategy.cacheFirst),
      httpClientAdapter: ScriptedAdapter((options, i) => jsonResponse({}, 200)),
    );
    await client.get<dynamic>('/users?page=1');
    await client.get<dynamic>('/users?page=2');

    final cache = client.cacheInterceptor!;
    expect(await cache.invalidateUrl('/users?page=1'), isTrue);
    expect(await cache.getCacheKeys(), [contains('page=2')]);
  });
}

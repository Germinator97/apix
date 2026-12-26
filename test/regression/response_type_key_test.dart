import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

/// One address asked for as JSON and as bytes: two answers, not one.
void main() {
  ({ApiClient client, ScriptedAdapter adapter}) wire(CacheStrategy strategy) {
    final adapter =
        ScriptedAdapter((options, i) => jsonResponse({'id': 1}, 200));
    return (
      client: ApiClientFactory.create(
        baseUrl: 'https://api.test',
        cacheConfig: CacheConfig(strategy: strategy),
        httpClientAdapter: adapter,
      ),
      adapter: adapter,
    );
  }

  Future<Object?> asBytes(ApiClient client) async =>
      (await client.get<dynamic>('/x',
              options: Options(responseType: ResponseType.bytes)))
          .data;

  test('sent together, each gets its own type', () async {
    final w = wire(CacheStrategy.networkFirst);

    final both = await Future.wait(
        [w.client.get<dynamic>('/x').then((r) => r.data), asBytes(w.client)]);

    expect(both.first, {'id': 1});
    expect(both.last, isA<Uint8List>());
  });

  test('stored, each is served its own type', () async {
    final w = wire(CacheStrategy.cacheFirst);

    for (var i = 0; i < 2; i++) {
      expect((await w.client.get<dynamic>('/x')).data, {'id': 1});
      expect(await asBytes(w.client), isA<Uint8List>());
    }
    expect(w.adapter.callCount, 2, reason: 'the second round is cached');
  });

  test('an entry stored by an earlier version is still found', () async {
    final w = wire(CacheStrategy.cacheFirst);
    await w.client.get<dynamic>('/x');

    expect(await w.client.cacheInterceptor!.getCacheKeys(),
        ['GET:https://api.test/x']);
  });
}

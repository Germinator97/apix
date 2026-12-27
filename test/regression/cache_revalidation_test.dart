import 'dart:async';
import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

/// The background half of `cacheFirst`, which nothing awaits.
void main() {
  /// A client whose store holds one expired entry for `/x`.
  Future<
      ({
        ApiClient client,
        _GatedAdapter adapter,
        InMemoryCacheStorage store
      })> withStaleEntry({CacheConfig Function(CacheConfig base)? tune}) async {
    final store = InMemoryCacheStorage();
    final adapter = _GatedAdapter();
    var config =
        CacheConfig(strategy: CacheStrategy.cacheFirst, storage: store);
    if (tune != null) config = tune(config);
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: adapter,
      cacheConfig: config,
    );
    await store.set(
      'GET:https://api.test/x',
      CacheEntry(
        data: '{"v":"old"}',
        statusCode: 200,
        createdAt: DateTime.utc(2020),
        expiresAt: DateTime.utc(2020),
      ),
    );
    return (client: client, adapter: adapter, store: store);
  }

  Future<String?> stored(InMemoryCacheStorage store) async =>
      (await store.get('GET:https://api.test/x'))?.data;

  test('several stale reads start one revalidation, then another later',
      () async {
    final w = await withStaleEntry();

    final reads = await Future.wait(
        [for (var i = 0; i < 5; i++) w.client.get<dynamic>('/x')]);
    await pumpEventQueue();

    expect(reads.every((r) => r.isStale), isTrue);
    expect(w.adapter.calls, 1);

    // It failed: the entry is still stale, and the next read must try again.
    w.adapter.release(500);
    await pumpEventQueue();
    await w.client.get<dynamic>('/x');
    await pumpEventQueue();
    expect(w.adapter.calls, 2);

    w.adapter.release(200);
    await pumpEventQueue();
    expect(await stored(w.store), '{"v":"new"}');
  });

  test('two keys are revalidated independently', () async {
    final w = await withStaleEntry();
    await w.store.set('GET:https://api.test/y',
        (await w.store.get('GET:https://api.test/x'))!);

    await w.client.get<dynamic>('/x');
    await w.client.get<dynamic>('/y');
    await pumpEventQueue();

    expect(w.adapter.calls, 2);
  });

  for (final (name, invalidate)
      in <(String, Future<Object?> Function(CacheInterceptor cache))>[
    ('clearCache', (c) => c.clearCache()),
    ('invalidate', (c) => c.invalidate('GET:https://api.test/x')),
    ('invalidateUrl', (c) => c.invalidateUrl('/x')),
    ('invalidatePath', (c) => c.invalidatePath('/x')),
    ('invalidateByPrefix', (c) => c.invalidateByPrefix('GET:')),
    ('invalidateWhere', (c) => c.invalidateWhere((_) => true)),
  ]) {
    test('$name is not undone by a revalidation in flight', () async {
      final w = await withStaleEntry();
      await w.client.get<dynamic>('/x');
      await pumpEventQueue();
      expect(w.adapter.calls, 1);

      await invalidate(w.client.cacheInterceptor!);
      w.adapter.release(200);
      await pumpEventQueue();

      expect(await w.store.keys(), isEmpty);
    });
  }

  test('a store that refuses the result is reported', () async {
    final failures = <CacheFailure>[];
    final w = await withStaleEntry(
      tune: (base) => base.copyWith(
        storage: FailingCacheStorage(delegate: base.storage),
        onCacheError: failures.add,
      ),
    );

    await w.client.get<dynamic>('/x');
    await pumpEventQueue();
    w.adapter.release(200);
    await pumpEventQueue();

    expect(failures.single.operation, CacheOperation.write);
  });
}

/// Answers each request only when told to.
class _GatedAdapter implements HttpClientAdapter {
  final _waiting = <Completer<int>>[];
  int calls = 0;

  /// Answers the oldest pending request with [status].
  void release(int status) => _waiting.removeAt(0).complete(status);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    final gate = Completer<int>();
    _waiting.add(gate);
    return jsonResponse({'v': 'new'}, await gate.future);
  }

  @override
  void close({bool force = false}) {}
}

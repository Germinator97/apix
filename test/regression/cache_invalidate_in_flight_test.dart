import 'dart:async';
import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

/// A request on its way back when the cache is cleared.
///
/// Its answer was written once it arrived, so a sign-out that cleared the cache
/// found the account it had just closed in it a moment later — on disk, with
/// `FileCacheStorage`. Only the background revalidation of `cacheFirst` was
/// already protected.
void main() {
  const key = 'GET:https://api.test/x';

  ({ApiClient client, _GatedAdapter adapter, CacheStorage store}) wire(
    CacheConfig config, {
    RetryConfig? retryConfig,
    void Function(RetryAttempt attempt)? onRetry,
  }) {
    final adapter = _GatedAdapter();
    return (
      client: ApiClientFactory.create(
        baseUrl: 'https://api.test',
        httpClientAdapter: adapter,
        cacheConfig: config,
        retryConfig: retryConfig,
        onRetry: onRetry,
      ),
      adapter: adapter,
      store: config.storage,
    );
  }

  /// Every path that writes what the network answered.
  final paths = <String, CacheConfig Function()>{
    'networkFirst, deduplicated': CacheConfig.new,
    'networkFirst, not deduplicated': () =>
        CacheConfig(enableDeduplication: false),
    'cacheFirst, on a miss': () =>
        CacheConfig(strategy: CacheStrategy.cacheFirst),
    'httpCacheAware': () => CacheConfig(strategy: CacheStrategy.httpCacheAware),
  };

  final invalidations =
      <String, Future<Object?> Function(CacheInterceptor cache)>{
    'clearCache': (c) => c.clearCache(),
    'invalidate': (c) => c.invalidate(key),
    'invalidateUrl': (c) => c.invalidateUrl('/x'),
    'invalidatePath': (c) => c.invalidatePath('/x'),
    'invalidateByPrefix': (c) => c.invalidateByPrefix('GET:'),
    'invalidateWhere': (c) => c.invalidateWhere((_) => true),
  };

  paths.forEach((path, config) {
    group(path, () {
      invalidations.forEach((name, invalidate) {
        test('$name is not undone by a request in flight', () async {
          final w = wire(config());
          final request = w.client.get<dynamic>('/x');
          await w.adapter.arrival(1);

          await invalidate(w.client.cacheInterceptor!);
          w.adapter.release(200);

          expect(bodyOf(await request)['v'], 1, reason: 'still answered');
          expect(await w.store.keys(), isEmpty);
        });
      });

      // Decided, not incidental: apix does not tell which entry was aimed at.
      test('an invalidation aimed at another path costs the entry', () async {
        final w = wire(config());
        final request = w.client.get<dynamic>('/x');
        await w.adapter.arrival(1);

        await w.client.cacheInterceptor!.invalidatePath('/orders');
        w.adapter.release(200);

        expect(bodyOf(await request)['v'], 1);
        expect(await w.store.keys(), isEmpty);
      });

      test('without one, the answer is kept', () async {
        final w = wire(config());
        final request = w.client.get<dynamic>('/x');
        await w.adapter.arrival(1);
        w.adapter.release(200);
        await request;

        expect(await w.store.keys(), [key]);
      });

      test('a request sent after it is kept, even with the same options',
          () async {
        final w = wire(config());
        final options = RequestOptions(baseUrl: 'https://api.test', path: '/x');
        for (var i = 1; i <= 2; i++) {
          final request = w.client.dio.fetch<dynamic>(options);
          await w.adapter.arrival(i);
          w.adapter.release(200);
          await request;
          expect(await w.store.keys(), [key], reason: 'send $i');
          if (i == 1) await w.client.cacheInterceptor!.clearCache();
        }
      });
    });
  });

  test('joining a request sent before the clear does not write it either',
      () async {
    final w = wire(CacheConfig());
    final before = w.client.get<dynamic>('/x');
    await w.adapter.arrival(1);
    await w.client.cacheInterceptor!.clearCache();
    final after = w.client.get<dynamic>('/x');
    await pumpEventQueue();

    w.adapter.release(200);
    await Future.wait([before, after]);

    expect(w.adapter.calls, 1, reason: 'they were deduplicated');
    expect(await w.store.keys(), isEmpty);
  });

  test('an answer sent before the clear leaves the entry stored since',
      () async {
    final w = wire(CacheConfig(enableDeduplication: false));
    final before = w.client.get<dynamic>('/x');
    await w.adapter.arrival(1);
    await w.client.cacheInterceptor!.clearCache();
    final after = w.client.get<dynamic>('/x');
    await w.adapter.arrival(2);

    w.adapter.release(200, isNewest: true);
    await after;
    w.adapter.release(200);
    await before;

    expect((await w.store.get(key))?.data, contains('2'));
  });

  test('a retry is still the request sent before the clear', () async {
    late final ApiClient client;
    final w = wire(
      CacheConfig(strategy: CacheStrategy.cacheFirst),
      retryConfig:
          const RetryConfig(maxAttempts: 1, baseDelayMs: 1, maxDelayMs: 1),
      onRetry: (_) => unawaited(client.cacheInterceptor!.clearCache()),
    );
    client = w.client;

    final request = client.get<dynamic>('/x');
    await w.adapter.arrival(1);
    w.adapter.release(503);
    await w.adapter.arrival(2);
    w.adapter.release(200);

    expect(bodyOf(await request)['v'], 2);
    expect(await w.store.keys(), isEmpty);
  });

  test('a 304 does not write back the entry read just before the clear',
      () async {
    final store = _SlowStorage();
    final w = wire(CacheConfig(
      strategy: CacheStrategy.httpCacheAware,
      storage: store,
    ));
    final first = w.client.get<dynamic>('/x');
    await w.adapter.arrival(1);
    w.adapter.release(200);
    await first;

    final second = w.client.get<dynamic>('/x',
        options: Options(extra: {forceRevalidateKey: true}));
    await w.adapter.arrival(2);
    final reading = store.holdNext('get');
    w.adapter.release(304);
    await reading.started;
    await w.client.cacheInterceptor!.clearCache();
    reading.release();

    expect(bodyOf(await second)['v'], 1, reason: 'the server confirmed it');
    expect(await store.keys(), isEmpty);
  });

  test('a clear during the write itself wins', () async {
    final store = _SlowStorage();
    final w = wire(CacheConfig(storage: store));
    final writing = store.holdNext('set');
    final request = w.client.get<dynamic>('/x');
    await w.adapter.arrival(1);
    w.adapter.release(200);
    await writing.started;

    await w.client.cacheInterceptor!.clearCache();
    writing.release();
    await request;

    expect(await store.keys(), isEmpty);
  });
}

/// Answers each request only when told to, with its rank as the body.
class _GatedAdapter implements HttpClientAdapter {
  final _waiting = <Completer<int>>[];
  final _arrivals = <int, Completer<void>>{};
  int calls = 0;

  /// Completes once [count] requests have reached the network.
  Future<void> arrival(int count) => calls >= count
      ? Future<void>.value()
      : (_arrivals[count] ??= Completer<void>()).future;

  /// Answers the oldest pending request with [status], or the newest one.
  void release(int status, {bool isNewest = false}) =>
      _waiting.removeAt(isNewest ? _waiting.length - 1 : 0).complete(status);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final rank = ++calls;
    final gate = Completer<int>();
    _waiting.add(gate);
    _arrivals[rank]?.complete();
    final status = await gate.future;
    return jsonResponse(status == 304 ? null : {'v': rank}, status);
  }

  @override
  void close({bool force = false}) {}
}

/// A memory storage whose next read or write can be held half-way, the way a
/// disk does: a read already has its bytes, a write has not landed yet.
class _SlowStorage extends FailingCacheStorage {
  _SlowStorage() : super(onSet: false);

  final _held = <String, _Hold>{};

  /// Holds the next [operation], `get` or `set`.
  _Hold holdNext(String operation) => _held[operation] = _Hold();

  @override
  Future<CacheEntry?> get(String key) async {
    final entry = await super.get(key);
    await _held.remove('get')?.wait();
    return entry;
  }

  @override
  Future<void> set(String key, CacheEntry entry) async {
    await _held.remove('set')?.wait();
    return super.set(key, entry);
  }
}

class _Hold {
  final _started = Completer<void>();
  final _released = Completer<void>();

  Future<void> get started => _started.future;
  void release() => _released.complete();

  Future<void> wait() {
    _started.complete();
    return _released.future;
  }
}

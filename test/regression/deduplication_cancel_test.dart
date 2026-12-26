import 'dart:async';
import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

/// One caller's cancellation must stay its own.
///
/// Two screens ask for `/me` at once and share one request. The first closes
/// and cancels its token; the second, which cancelled nothing, received
/// "Request cancelled".
void main() {
  final wirings = <String, ApiClient Function(HttpClientAdapter)>{
    'standalone deduplication': (adapter) => ApiClientFactory.create(
          baseUrl: 'https://api.test',
          httpClientAdapter: adapter,
          deduplicationConfig: const DeduplicationConfig(),
        ),
    'deduplication through the cache': (adapter) => ApiClientFactory.create(
          baseUrl: 'https://api.test',
          httpClientAdapter: adapter,
          cacheConfig: CacheConfig(),
        ),
  };

  wirings.forEach((name, build) {
    group(name, () {
      test('the callers left behind share one new request', () async {
        final adapter = _GatedAdapter();
        final client = build(adapter);
        final token = CancelToken();

        final leader = client.get<dynamic>('/me', cancelToken: token);
        await adapter.arrival(1);
        final followers = [
          client.get<dynamic>('/me'),
          client.get<dynamic>('/me', cancelToken: CancelToken()),
        ];
        await pumpEventQueue();
        expect(adapter.seen, hasLength(1), reason: 'they were deduplicated');

        token.cancel('screen closed');
        await expectLater(leader, throwsA(isA<ApiException>()));
        await adapter.arrival(2);
        adapter.gate.complete();

        final answers = await Future.wait(followers);
        expect(answers.map((r) => bodyOf(r)['v']), ['ok', 'ok']);
        expect(adapter.seen, hasLength(2),
            reason: 'the cancelled one, and one for both followers');
      });

      test('a follower that cancels is cancelled, and the leader is not',
          () async {
        final adapter = _GatedAdapter();
        final client = build(adapter);
        final token = CancelToken();

        final leader = client.get<dynamic>('/me');
        await adapter.arrival(1);
        final follower = client.get<dynamic>('/me', cancelToken: token);
        await pumpEventQueue();

        token.cancel('screen closed');
        await expectLater(follower, throwsA(isA<ApiException>()));
        adapter.gate.complete();

        expect(bodyOf(await leader)['v'], 'ok');
        expect(adapter.seen, hasLength(1));
      });

      test('callers sharing one token are all cancelled, and nothing is resent',
          () async {
        final adapter = _GatedAdapter();
        final client = build(adapter);
        final token = CancelToken();

        final both = [
          client.get<dynamic>('/me', cancelToken: token),
          client.get<dynamic>('/me', cancelToken: token),
        ];
        await adapter.arrival(1);
        await pumpEventQueue();
        token.cancel('screen closed');

        for (final request in both) {
          await expectLater(request, throwsA(isA<ApiException>()));
        }
        adapter.gate.complete();
        await pumpEventQueue();
        expect(adapter.seen, hasLength(1));
      });
    });
  });

  test('a caller that withdrew too does not start a request of its own',
      () async {
    final deduplicator = RequestDeduplicator();
    final token = CancelToken();
    final options = RequestOptions(path: '/me', cancelToken: token);
    final running = Completer<Response<dynamic>>();
    var started = 0;
    Future<Response<dynamic>> execute() {
      started++;
      return running.future;
    }

    final both = [
      deduplicator.deduplicate(options, execute),
      deduplicator.deduplicate(options, execute),
    ];
    for (final request in both) {
      unawaited(expectLater(request, throwsA(isA<DioException>())));
    }
    token.cancel('screen closed');
    running.completeError(
        DioException(requestOptions: options, type: DioExceptionType.cancel));
    await pumpEventQueue();

    expect(started, 1);
  });
}

/// Holds every request until [gate] opens, and counts arrivals.
class _GatedAdapter implements HttpClientAdapter {
  final gate = Completer<void>();
  final seen = <RequestOptions>[];
  final _arrivals = <int, Completer<void>>{};

  /// Completes once [count] requests have reached the network.
  Future<void> arrival(int count) => seen.length >= count
      ? Future<void>.value()
      : (_arrivals[count] ??= Completer<void>()).future;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    seen.add(options);
    _arrivals[seen.length]?.complete();
    await gate.future;
    return jsonResponse({'v': 'ok'}, 200);
  }

  @override
  void close({bool force = false}) {}
}

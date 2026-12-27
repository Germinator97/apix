import 'dart:async';

import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// A refresh that sends the very request waiting for it.
///
/// Deduplicated, it joined the request that got the `401`, which was waiting
/// for the refresh: neither ended, nor any later `401`. The timeouts below turn
/// that into a failure instead of a suite that never finishes.
void main() {
  const patience = Duration(seconds: 2);

  /// Both places that deduplicate, scoped by [varyHeaders].
  final wirings = <String,
      ({CacheConfig? cache, DeduplicationConfig? dedup}) Function(
          List<String> varyHeaders)>{
    'standalone deduplication': (vary) =>
        (cache: null, dedup: DeduplicationConfig(varyHeaders: vary)),
    'deduplication through the cache': (vary) =>
        (cache: CacheConfig(varyHeaders: vary), dedup: null),
  };

  wirings.forEach((name, wiring) {
    group(name, () {
      ({ApiClient client, ScriptedAdapter adapter}) wire(
        AuthConfig authConfig, {
        List<String> varyHeaders = const ['Authorization'],
        required bool Function(RequestOptions options, int call) accepts,
      }) {
        final adapter = ScriptedAdapter((options, i) {
          if (options.path == '/auth/refresh') {
            return jsonResponse({'token': 'token-B'}, 200);
          }
          return accepts(options, i)
              ? jsonResponse({'v': 'ok'}, 200)
              : jsonResponse({'message': 'expired'}, 401);
        });
        final configs = wiring(varyHeaders);
        return (
          client: ApiClientFactory.create(
            baseUrl: 'https://api.test',
            httpClientAdapter: adapter,
            authConfig: authConfig,
            cacheConfig: configs.cache,
            deduplicationConfig: configs.dedup,
          ),
          adapter: adapter,
        );
      }

      test('from onRefresh, before the new tokens are saved', () async {
        late final ApiClient client;
        final w = wire(
          AuthConfig(
            tokenProvider: StubTokenProvider(),
            onRefresh: (provider) async {
              await client.get<dynamic>('/session');
              await provider.saveTokens('token-B', 'ref-B');
              return true;
            },
          ),
          accepts: (_, i) => i > 0,
        );
        client = w.client;

        final response =
            await client.get<dynamic>('/session').timeout(patience);

        expect(bodyOf(response)['v'], 'ok');
        expect(w.adapter.callCount, 3,
            reason: 'the refused one, the one from onRefresh, the replay');
      });

      test('from onTokenRefreshed, when keys are not scoped by token',
          () async {
        final tokens = StubTokenProvider();
        late final ApiClient client;
        final w = wire(
          AuthConfig(
            tokenProvider: tokens,
            refreshEndpoint: '/auth/refresh',
            onTokenRefreshed: (response) async {
              await tokens.saveTokens(
                  bodyOf(response)['token'] as String, 'ref-B');
              await client.get<dynamic>('/me');
            },
          ),
          varyHeaders: const [],
          accepts: (options, _) =>
              options.headers['Authorization'] == 'Bearer token-B',
        );
        client = w.client;

        final response = await client.get<dynamic>('/me').timeout(patience);

        expect(bodyOf(response)['v'], 'ok');
      });

      test('the app still shares identical requests across a refresh',
          () async {
        final refreshing = Completer<void>();
        final release = Completer<void>();
        final w = wire(
          AuthConfig(
            tokenProvider: StubTokenProvider(),
            onRefresh: (provider) async {
              refreshing.complete();
              await release.future;
              await provider.saveTokens('token-B', 'ref-B');
              return true;
            },
          ),
          accepts: (options, _) =>
              options.headers['Authorization'] == 'Bearer token-B',
        );

        final first = w.client.get<dynamic>('/me');
        await refreshing.future;
        final second = w.client.get<dynamic>('/me');
        await pumpEventQueue();
        release.complete();

        for (final request in [first, second]) {
          expect(bodyOf(await request.timeout(patience))['v'], 'ok');
        }
        expect(w.adapter.callCount, 2, reason: 'the refused one, the replay');
      });

      test('what a callback leaves running is deduplicated once it is over',
          () async {
        final release = Completer<void>();
        final afterwards = Completer<List<Response<dynamic>>>();
        late final ApiClient client;
        final w = wire(
          AuthConfig(
            tokenProvider: StubTokenProvider(),
            onRefresh: (provider) async {
              await provider.saveTokens('token-B', 'ref-B');
              // Outlives the refresh, and keeps its zone.
              unawaited(release.future
                  .then((_) => Future.wait([
                        client.get<dynamic>('/later'),
                        client.get<dynamic>('/later'),
                      ]))
                  .then(afterwards.complete,
                      onError: afterwards.completeError));
              return true;
            },
          ),
          accepts: (options, _) =>
              options.headers['Authorization'] == 'Bearer token-B',
        );
        client = w.client;
        await client.get<dynamic>('/me').timeout(patience);

        release.complete();
        await afterwards.future.timeout(patience);

        expect(w.adapter.seen.where((o) => o.path == '/later'), hasLength(1));
      });
    });
  });
}

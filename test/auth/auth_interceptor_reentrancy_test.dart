import 'dart:async';

import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// What happens when a refresh sends a request through the client it is
/// refreshing.
///
/// The request got a `401`, waited for the refresh in progress, and the refresh
/// was waiting for it: neither ended, and every later `401` joined them. The
/// timeouts below are how a deadlock becomes a failure rather than a suite
/// that never finishes.
void main() {
  const patience = Duration(seconds: 2);

  test('onRefresh through the same client, refused with a 401', () async {
    final failures = <Object?>[];
    late final ApiClient client;
    client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter(
        (options, i) => jsonResponse({'message': 'expired'}, 401),
      ),
      authConfig: AuthConfig(
        tokenProvider: StubTokenProvider(),
        onRefresh: (_) async {
          await client.dio.post<dynamic>('/auth/refresh');
          return true;
        },
        onAuthFailure: (_, error) async => failures.add(error),
      ),
    );

    await expectLater(
      client.get<dynamic>('/me').timeout(patience),
      throwsA(isA<AuthException>()),
    );
    expect(failures, hasLength(1));

    // And the client is not stuck behind it.
    await expectLater(
      client.get<dynamic>('/other').timeout(patience),
      throwsA(isA<AuthException>()),
    );
  });

  test('onRefresh through the same client, accepted', () async {
    final tokens = StubTokenProvider();
    late final ApiClient client;
    client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((options, i) {
        if (options.path == '/auth/refresh') {
          return jsonResponse({'token': 'token-B'}, 200);
        }
        return options.headers['Authorization'] == 'Bearer token-B'
            ? jsonResponse({'v': 'ok'}, 200)
            : jsonResponse({'message': 'expired'}, 401);
      }),
      authConfig: AuthConfig(
        tokenProvider: tokens,
        onRefresh: (provider) async {
          final response = await client.post<dynamic>('/auth/refresh');
          await provider.saveTokens(
              bodyOf(response)['token'] as String, 'ref-B');
          return true;
        },
      ),
    );

    final response = await client.get<dynamic>('/me').timeout(patience);

    expect(bodyOf(response)['v'], 'ok');
  });

  test('a request refused inside onTokenRefreshed reaches the callback',
      () async {
    Object? seen;
    final tokens = StubTokenProvider();
    late final ApiClient client;
    client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((options, i) {
        if (options.path == '/auth/refresh') {
          return jsonResponse({'token': 'token-B'}, 200);
        }
        if (options.path == '/profile') return jsonResponse({}, 401);
        return options.headers['Authorization'] == 'Bearer token-B'
            ? jsonResponse({'v': 'ok'}, 200)
            : jsonResponse({'message': 'expired'}, 401);
      }),
      authConfig: AuthConfig(
        tokenProvider: tokens,
        refreshEndpoint: '/auth/refresh',
        onTokenRefreshed: (response) async {
          await tokens.saveTokens(bodyOf(response)['token'] as String, 'ref-B');
          try {
            await client.get<dynamic>('/profile');
          } on ApiException catch (e) {
            seen = e;
          }
        },
      ),
    );

    final response = await client.get<dynamic>('/me').timeout(patience);

    expect(bodyOf(response)['v'], 'ok');
    expect(seen, isA<UnauthorizedException>());
  });

  test('a request of the app refused meanwhile still waits for the refresh',
      () async {
    final refreshing = Completer<void>();
    final release = Completer<void>();
    var refreshes = 0;
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter(
        (options, i) => options.headers['Authorization'] == 'Bearer token-B'
            ? jsonResponse({'v': 'ok'}, 200)
            : jsonResponse({'message': 'expired'}, 401),
      ),
      authConfig: AuthConfig(
        tokenProvider: StubTokenProvider(),
        onRefresh: (provider) async {
          refreshes++;
          refreshing.complete();
          await release.future;
          await provider.saveTokens('token-B', 'ref-B');
          return true;
        },
      ),
    );

    final first = client.get<dynamic>('/me');
    await refreshing.future;
    final second = client.get<dynamic>('/other');
    await pumpEventQueue();
    release.complete();

    for (final request in [first, second]) {
      expect(bodyOf(await request.timeout(patience))['v'], 'ok');
    }
    expect(refreshes, 1);
  });

  test('what a callback leaves running refreshes again once it is over',
      () async {
    final tokens = StubTokenProvider();
    final release = Completer<void>();
    final afterwards = Completer<Response<dynamic>>();
    var valid = 'Bearer token-B';
    var refreshes = 0;
    late final ApiClient client;
    client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter(
        (options, i) => options.headers['Authorization'] == valid
            ? jsonResponse({'v': 'ok'}, 200)
            : jsonResponse({'message': 'expired'}, 401),
      ),
      authConfig: AuthConfig(
        tokenProvider: tokens,
        onRefresh: (provider) async {
          refreshes++;
          await provider.saveTokens(refreshes == 1 ? 'token-B' : 'token-C', '');
          if (refreshes == 1) {
            // Outlives the refresh, and keeps its zone.
            unawaited(release.future
                .then((_) => client.get<dynamic>('/later'))
                .then(afterwards.complete, onError: afterwards.completeError));
          }
          return true;
        },
      ),
    );
    await client.get<dynamic>('/me').timeout(patience);

    valid = 'Bearer token-C';
    release.complete();

    expect(bodyOf(await afterwards.future.timeout(patience))['v'], 'ok');
    expect(refreshes, 2);
  });
}

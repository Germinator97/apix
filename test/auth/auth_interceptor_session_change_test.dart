import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// The user signs out, or someone else signs in, while a refresh is in flight.
void main() {
  Future<({StubTokenProvider tokens, int failures, Object? error})> run({
    required int refreshStatus,
    void Function(StubTokenProvider tokens)? meanwhile,
  }) async {
    final tokens = StubTokenProvider(accessToken: 'old', refreshToken: 'ref');
    var failures = 0;
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((options, i) {
        if (options.path == '/auth/refresh') {
          meanwhile?.call(tokens);
          return jsonResponse({'token': 'renewed'}, refreshStatus);
        }
        return options.headers['Authorization'] == 'Bearer renewed'
            ? jsonResponse({'v': 'ok'}, 200)
            : jsonResponse({}, 401);
      }),
      authConfig: AuthConfig(
        tokenProvider: tokens,
        refreshEndpoint: '/auth/refresh',
        onTokenRefreshed: (response) =>
            tokens.saveTokens(bodyOf(response)['token'] as String, 'ref-2'),
        onAuthFailure: (provider, error) async {
          failures++;
          await provider.clearTokens();
        },
      ),
    );
    Object? error;
    try {
      await client.get<dynamic>('/me');
    } catch (e) {
      error = e;
    }
    return (tokens: tokens, failures: failures, error: error);
  }

  void signOut(StubTokenProvider tokens) =>
      tokens.accessToken = tokens.refreshToken = null;

  void signInAsAnother(StubTokenProvider tokens) {
    tokens.accessToken = 'other';
    tokens.refreshToken = 'ref-other';
  }

  test('a sign-out during the refresh stays a sign-out', () async {
    final r = await run(refreshStatus: 200, meanwhile: signOut);

    expect(r.tokens.accessToken, isNull,
        reason: 'the refresh used to save its tokens, reopening the session');
    expect(r.tokens.refreshToken, isNull);
    expect(r.error, isA<AuthException>());
    expect(r.failures, 0, reason: 'nothing failed: the user left');
  });

  // With another token in store, a refusal is kept quiet: see the 401 below.
  test('a refused refresh is reported, the store emptied or unchanged',
      () async {
    for (final meanwhile in [signOut, null]) {
      final r = await run(refreshStatus: 401, meanwhile: meanwhile);

      expect(r.failures, 1,
          reason: 'an empty store may be the doing of an interceptor');
      expect(r.error, isA<AuthException>());
    }
  });

  for (final status in [200, 401]) {
    test('a sign-in during a refresh that answers $status is kept', () async {
      final r = await run(refreshStatus: status, meanwhile: signInAsAnother);

      expect(r.tokens.accessToken, 'other');
      expect(r.tokens.refreshToken, 'ref-other');
      expect(r.error, isA<AuthException>());
      expect(r.failures, 0);
    });
  }

  test('an unchanged session is refreshed, or ended when refused', () async {
    final renewed = await run(refreshStatus: 200);
    expect(renewed.error, isNull);
    expect(renewed.tokens.accessToken, 'renewed');

    final refused = await run(refreshStatus: 401);
    expect(refused.error, isA<AuthException>());
    expect(refused.failures, 1);
  });
}

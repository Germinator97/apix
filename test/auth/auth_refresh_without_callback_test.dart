import 'package:apix/apix.dart';
import 'package:dio/dio.dart' show InterceptorsWrapper;
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// `refreshEndpoint` without `onTokenRefreshed` is a mistake or a choice, and
/// the config cannot tell which: hence no assert, and these tests.
///
/// The choice is an interceptor of the app that stores the tokens. It runs
/// before apix looks at the store again, so what apix finds there after a
/// refresh is not a sign that someone else signed in.
void main() {
  Future<
      ({
        StubTokenProvider tokens,
        int failures,
        Object? error,
        List<Object?> sent,
      })> run({
    required bool isStoredElsewhere,
    bool hasCallback = false,
    bool isRotated = false,
    int refreshStatus = 200,
    void Function(StubTokenProvider tokens)? meanwhile,
  }) async {
    final tokens = StubTokenProvider(accessToken: 'old', refreshToken: 'ref');
    var failures = 0;
    final sent = <Object?>[];
    final adapter = ScriptedAdapter((options, i) {
      if (options.path == '/auth/refresh') {
        meanwhile?.call(tokens);
        return jsonResponse(
            {'token': 'new', if (isRotated) 'refresh': 'ref-2'}, refreshStatus);
      }
      final header = options.headers['Authorization'];
      sent.add(header);
      return jsonResponse({}, header == 'Bearer new' ? 200 : 401);
    });
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: adapter,
      authConfig: AuthConfig(
        tokenProvider: tokens,
        refreshEndpoint: '/auth/refresh',
        onTokenRefreshed:
            hasCallback ? (_) => tokens.saveTokens('new', 'ref-2') : null,
        onAuthFailure: (_, __) async => failures++,
      ),
      interceptors: [
        if (isStoredElsewhere)
          InterceptorsWrapper(
            onResponse: (response, handler) {
              if (response.requestOptions.path == '/auth/refresh') {
                final body = bodyOf(response);
                tokens.accessToken = body['token'] as String;
                if (isRotated) tokens.refreshToken = body['refresh'] as String;
              }
              handler.next(response);
            },
            onError: (error, handler) {
              if (error.requestOptions.path == '/auth/refresh') {
                tokens.accessToken = tokens.refreshToken = null;
              }
              handler.next(error);
            },
          ),
      ],
    );
    Object? error;
    try {
      await client.get<dynamic>('/me');
    } catch (e) {
      error = e;
    }
    return (tokens: tokens, failures: failures, error: error, sent: sent);
  }

  void signOut(StubTokenProvider tokens) =>
      tokens.accessToken = tokens.refreshToken = null;

  void signInAsAnother(StubTokenProvider tokens) {
    tokens.accessToken = 'other';
    tokens.refreshToken = 'ref-other';
  }

  for (final isRotated in [false, true]) {
    test(
        'tokens stored by something else are used, refresh token '
        '${isRotated ? 'rotated' : 'unchanged'}', () async {
      final r = await run(isStoredElsewhere: true, isRotated: isRotated);

      expect(r.error, isNull);
      expect(r.sent, ['Bearer old', 'Bearer new']);
      expect(r.tokens.refreshToken, isRotated ? 'ref-2' : 'ref');
      expect(r.failures, 0);
    });
  }

  test('an interceptor that clears the tokens does not hide the end of session',
      () async {
    final r = await run(isStoredElsewhere: true, refreshStatus: 401);

    expect(r.failures, 1, reason: 'or the app never goes back to its login');
    expect(r.error, isA<AuthException>());
  });

  test('a refused refresh with the token still in store ends the session',
      () async {
    final r = await run(isStoredElsewhere: false, refreshStatus: 401);

    expect(r.failures, 1);
    expect(r.error, isA<AuthException>());
  });

  test('a sign-out during the refresh stays a sign-out', () async {
    final r = await run(isStoredElsewhere: false, meanwhile: signOut);

    expect(r.error, isA<AuthException>());
    expect(r.sent, ['Bearer old'], reason: 'nothing is replayed');
    expect(r.failures, 0);
  });

  test('a refused refresh does not sign out whoever signed in since', () async {
    final r = await run(
        isStoredElsewhere: false,
        refreshStatus: 401,
        meanwhile: signInAsAnother);

    expect(r.failures, 0, reason: 'a refused refresh rotates nothing');
    expect(r.error, isA<AuthException>());
    expect(r.tokens.refreshToken, 'ref-other');
  });

  // Documented on `onTokenRefreshed`: apix saves here, so a token it did not
  // write can only be read as another sign-in.
  test('stored in two places, a rotated token reads as another session',
      () async {
    final r =
        await run(isStoredElsewhere: true, hasCallback: true, isRotated: true);

    expect(r.error, isA<AuthException>());
    expect(r.sent, ['Bearer old']);
    expect(r.failures, 0);
  });

  test('stored by nothing, the 401 reaches the caller, as documented',
      () async {
    final r = await run(isStoredElsewhere: false);
    expect(r.error, isA<UnauthorizedException>());
    expect(r.error, isNot(isA<AuthException>()));
    expect(r.failures, 0);
  });
}

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:dio/dio.dart' show InterceptorsWrapper;
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// `refreshEndpoint` without `onTokenRefreshed` is a mistake or a choice, and
/// the config cannot tell which: hence no assert, and this pair of tests.
void main() {
  Future<({int failures, Object? error, List<Object?> sent})> run(
      {required bool isStoredElsewhere}) async {
    final tokens = StubTokenProvider(accessToken: 'old');
    var failures = 0;
    final sent = <Object?>[];
    final adapter = ScriptedAdapter((options, i) {
      if (options.path == '/auth/refresh') {
        return jsonResponse({'token': 'new'}, 200);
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
        onAuthFailure: (_, __) async => failures++,
      ),
      interceptors: [
        if (isStoredElsewhere)
          InterceptorsWrapper(onResponse: (response, handler) {
            if (response.requestOptions.path == '/auth/refresh') {
              tokens.accessToken = bodyOf(response)['token'] as String;
            }
            handler.next(response);
          }),
      ],
    );
    Object? error;
    try {
      await client.get<dynamic>('/me');
    } catch (e) {
      error = e;
    }
    return (failures: failures, error: error, sent: sent);
  }

  test('tokens stored by something else are used', () async {
    final r = await run(isStoredElsewhere: true);
    expect(r.error, isNull);
    expect(r.sent, ['Bearer old', 'Bearer new']);
  });

  test('stored by nothing, the 401 reaches the caller, as documented',
      () async {
    final r = await run(isStoredElsewhere: false);
    expect(r.error, isA<UnauthorizedException>());
    expect(r.error, isNot(isA<AuthException>()));
    expect(r.failures, 0);
  });
}

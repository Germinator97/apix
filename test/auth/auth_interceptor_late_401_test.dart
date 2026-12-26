import 'dart:async';
import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// Two requests leave with the same expired token; the second `401` arrives
/// after the first has already renewed it.
///
/// "Concurrent requests share the same refresh" only ever covered a `401`
/// arriving *during* the refresh. Arriving after, it started another one — and
/// on a backend that revokes the previous token at each refresh, that broke the
/// replay of the request that had asked for the first.
void main() {
  ({ApiClient client, StubTokenProvider tokens, _Backend backend}) wire(
      _Backend backend) {
    final tokens = StubTokenProvider(accessToken: 'token-0');
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: backend,
      authConfig: AuthConfig(
        tokenProvider: tokens,
        refreshEndpoint: '/auth/refresh',
        onTokenRefreshed: (response) =>
            tokens.saveTokens(bodyOf(response)['token'] as String, 'refresh'),
      ),
    );
    return (client: client, tokens: tokens, backend: backend);
  }

  test('the late 401 replays with the token already in store', () async {
    final w = wire(_Backend(slow: '/slow'));

    final slow = w.client.get<dynamic>('/slow');
    await w.backend.slowArrived.future;
    await w.client.get<dynamic>('/fast');
    expect(w.backend.refreshes, 1);

    w.backend.releaseSlow.complete();

    expect(bodyOf(await slow)['v'], 'ok');
    expect(w.backend.refreshes, 1, reason: 'the token was already renewed');
  });

  test('a token renewed then refused still gets its refresh', () async {
    final w = wire(_Backend(slow: '/slow'));

    final slow = w.client.get<dynamic>('/slow');
    await w.backend.slowArrived.future;
    await w.client.get<dynamic>('/fast');

    // Expires in turn before the late answer comes back.
    w.backend.revokeCurrent();
    w.backend.releaseSlow.complete();

    expect(bodyOf(await slow)['v'], 'ok');
    expect(w.backend.refreshes, 2);
  });

  test('an unchanged token refreshes, once', () async {
    final w = wire(_Backend(slow: '/slow'));

    expect(bodyOf(await w.client.get<dynamic>('/fast'))['v'], 'ok');
    expect(w.backend.refreshes, 1);
  });
}

/// A backend where only the latest token is valid, and where [slow] answers its
/// first request late.
class _Backend implements HttpClientAdapter {
  _Backend({required this.slow});

  final String slow;
  final slowArrived = Completer<void>();
  final releaseSlow = Completer<void>();
  int refreshes = 0;

  /// Tokens are `token-1`, `token-2`, …; `token-0` has already expired.
  String _valid = 'token-1';

  void revokeCurrent() => _valid = 'token-2';

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path == '/auth/refresh') {
      refreshes++;
      _valid = 'token-$refreshes';
      return jsonResponse({'token': _valid}, 200);
    }
    final accepted = options.headers['Authorization'] == 'Bearer $_valid';
    if (options.path == slow && !slowArrived.isCompleted) {
      slowArrived.complete();
      await releaseSlow.future;
    }
    return accepted
        ? jsonResponse({'v': 'ok'}, 200)
        : jsonResponse({'message': 'expired'}, 401);
  }

  @override
  void close({bool force = false}) {}
}

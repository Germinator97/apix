import 'dart:async';
import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// What the README asks of an app whose user signs out, and back in as someone
/// else, while a request is in flight.
void main() {
  ({ApiClient client, StubTokenProvider tokens, _GatedAdapter adapter}) wire() {
    final tokens = StubTokenProvider(accessToken: 'first');
    final adapter = _GatedAdapter();
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: adapter,
      authConfig: AuthConfig(
        tokenProvider: tokens,
        refreshEndpoint: '/auth/refresh',
      ),
    );
    return (client: client, tokens: tokens, adapter: adapter);
  }

  Future<void> signInAsAnother(StubTokenProvider tokens) async {
    await tokens.clearTokens();
    await tokens.saveTokens('second', 'ref-second');
  }

  // The limit the README states. apix knows tokens, not accounts.
  test('left alone, a late 401 is replayed with the other token', () async {
    final w = wire();
    final request = w.client.get<dynamic>('/me');
    await w.adapter.arrival(1);

    await signInAsAnother(w.tokens);
    w.adapter.release(401);
    await w.adapter.arrival(2);
    w.adapter.release(200);
    await request;

    expect(w.adapter.sentTo('/me'), ['Bearer first', 'Bearer second']);
  });

  test('cancelled before its answer, it is not', () async {
    final w = wire();
    final session = CancelToken();
    final request = w.client.get<dynamic>('/me', cancelToken: session);
    final outcome = expectLater(request, throwsA(isA<CancelledException>()));
    await w.adapter.arrival(1);

    session.cancel('signed out');
    await signInAsAnother(w.tokens);
    w.adapter.release(401);
    await outcome;
    await pumpEventQueue();

    expect(w.adapter.sentTo('/me'), ['Bearer first']);
  });

  test('nor when it was waiting for a refresh', () async {
    final w = wire();
    final session = CancelToken();
    final request = w.client.get<dynamic>('/me', cancelToken: session);
    final outcome = expectLater(request, throwsA(isA<ApiException>()));
    await w.adapter.arrival(1);
    w.adapter.release(401);
    await w.adapter.arrival(2);
    expect(w.adapter.sentTo('/auth/refresh'), hasLength(1));

    session.cancel('signed out');
    await signInAsAnother(w.tokens);
    w.adapter.release(200);
    await outcome;
    await pumpEventQueue();

    expect(w.adapter.sentTo('/me'), ['Bearer first']);
  });
}

/// Answers each request only when told to.
class _GatedAdapter implements HttpClientAdapter {
  final _seen = <(String, Object?)>[];
  final _waiting = <Completer<int>>[];
  final _arrivals = <int, Completer<void>>{};

  /// The `Authorization` of each request sent to [path], in order.
  List<Object?> sentTo(String path) => [
        for (final (to, token) in _seen)
          if (to == path) token
      ];

  /// Completes once [count] requests have reached the network.
  Future<void> arrival(int count) => _seen.length >= count
      ? Future<void>.value()
      : (_arrivals[count] ??= Completer<void>()).future;

  /// Answers the oldest pending request with [status].
  void release(int status) => _waiting.removeAt(0).complete(status);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    _seen.add((options.path, options.headers['Authorization']));
    final gate = Completer<int>();
    _waiting.add(gate);
    _arrivals[_seen.length]?.complete();
    return jsonResponse({}, await gate.future);
  }

  @override
  void close({bool force = false}) {}
}

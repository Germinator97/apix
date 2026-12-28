import 'dart:convert';
import 'dart:io' as io;

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// Which failed refreshes end the session. A backend being deployed answers
/// `503`, and that used to sign out every user whose token expired meanwhile.
void main() {
  /// How the refresh is sent: by apix, or by the app through a Dio of its own.
  const flows = ['refreshEndpoint', 'onRefresh'];

  ResponseBody garbled() => textResponse('{"error": "invalid_gr', 400,
      contentType: 'application/json');

  Future<({StubTokenProvider tokens, List<Object?> ended, List<Object> errors})>
      refreshAnswering(ResponseBody Function() answer, String flow,
          {int requests = 1, ResponseType? receivedAs}) async {
    final tokens = StubTokenProvider(accessToken: 'old', refreshToken: 'ref');
    final ended = <Object?>[];
    final adapter = ScriptedAdapter((options, i) =>
        options.path == '/auth/refresh' ? answer() : jsonResponse({}, 401));
    final refreshDio = Dio(BaseOptions(baseUrl: 'https://api.test'))
      ..httpClientAdapter = adapter;
    if (receivedAs != null) refreshDio.options.responseType = receivedAs;
    final isBuiltIn = flow == 'refreshEndpoint';
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: adapter,
      authConfig: AuthConfig(
        tokenProvider: tokens,
        refreshEndpoint: isBuiltIn ? '/auth/refresh' : null,
        onRefresh: isBuiltIn
            ? null
            : (provider) async {
                await refreshDio.post<dynamic>('/auth/refresh');
                return true;
              },
        onAuthFailure: (provider, error) async {
          ended.add(error);
          await provider.clearTokens();
        },
      ),
    );
    if (receivedAs != null) client.dio.options.responseType = receivedAs;
    final errors = <Object>[];
    await Future.wait([
      for (var i = 0; i < requests; i++)
        client.get<dynamic>('/me/$i').then<void>((_) {}, onError: errors.add),
    ]);
    expect(errors, hasLength(requests));
    return (tokens: tokens, ended: ended, errors: errors);
  }

  for (final flow in flows) {
    group('$flow, session kept:', () {
      for (final (name, answer, exception) in [
        ('500', () => jsonResponse({}, 500), isA<ServerException>()),
        ('503', () => jsonResponse({}, 503), isA<ServerException>()),
        ('429', () => jsonResponse({}, 429), isA<TooManyRequestsException>()),
        ('408', () => jsonResponse({}, 408), isA<ClientException>()),
        (
          '400 with another error',
          () => jsonResponse({'error': 'invalid_request'}, 400),
          isA<ClientException>()
        ),
        if (flow == 'refreshEndpoint')
          (
            '400 with JSON that does not parse',
            garbled,
            isA<ClientException>()
          ),
        (
          '400 with a page',
          () => textResponse('<html>invalid_grant</html>', 400,
              contentType: 'text/html'),
          isA<ClientException>()
        ),
        (
          '400 with another error, labelled as text',
          () => textResponse('{"error": "invalid_request"}', 400),
          isA<ClientException>()
        ),
      ]) {
        test(name, () async {
          final r = await refreshAnswering(answer, flow, requests: 2);

          expect(r.ended, isEmpty, reason: 'onAuthFailure must not be called');
          expect(r.tokens.accessToken, 'old');
          expect(r.tokens.refreshToken, 'ref');
          expect(r.errors, everyElement(exception),
              reason: "the caller receives the refresh's own failure");
          expect(r.errors, everyElement(isNot(isA<AuthException>())));
        });
      }
    });

    group('$flow, session ended:', () {
      for (final (name, answer) in [
        ('401', () => jsonResponse({}, 401)),
        ('403', () => jsonResponse({}, 403)),
        (
          '400 invalid_grant',
          () => jsonResponse({'error': 'invalid_grant'}, 400)
        ),
        (
          '400 invalid_grant, labelled as text',
          () => textResponse('{"error": "invalid_grant"}', 400)
        ),
        for (final status in [404, 409, 410, 419, 422])
          ('$status', () => jsonResponse({}, status)),
        // A plain Dio drops the status of a body it cannot decode, so nothing
        // is left to tell this from any other exception.
        if (flow == 'onRefresh')
          ('400 with JSON that does not parse, sent by a plain Dio', garbled),
      ]) {
        test(name, () async {
          final r = await refreshAnswering(answer, flow, requests: 2);

          expect(r.ended, hasLength(1));
          expect(r.tokens.accessToken, isNull);
          expect(r.errors, everyElement(isA<AuthException>()));
        });
      }
    });
  }

  // A Dio set to receive bytes gets the refusal as bytes, and nothing decodes
  // it on the way when the server does not label it JSON.
  for (final flow in flows) {
    for (final (name, body, contentType, isEnded) in [
      ('invalid_grant', '{"error": "invalid_grant"}', 'text/plain', true),
      (
        'invalid_grant next to a Latin-1 accent',
        '{"error": "invalid_grant", "error_description": "expir\u00e9"}',
        'application/json',
        true
      ),
      ('another error', '{"error": "invalid_request"}', 'text/plain', false),
      ('a page', '<html>invalid_grant \u00e9</html>', 'text/html', false),
      ('nothing', '', 'text/plain', false),
    ]) {
      test('$flow, received as bytes: 400 with $name', () async {
        final r = await refreshAnswering(
          () => ResponseBody.fromBytes(latin1.encode(body), 400, headers: {
            Headers.contentTypeHeader: [contentType],
          }),
          flow,
          receivedAs: ResponseType.bytes,
        );

        expect(r.ended, hasLength(isEnded ? 1 : 0));
        expect(r.tokens.accessToken, isEnded ? isNull : 'old');
        expect(r.errors.single,
            isEnded ? isA<AuthException>() : isA<ClientException>());
      });
    }
  }

  for (final flow in flows) {
    test('$flow: a connection dropped mid-refresh keeps the session', () async {
      for (final dropped in [
        const io.SocketException('Connection reset by peer'),
        const io.HttpException('Connection closed before full header'),
      ]) {
        final r = await refreshAnswering(() => throw dropped, flow);

        expect(r.ended, isEmpty);
        expect(r.tokens.accessToken, 'old');
        expect(
            r.errors.single,
            isA<ApiException>()
                .having((e) => e, 'type', isNot(isA<AuthException>()))
                .having((e) => e.originalError, 'originalError', dropped));
      }
    });

    // Nothing was sent, so the server has refused nothing: the session is kept,
    // and the caller receives the failure of the transport.
    for (final (name, failure) in [
      (
        'a connection dropped while negotiating TLS',
        const io.HandshakeException('Connection terminated during handshake')
      ),
      (
        'a certificate refused by the device',
        const io.HandshakeException(
            'Handshake error in client',
            io.OSError(
                'CERTIFICATE_VERIFY_FAILED: certificate has expired', 268))
      ),
    ]) {
      test('$flow: $name keeps the session', () async {
        final r = await refreshAnswering(() => throw failure, flow);

        expect(r.ended, isEmpty, reason: 'onAuthFailure must not be called');
        expect(r.tokens.accessToken, 'old');
        expect(r.tokens.refreshToken, 'ref');
        expect(
            r.errors.single,
            isA<ApiException>()
                .having((e) => e, 'type', isNot(isA<AuthException>()))
                .having((e) => e.originalError, 'originalError', failure));
      });
    }

    // dio asks `validateCertificate` once the answer is in: the refresh token
    // has reached the server the app refuses.
    test('$flow: a certificate refused by the app ends the session', () async {
      final r = await refreshAnswering(
          () => throw DioException(
              requestOptions: RequestOptions(path: '/auth/refresh'),
              type: DioExceptionType.badCertificate),
          flow);

      expect(r.ended, hasLength(1));
      expect(r.tokens.accessToken, isNull);
      expect(
          r.errors.single,
          isA<AuthException>().having(
              (e) => e.originalError,
              'originalError',
              isA<DioException>().having(
                  (e) => e.type, 'type', DioExceptionType.badCertificate)));
    });
  }

  test('false, and an exception with no status, still end the session',
      () async {
    for (final refresh in <RefreshCallback>[
      (_) async => false,
      (_) async => throw const FormatException('garbled'),
    ]) {
      var ended = 0;
      final client = ApiClientFactory.create(
        baseUrl: 'https://api.test',
        httpClientAdapter:
            ScriptedAdapter((options, i) => jsonResponse({}, 401)),
        authConfig: AuthConfig(
          tokenProvider: StubTokenProvider(),
          onRefresh: refresh,
          onAuthFailure: (_, __) async => ended++,
        ),
      );
      await expectLater(
          client.get<dynamic>('/me'), throwsA(isA<AuthException>()));
      expect(ended, 1);
    }
  });
}

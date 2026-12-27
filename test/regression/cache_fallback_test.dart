import 'dart:async';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:dio/dio.dart' show InterceptorsWrapper;
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

/// When the cache may stand in for the network, end to end.
///
/// The fallback answered **every** error. A `403` after a right was withdrawn,
/// a `404` after a deletion, a `401` whose refresh had failed, a request its
/// caller had cancelled: all came back as a `200` carrying the old body, so no
/// `on ForbiddenException` ever ran. Every existing test failed the network
/// with `connectionError`, the one case where answering is right.
///
/// Each case runs on both paths: with deduplication (the default), where the
/// request is executed inside `onRequest`, and without it, where the failure
/// travels the error chain.
void main() {
  ApiClient clientWith(
    HttpClientAdapter adapter, {
    required bool deduplicate,
    CacheStrategy strategy = CacheStrategy.networkFirst,
    Duration ttl = const Duration(minutes: 5),
    AuthConfig? authConfig,
    ResponseValidator? responseValidator,
    List<Interceptor> interceptors = const [],
  }) =>
      ApiClientFactory.create(
        baseUrl: 'https://api.test',
        httpClientAdapter: adapter,
        authConfig: authConfig,
        responseValidator: responseValidator,
        interceptors: interceptors,
        cacheConfig: CacheConfig(
          strategy: strategy,
          defaultTtl: ttl,
          enableDeduplication: deduplicate,
        ),
      );

  /// Answers `200` once, then [status].
  ScriptedAdapter okThenStatus(int status) => ScriptedAdapter(
        (options, i) => i == 0
            ? jsonResponse({'v': 'old'}, 200)
            : jsonResponse({'message': 'no'}, status),
      );

  /// Claims JSON, and is cut short.
  ResponseBody garbled(int status) =>
      textResponse('{"v":', status, contentType: 'application/json');

  /// Answers `200` once, then [status] with JSON that does not parse.
  ScriptedAdapter okThenGarbled(int status) => ScriptedAdapter((options, i) =>
      i == 0 ? jsonResponse({'v': 'old'}, 200) : garbled(status));

  /// Answers `200` once, then fails with [failure].
  ScriptedAdapter okThenThrow(Object Function(RequestOptions) failure) =>
      ScriptedAdapter((options, i) {
        if (i == 0) return jsonResponse({'v': 'old'}, 200);
        throw failure(options);
      });

  for (final deduplicate in [true, false]) {
    group(deduplicate ? 'deduplicated path' : 'direct path', () {
      final expected = <int, TypeMatcher<Object>>{
        400: isA<ClientException>(),
        401: isA<UnauthorizedException>(),
        403: isA<ForbiddenException>(),
        404: isA<NotFoundException>(),
        410: isA<ClientException>(),
        429: isA<TooManyRequestsException>(),
      };
      expected.forEach((status, type) {
        test('a $status reaches the caller, stored entry or not', () async {
          final client =
              clientWith(okThenStatus(status), deduplicate: deduplicate);
          await client.get<dynamic>('/me');

          await expectLater(client.get<dynamic>('/me'), throwsA(type));
        });
      });

      for (final status in [500, 503]) {
        test('a $status is answered from the cache', () async {
          final client =
              clientWith(okThenStatus(status), deduplicate: deduplicate);
          await client.get<dynamic>('/me');

          final response = await client.get<dynamic>('/me');

          expect(response.isFromCache, isTrue);
          expect(bodyOf(response)['v'], 'old');
        });
      }

      test('a 200 that cannot be read is answered from the cache', () async {
        final client = clientWith(okThenGarbled(200), deduplicate: deduplicate);
        await client.get<dynamic>('/me');

        final response = await client.get<dynamic>('/me');

        expect(response.isFromCache, isTrue);
        expect(bodyOf(response)['v'], 'old');
      });

      test('with nothing stored, it reaches the caller', () async {
        final client = clientWith(ScriptedAdapter((options, i) => garbled(200)),
            deduplicate: deduplicate);

        await expectLater(
          client.get<dynamic>('/me'),
          throwsA(isA<ParsingException>()
              .having((e) => e.statusCode, 'statusCode', 200)),
        );
      });

      test('a 404 that cannot be read is still a 404', () async {
        final client = clientWith(okThenGarbled(404), deduplicate: deduplicate);
        await client.get<dynamic>('/me');

        await expectLater(
            client.get<dynamic>('/me'), throwsA(isA<NotFoundException>()));
      });

      test('a 401 whose refresh is refused reaches the caller', () async {
        final failures = <Object?>[];
        final client = clientWith(
          okThenStatus(401),
          deduplicate: deduplicate,
          authConfig: AuthConfig(
            tokenProvider: StubTokenProvider(),
            refreshEndpoint: '/auth/refresh',
            onTokenRefreshed: (_) async {},
            onAuthFailure: (_, error) async => failures.add(error),
          ),
        );
        await client.get<dynamic>('/me');

        await expectLater(
          client.get<dynamic>('/me'),
          throwsA(isA<AuthException>()),
        );
        expect(failures, hasLength(1));
      });

      test('a 401 whose refresh finds no network is answered from the cache',
          () async {
        final adapter = ScriptedAdapter((options, i) {
          if (options.path == '/auth/refresh') {
            throw DioException(
              requestOptions: options,
              type: DioExceptionType.connectionError,
              message: 'offline',
            );
          }
          return i == 0
              ? jsonResponse({'v': 'old'}, 200)
              : jsonResponse({'message': 'expired'}, 401);
        });
        final client = clientWith(
          adapter,
          deduplicate: deduplicate,
          authConfig: AuthConfig(
            tokenProvider: StubTokenProvider(),
            refreshEndpoint: '/auth/refresh',
            onTokenRefreshed: (_) async {},
          ),
        );
        await client.get<dynamic>('/me');

        expect((await client.get<dynamic>('/me')).isFromCache, isTrue);
      });

      test('a body refused by responseValidator is not replaced', () async {
        final client = clientWith(
          ScriptedAdapter((options, i) => jsonResponse({'ok': i == 0}, 200)),
          deduplicate: deduplicate,
          responseValidator: (response) => bodyOf(response)['ok'] == true
              ? null
              : const ApiException(message: 'refused'),
        );
        await client.get<dynamic>('/me');

        await expectLater(
          client.get<dynamic>('/me'),
          throwsA(
            isA<ApiException>().having((e) => e.message, 'message', 'refused'),
          ),
        );
      });

      final transport = <String, Object Function(RequestOptions)>{
        for (final type in [
          DioExceptionType.connectionError,
          DioExceptionType.connectionTimeout,
          DioExceptionType.sendTimeout,
          DioExceptionType.receiveTimeout,
        ])
          type.name: (options) =>
              DioException(requestOptions: options, type: type),
        // What dio leaves untyped: the connection dies while the request is on
        // the wire, after the socket was opened.
        'a socket reset mid-request': (_) =>
            const io.SocketException('Connection reset by peer'),
        'an http error mid-request': (_) =>
            const io.HttpException('Connection closed'),
        'an error nobody recognises': (options) =>
            DioException(requestOptions: options, error: StateError('offline')),
      };
      transport.forEach((name, failure) {
        test('$name is still answered from the cache', () async {
          final client =
              clientWith(okThenThrow(failure), deduplicate: deduplicate);
          await client.get<dynamic>('/me');

          final response = await client.get<dynamic>('/me');

          expect(response.isFromCache, isTrue);
          expect(bodyOf(response)['v'], 'old');
        });
      });

      // A connectivity check of the app, which knows it is offline before dio
      // does. What it rejects with says whether anybody answered.
      for (final (what, refusal, isAnswered)
          in <(String, DioException Function(RequestOptions), bool)>[
        (
          'without a response',
          (options) => DioException(requestOptions: options, error: 'offline'),
          true
        ),
        (
          'with a 403',
          (options) => DioException(
                requestOptions: options,
                response:
                    Response<dynamic>(requestOptions: options, statusCode: 403),
                error: 'refused',
              ),
          false
        ),
      ]) {
        test(
            'an interceptor rejecting $what is '
            '${isAnswered ? '' : 'not '}answered from the cache', () async {
          var isRejecting = false;
          final client = clientWith(
            ScriptedAdapter((options, i) => jsonResponse({'v': 'old'}, 200)),
            deduplicate: deduplicate,
            interceptors: [
              InterceptorsWrapper(onRequest: (options, handler) {
                if (isRejecting) {
                  handler.reject(refusal(options), true);
                } else {
                  handler.next(options);
                }
              }),
            ],
          );
          await client.get<dynamic>('/me');
          isRejecting = true;

          final second = client.get<dynamic>('/me');

          if (isAnswered) {
            expect((await second).isFromCache, isTrue);
          } else {
            await expectLater(second, throwsA(isA<ApiException>()));
          }
        });
      }

      // The inner request of the deduplicated path passes through the error
      // chain, where the fallback answers it; the outer one then stored that
      // answer as if the network had given it, with a TTL of its own.
      for (final (failure, adapter) in [
        (
          'offline',
          () => okThenThrow((options) => DioException(
                requestOptions: options,
                type: DioExceptionType.connectionError,
              ))
        ),
        ('on an unreadable 200', () => okThenGarbled(200)),
      ]) {
        test('serving an expired entry $failure does not make it fresh',
            () async {
          final storage = InMemoryCacheStorage();
          final client = ApiClientFactory.create(
            baseUrl: 'https://api.test',
            httpClientAdapter: adapter(),
            cacheConfig: CacheConfig(
              storage: storage,
              enableDeduplication: deduplicate,
            ),
          );
          await client.get<dynamic>('/me');
          final key = (await storage.keys()).single;
          final expired =
              (await storage.get(key))!.copyWith(expiresAt: DateTime.utc(2020));
          await storage.set(key, expired);

          final first = await client.get<dynamic>('/me');
          final second = await client.get<dynamic>('/me');

          expect(first.isStale, isTrue);
          expect(second.isStale, isTrue,
              reason: 'nothing has confirmed this body since it expired');
          expect((await storage.get(key))!.expiresAt, expired.expiresAt);
        });
      }

      test('a cancelled request is not answered from the cache', () async {
        final adapter = _GatedAdapter();
        final client = clientWith(adapter, deduplicate: deduplicate);
        adapter.gate.complete();
        await client.get<dynamic>('/me');

        adapter
          ..gate = Completer<void>()
          ..reached = Completer<void>();
        final token = CancelToken();
        final inFlight = client.get<dynamic>('/me', cancelToken: token);
        await adapter.reached.future;
        token.cancel('screen closed');

        await expectLater(
          inFlight,
          throwsA(
            isA<ApiException>()
                .having((e) => e.message, 'message', 'Request cancelled'),
          ),
        );
        adapter.gate.complete();
      });
    });
  }

  test('httpCacheAware follows the same rule', () async {
    Future<Response<dynamic>> second(int status) async {
      final client = clientWith(
        status == 200 ? okThenGarbled(status) : okThenStatus(status),
        deduplicate: true,
        strategy: CacheStrategy.httpCacheAware,
        ttl: Duration.zero,
      );
      await client.get<dynamic>('/me');
      return client.get<dynamic>('/me');
    }

    await expectLater(second(403), throwsA(isA<ForbiddenException>()));
    expect((await second(503)).isFromCache, isTrue);
    final unreadable = await second(200);
    expect(unreadable.isFromCache, isTrue);
    expect(unreadable.isStale, isTrue);
  });

  // The caller has its stale answer already: nothing is thrown, and the entry
  // waits for the next revalidation.
  test('cacheFirst keeps its entry when the revalidation cannot be read',
      () async {
    final adapter = okThenGarbled(200);
    final client = clientWith(
      adapter,
      deduplicate: true,
      strategy: CacheStrategy.cacheFirst,
      ttl: Duration.zero,
    );
    await client.get<dynamic>('/me');

    for (var i = 0; i < 2; i++) {
      final response = await client.get<dynamic>('/me');
      await pumpEventQueue();
      expect(response.isStale, isTrue);
      expect(bodyOf(response)['v'], 'old');
    }
    expect(adapter.callCount, 3, reason: 'each stale read tried again');
  });
}

/// Holds each request until [gate] opens, and says when one has arrived.
class _GatedAdapter implements HttpClientAdapter {
  Completer<void> gate = Completer<void>();
  Completer<void> reached = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (!reached.isCompleted) reached.complete();
    await gate.future;
    return jsonResponse({'v': 'old'}, 200);
  }

  @override
  void close({bool force = false}) {}
}

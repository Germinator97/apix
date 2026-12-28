import 'package:apix/apix.dart';
import 'package:dio/dio.dart' show BaseOptions, Dio, HttpClientAdapter;
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';
import 'redirect_harness.dart';

/// Which credentials follow a redirect to another server: none.
///
/// Both servers are real, on loopback, and so is the client under dio.
void main() {
  late LocalServer a;
  late LocalServer b;

  setUp(() async {
    a = await LocalServer.start();
    b = await LocalServer.start();
  });

  /// A client on server A; [trustOnlyA] is the strictest `trustedHosts`.
  ApiClient clientOnA({
    String headerName = 'Authorization',
    bool trustOnlyA = false,
    Map<String, dynamic> headers = const {},
    Map<String, String>? refreshHeaders,
    Future<void> Function()? onAuthFailure,
    String? baseUrl,
    HttpClientAdapter? adapter,
  }) =>
      redirectClient(
        baseUrl ?? a.origin,
        headerName: headerName,
        headers: headers,
        trustedHosts: trustOnlyA ? ['127.0.0.1:${a.port}'] : null,
        refreshHeaders: refreshHeaders,
        onAuthFailure: onAuthFailure,
        adapter: adapter,
      );

  /// That [header] left with [sent] and did not reach the other server.
  ///
  /// The first three expectations are about the instrument: the credential was
  /// sent, the redirect was followed, and [arrived] shows the headers it got.
  void expectKept(
    String header,
    String secret, {
    required Received sent,
    required List<Received> arrived,
  }) {
    final name = header.toLowerCase();
    expect(sent.names, contains(name), reason: 'never sent: nothing to leak');
    expect(arrived, hasLength(1), reason: 'the redirect was not followed');
    expect(arrived.single.names, contains('x-trace'),
        reason: 'the instrument sees no header');
    final other = arrived.single;
    expect(
      (name: other.names.contains(name), value: other.carries(secret)),
      (name: false, value: false),
      reason: '$header reached the other server',
    );
  }

  void redirectToB(int status, {String from = '/start'}) {
    a.answer = (r) => r.path == from ? (status, '${b.origin}/end') : null;
  }

  group('instrument', () {
    test('B sees an ordinary header through a redirect', () async {
      redirectToB(302);
      expect(await statusOf(clientOnA().get<dynamic>('/start')), 200);
      expect(b.seen.single.path, '/end');
      expect(b.seen.single.names, contains('x-trace'));
    });

    test('to the same server, every credential arrives', () async {
      a.answer = (r) => r.path == '/start' ? (302, '${a.origin}/end') : null;
      for (final headerName in ['Authorization', 'X-Session']) {
        a.seen.clear();
        final client = clientOnA(
            headerName: headerName, headers: {'X-Api-Key': syntheticApiKey});
        await client.get<dynamic>('/start');
        expect(a.seen.map((r) => r.path), ['/start', '/end']);
        expect(a.seen.last.names,
            containsAll(<String>[headerName.toLowerCase(), 'x-api-key']));
        expect(a.seen.last.carries(syntheticToken), isTrue);
        expect(a.seen.last.carries(syntheticApiKey), isTrue);
      }
    });
  });

  for (final trustOnlyA in [false, true]) {
    group(trustOnlyA ? 'trustedHosts: A only' : 'trustedHosts: unset', () {
      test('Authorization stays home (control)', () async {
        redirectToB(302);
        await clientOnA(trustOnlyA: trustOnlyA).get<dynamic>('/start');
        expectKept('Authorization', syntheticToken,
            sent: a.seen.single, arrived: b.seen);
      });

      for (final status in [301, 302, 303, 307, 308]) {
        test('AuthConfig.headerName stays home, GET $status', () async {
          redirectToB(status);
          await clientOnA(headerName: 'X-Session', trustOnlyA: trustOnlyA)
              .get<dynamic>('/start');
          expectKept('X-Session', syntheticToken,
              sent: a.seen.single, arrived: b.seen);
        });

        test('a default header of the app stays home, GET $status', () async {
          redirectToB(status);
          await clientOnA(
            headers: {'X-Api-Key': syntheticApiKey},
            trustOnlyA: trustOnlyA,
          ).get<dynamic>('/start');
          expectKept('X-Api-Key', syntheticApiKey,
              sent: a.seen.single, arrived: b.seen);
        });
      }

      test('Authorization stays home, POST 303 (control)', () async {
        redirectToB(303);
        await clientOnA(trustOnlyA: trustOnlyA)
            .post<dynamic>('/start', data: {'k': 'v'});
        expect(b.seen.single.method, 'GET');
        expectKept('Authorization', syntheticToken,
            sent: a.seen.single, arrived: b.seen);
      });

      test('AuthConfig.headerName stays home, POST 303', () async {
        redirectToB(303);
        await clientOnA(headerName: 'X-Session', trustOnlyA: trustOnlyA)
            .post<dynamic>('/start', data: {'k': 'v'});
        expect(b.seen.single.method, 'GET');
        expectKept('X-Session', syntheticToken,
            sent: a.seen.single, arrived: b.seen);
      });

      test('a default header of the app stays home, POST 303', () async {
        redirectToB(303);
        await clientOnA(
          headers: {'X-Api-Key': syntheticApiKey},
          trustOnlyA: trustOnlyA,
        ).post<dynamic>('/start', data: {'k': 'v'});
        expectKept('X-Api-Key', syntheticApiKey,
            sent: a.seen.single, arrived: b.seen);
      });

      test('refreshHeaders stay home, refresh answered 303', () async {
        var isFirst = true;
        a.answer = (r) {
          if (r.path == '/auth/refresh') return (303, '${b.origin}/end');
          final status = isFirst ? 401 : 200;
          isFirst = false;
          return (status, null);
        };
        await clientOnA(
          refreshHeaders: {'X-Refresh-Key': syntheticRefreshKey},
          trustOnlyA: trustOnlyA,
        ).get<dynamic>('/me');

        final refresh = a.seen.singleWhere((r) => r.path == '/auth/refresh');
        expect(refresh.carries(syntheticRefreshToken), isTrue);
        // The body does not follow: a 303 turns the POST into a bare GET.
        expect(b.seen.single.method, 'GET');
        expect(b.seen.single.carries(syntheticRefreshToken), isFalse);
        expectKept('X-Refresh-Key', syntheticRefreshKey,
            sent: refresh, arrived: b.seen);
      });
    });
  }

  group('another name, same port', () {
    // localhost and 127.0.0.1 are one server here, and two hosts by name.
    Future<Received> followed(String headerName) async {
      a.answer = (r) =>
          r.path == '/start' ? (302, 'http://localhost:${a.port}/end') : null;
      await clientOnA(headerName: headerName).get<dynamic>('/start');
      expect(a.seen.map((r) => r.path), ['/start', '/end']);
      expect(a.seen.last.host, 'localhost:${a.port}');
      return a.seen.last;
    }

    test('Authorization stays home (control)', () async {
      final arrived = await followed('Authorization');
      expectKept('Authorization', syntheticToken,
          sent: a.seen.first, arrived: [arrived]);
    });

    test('AuthConfig.headerName stays home', () async {
      final arrived = await followed('X-Session');
      expectKept('X-Session', syntheticToken,
          sent: a.seen.first, arrived: [arrived]);
    });
  });

  group('related domains, same scheme and port', () {
    HttpClientAdapter named(String hostOfA) =>
        adapterTo((uri) => uri.host == hostOfA ? a.port : b.port);

    for (final (relation, from, to) in [
      ('subdomain', 'api.example.test', 'cdn.api.example.test'),
      ('parent domain', 'api.example.test', 'example.test'),
      ('unrelated domain', 'api.example.test', 'other.test'),
    ]) {
      for (final headerName in ['Authorization', 'X-Session']) {
        test('$headerName stays home, redirected to a $relation', () async {
          a.answer = (_) => (302, 'http://$to/end');
          await clientOnA(
            headerName: headerName,
            baseUrl: 'http://$from',
            trustOnlyA: true,
            adapter: named(from),
          ).get<dynamic>('/start');
          expect(a.seen.single.host, from);
          expect(b.seen.single.host, to);
          expectKept(headerName, syntheticToken,
              sent: a.seen.single, arrived: b.seen);
        });
      }
    }
  });

  // What apix leaves as dart:io and dio have it.
  group('unchanged', () {
    test('POST is only followed on 303, PUT, PATCH and DELETE never', () async {
      final client = clientOnA(headerName: 'X-Session');
      for (final status in [301, 302, 307, 308]) {
        redirectToB(status);
        expect(await statusOf(client.post<dynamic>('/start')), status);
      }
      redirectToB(303);
      expect(await statusOf(client.put<dynamic>('/start')), 303);
      expect(await statusOf(client.patch<dynamic>('/start')), 303);
      expect(await statusOf(client.delete<dynamic>('/start')), 303);
      expect(a.seen, hasLength(7));
      expect(b.seen, isEmpty);
    });

    test('followRedirects: false keeps it home, and the 302 is an error',
        () async {
      redirectToB(302);
      final client = clientOnA(headerName: 'X-Session');
      client.dio.options.followRedirects = false;
      await expectLater(
        client.get<dynamic>('/start'),
        throwsA(isA<HttpException>()
            .having((e) => e.statusCode, 'statusCode', 302)),
      );
      expect(a.seen, hasLength(1));
      expect(b.seen, isEmpty);
    });

    for (final (status, follow) in [(303, false), (307, true)]) {
      test(
          'a refresh answered $status and not followed ends the session '
          '(followRedirects: $follow)', () async {
        a.answer = (r) => r.path == '/auth/refresh'
            ? (status, '${b.origin}/end')
            : (401, null);
        var signOuts = 0;
        final client = clientOnA(onAuthFailure: () async => signOuts++);
        client.dio.options.followRedirects = follow;
        await statusOf(client.get<dynamic>('/me'));
        expect(a.seen.map((r) => r.path), ['/me', '/auth/refresh']);
        expect(b.seen, isEmpty);
        expect(signOuts, 1);
      });
    }
  });

  // A server the token did not follow to answers 401 more often than before,
  // and none of those says anything about the token.
  group('a 401 at the end of a redirect', () {
    for (final trustOnlyA in [false, true]) {
      test(
          'from another server starts no refresh '
          '(${trustOnlyA ? 'trustedHosts: A only' : 'trustedHosts: unset'})',
          () async {
        var signOuts = 0;
        redirectToB(302);
        b.answer = (_) => (401, null);
        await expectLater(
          clientOnA(
            trustOnlyA: trustOnlyA,
            onAuthFailure: () async => signOuts++,
          ).get<dynamic>('/start'),
          throwsA(
              allOf(isA<UnauthorizedException>(), isNot(isA<AuthException>()))),
        );
        expect(a.seen.map((r) => r.path), ['/start']);
        expect(b.seen, hasLength(1));
        expect(signOuts, 0);
      });
    }

    test('from the first server, reached again without the token, neither',
        () async {
      a.answer = (r) => switch (r.path) {
            '/start' => (302, '${b.origin}/middle'),
            _ => (401, null),
          };
      b.answer = (_) => (302, '${a.origin}/end');
      expect(await statusOf(clientOnA().get<dynamic>('/start')), 401);
      expect(a.seen.map((r) => r.path), ['/start', '/end']);
    });

    /// `/start` leads to `/end`, which answers 401 until the token is renewed.
    ({StubTokenProvider tokens, Future<void> Function(Object?) renew})
        expiredOnA(LocalServer answering) {
      const renewed = 'synthetic-renewed-token';
      final tokens = StubTokenProvider(
        accessToken: syntheticToken,
        refreshToken: syntheticRefreshToken,
      );
      (int, String?)? end(Received r) =>
          r.path == '/end' && !r.carries(renewed) ? (401, null) : null;
      final to = identical(answering, a) ? '/end' : 'http://files.test/end';
      a.answer = (r) => r.path == '/start' ? (302, to) : end(r);
      b.answer = end;
      return (
        tokens: tokens,
        renew: (_) async => tokens.accessToken = renewed,
      );
    }

    test('from the same server, by a relative address, refreshes and replays',
        () async {
      final session = expiredOnA(a);
      final client = redirectClient(
        a.origin,
        trustedHosts: const [],
        tokens: session.tokens,
        onTokenRefreshed: session.renew,
      );
      expect(await statusOf(client.get<dynamic>('/start')), 200);
      expect(a.seen.map((r) => r.path),
          ['/start', '/end', '/auth/refresh', '/start', '/end']);
    });

    // Without the adapter apix installs, the locations come from dart:io, as
    // the server wrote them.
    test('the same with an AuthInterceptor on a dio of the app', () async {
      final session = expiredOnA(a);
      final dio = Dio(BaseOptions(baseUrl: a.origin));
      addTearDown(() => dio.close(force: true));
      dio.interceptors.add(AuthInterceptor(
        AuthConfig(
          tokenProvider: session.tokens,
          trustedHosts: const [],
          refreshEndpoint: '/auth/refresh',
          onTokenRefreshed: session.renew,
        ),
        dio,
      ));
      expect((await dio.get<dynamic>('/start')).statusCode, 200);
      expect(a.seen.map((r) => r.path),
          ['/start', '/end', '/auth/refresh', '/start', '/end']);
    });

    test('from a listed host refreshes and replays', () async {
      final session = expiredOnA(b);
      final client = redirectClient(
        'http://api.example.test',
        trustedHosts: const ['files.test'],
        tokens: session.tokens,
        onTokenRefreshed: session.renew,
        adapter: adapterTo((uri) => uri.host == 'files.test' ? b.port : a.port),
      );
      expect(await statusOf(client.get<dynamic>('/start')), 200);
      expect(a.seen.map((r) => r.path), ['/start', '/auth/refresh', '/start']);
      expect(b.seen.map((r) => r.path), ['/end', '/end']);
    });
  });
}

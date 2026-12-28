import 'dart:async';
import 'dart:io' show HttpOverrides, RedirectException, Socket, X509Certificate;
import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:dio/io.dart' show IOHttpClientAdapter;
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';
import 'redirect_harness.dart';

/// How apix follows a redirect, now that it does so itself for a request that
/// carries a credential: as dart:io did, but for what it leaves behind.
void main() {
  late LocalServer a;
  late LocalServer b;

  // One `testWidgets` below is enough for flutter_test to answer 400 to every
  // request of the file, in place of the servers.
  setUpAll(() => HttpOverrides.global = null);

  setUp(() async {
    a = await LocalServer.start();
    b = await LocalServer.start();
  });

  /// Answers [routes] on [server]: a path, and where it redirects.
  void redirect(LocalServer server, Map<String, String> routes,
      {int status = 302}) {
    server.answer = (r) {
      final to = routes[r.path];
      return to == null ? null : (status, to);
    };
  }

  Set<String> credentialsOf(Received request) => request.names.intersection({
        'authorization',
        'x-session',
        'x-api-key',
        'x-refresh-key',
        'cookie',
        'proxy-authorization',
      });

  group('chains', () {
    const appHeaders = {
      'X-Api-Key': syntheticApiKey,
      'Cookie': 'session=synthetic-cookie',
      'Proxy-Authorization': 'Basic synthetic-proxy',
    };

    test('A to A to B: kept, then left behind', () async {
      redirect(a, {'/start': '/middle', '/middle': '${b.origin}/end'});
      await redirectClient(a.origin,
              headerName: 'X-Session', headers: appHeaders)
          .get<dynamic>('/start');

      expect(a.seen.map((r) => r.path), ['/start', '/middle']);
      for (final request in a.seen) {
        expect(credentialsOf(request),
            {'x-session', 'x-api-key', 'cookie', 'proxy-authorization'});
      }
      expect(credentialsOf(b.seen.single), isEmpty);
      expect(b.seen.single.names, contains('x-trace'));
    });

    test('A to B to B: what B did not get, its own redirect does not bring',
        () async {
      redirect(a, {'/start': '${b.origin}/middle'});
      redirect(b, {'/middle': '/end'});
      await redirectClient(a.origin,
              headerName: 'X-Session', headers: appHeaders)
          .get<dynamic>('/start');

      expect(b.seen.map((r) => r.path), ['/middle', '/end']);
      for (final request in b.seen) {
        expect(credentialsOf(request), isEmpty);
        expect(request.names, contains('x-trace'));
      }
    });

    test('A to B to A: what was left behind does not come back', () async {
      redirect(a, {'/start': '${b.origin}/middle'});
      redirect(b, {'/middle': '${a.origin}/end'});
      await redirectClient(a.origin,
              headerName: 'X-Session', headers: appHeaders)
          .get<dynamic>('/start');

      expect(a.seen.map((r) => r.path), ['/start', '/end']);
      expect(credentialsOf(b.seen.single), isEmpty);
      expect(credentialsOf(a.seen.last), isEmpty);
      expect(a.seen.last.names, contains('x-trace'));
    });

    for (final headerName in ['Authorization', 'X-Session']) {
      for (final (relation, to) in [
        ('host', 'files.test'),
        ('subdomain', 'cdn.api.example.test'),
      ]) {
        test('$headerName follows to a listed $relation, the cookie does not',
            () async {
          redirect(a, {'/start': 'http://$to/end'});
          await redirectClient(
            'http://api.example.test',
            headerName: headerName,
            headers: appHeaders,
            trustedHosts: [to],
            adapter: adapterTo((uri) => uri.host == to ? b.port : a.port),
          ).get<dynamic>('/start');

          expect(b.seen.single.host, to);
          expect(credentialsOf(b.seen.single),
              {headerName.toLowerCase(), 'x-api-key'});
          expect(b.seen.single.carries(syntheticToken), isTrue);
        });
      }
    }

    test('refreshHeaders follow to a listed host', () async {
      a.answer = (r) => r.path == '/auth/refresh'
          ? (303, 'http://files.test/end')
          : (a.seen.length == 1 ? 401 : 200, null);
      await redirectClient(
        'http://api.example.test',
        trustedHosts: ['files.test'],
        refreshHeaders: {'X-Refresh-Key': syntheticRefreshKey},
        adapter: adapterTo((uri) => uri.host == 'files.test' ? b.port : a.port),
      ).get<dynamic>('/me');
      expect(credentialsOf(b.seen.single), {'x-refresh-key'});
    });
  });

  group('http and https on one host', () {
    IOHttpClientAdapter byScheme() =>
        adapterTo((uri) => uri.isScheme('https') ? b.port : a.port);

    const headers = {
      'X-Api-Key': syntheticApiKey,
      'Cookie': 'session=synthetic-cookie',
      'Proxy-Authorization': 'Basic synthetic-proxy',
    };

    /// No list, and lists that do not name the host of the API.
    const lists = <List<String>?>[
      null,
      [],
      ['files.example.test'],
    ];
    const listed = ['api.example.test'];

    for (final headerName in ['Authorization', 'X-Session']) {
      /// What the second server receives, by a redirect from one origin to
      /// another of the other scheme.
      Future<Set<String>> arriving(String from, String to,
          {List<String>? trustedHosts}) async {
        final (first, second) = from.startsWith('https') ? (b, a) : (a, b);
        redirect(first, {'/start': '$to/start'});
        final client = redirectClient(
          from,
          headerName: headerName,
          headers: headers,
          trustedHosts: trustedHosts,
          adapter: byScheme(),
        );
        expect(await statusOf(client.get<dynamic>('/start')), 200);
        expect(first.seen.single.carries(syntheticToken), isTrue);
        expect(second.seen.single.names, contains('x-trace'));
        return credentialsOf(second.seen.single);
      }

      for (final trusted in [...lists, listed]) {
        test('$headerName follows to https, trustedHosts: $trusted', () async {
          expect(
            await arriving(
                'http://api.example.test', 'https://api.example.test',
                trustedHosts: trusted),
            {headerName.toLowerCase(), 'x-api-key'},
          );
        });

        for (final port in ['', ':8443']) {
          test(
              '$headerName never follows from https$port to http$port, '
              'trustedHosts: $trusted', () async {
            expect(
              await arriving('https://api.example.test$port',
                  'http://api.example.test$port',
                  trustedHosts: trusted),
              isEmpty,
            );
          });
        }
      }

      for (final (from, to) in [
        ('http://api.example.test', 'https://other.test'),
        ('http://api.example.test', 'https://www.api.example.test'),
        ('http://api.example.test', 'https://api.example.test:8443'),
        ('http://api.example.test:8080', 'https://api.example.test'),
      ]) {
        for (final trusted in lists) {
          test('$headerName stays, $from to $to, trustedHosts: $trusted',
              () async {
            expect(await arriving(from, to, trustedHosts: trusted), isEmpty);
          });
        }
      }
    }

    for (final trusted in lists) {
      test('refreshHeaders follow to https, trustedHosts: $trusted', () async {
        a.answer = (r) => r.path == '/auth/refresh'
            ? (303, 'https://api.example.test/end')
            : (a.seen.length == 1 ? 401 : 200, null);
        final client = redirectClient(
          'http://api.example.test',
          trustedHosts: trusted,
          refreshHeaders: {'X-Refresh-Key': syntheticRefreshKey},
          adapter: byScheme(),
        );
        expect(await statusOf(client.get<dynamic>('/start')), 200);
        expect(credentialsOf(b.seen.single), {'x-refresh-key'});
      });

      test('a 401 from https refreshes and replays, trustedHosts: $trusted',
          () async {
        const renewed = 'synthetic-renewed-token';
        final tokens = StubTokenProvider(
          accessToken: syntheticToken,
          refreshToken: syntheticRefreshToken,
        );
        redirect(a, {'/start': 'https://api.example.test/start'});
        b.answer = (r) => r.carries(renewed) ? null : (401, null);
        final client = redirectClient(
          'http://api.example.test',
          trustedHosts: trusted,
          tokens: tokens,
          onTokenRefreshed: (_) async => tokens.accessToken = renewed,
          adapter: byScheme(),
        );
        expect(await statusOf(client.get<dynamic>('/start')), 200);
        expect(
            a.seen.map((r) => r.path), ['/start', '/auth/refresh', '/start']);
        expect(b.seen, hasLength(2));
        expect(b.seen.first.carries(syntheticToken), isTrue);
      });
    }
  });

  group('the request that follows', () {
    test('goes to the exact address the server named', () async {
      // `RequestOptions.uri` appends the query parameters to the path: carried
      // along, they would break a signed address, and tell B what A was asked.
      for (final target in ['/end?signature=a%2Fb&expires=1', '/end']) {
        b.seen.clear();
        redirect(a, {'/start': '${b.origin}$target'});
        await redirectClient(a.origin).get<dynamic>(
          '/start',
          queryParameters: {'page': '1', 'nss': 'synthetic'},
        );
        expect(b.seen.single.uri.toString(), target);
      }
      expect(
          a.seen.first.uri.queryParameters, {'page': '1', 'nss': 'synthetic'});
    });

    test('resolves a relative address, and reports it whole', () async {
      redirect(a, {'/v1/start': 'middle?x=1', '/v1/middle': '../end'});
      final response = await redirectClient(a.origin).get<dynamic>('/v1/start');

      expect(a.seen.map((r) => r.uri.toString()),
          ['/v1/start', '/v1/middle?x=1', '/end']);
      expect(response.isRedirect, isTrue);
      expect(response.realUri.toString(), '${a.origin}/end');
      expect(response.redirects.map((r) => (r.statusCode, r.method)),
          [(302, 'GET'), (302, 'GET')]);
      expect(response.requestOptions.path, '/v1/start');
      expect(response.data, <String, dynamic>{});
    });

    test('is a GET without the body, after a POST answered 303', () async {
      final client = redirectClient(a.origin);
      redirect(a, {'/start': '${b.origin}/end'}, status: 303);
      await client.post<dynamic>('/start', data: {'k': 'v'});
      expect(a.seen.single.body, '{"k":"v"}');
      final followed = b.seen.single;
      expect(followed.method, 'GET');
      expect(followed.body, isEmpty);

      // As any GET from this client, whichever way dart:io writes that.
      await client.get<dynamic>('${b.origin}/plain');
      for (final header in ['content-length', 'transfer-encoding']) {
        expect(followed.headers[header], b.seen.last.headers[header],
            reason: header);
      }
    });

    test('is still a HEAD after a HEAD', () async {
      for (final status in [302, 303]) {
        b.seen.clear();
        redirect(a, {'/start': '${b.origin}/end'}, status: status);
        await redirectClient(a.origin).dio.head<dynamic>('/start');
        expect(b.seen.single.method, 'HEAD');
      }
    });

    // dart:io writes these three itself, and keeps its own on a redirect.
    test('has the Host, User-Agent and Accept-Encoding dart:io gives it',
        () async {
      redirect(a, {'/start': '${b.origin}/end'});
      await redirectClient(a.origin, headers: {
        'User-Agent': 'synthetic-app/1.0',
        'Accept-Encoding': 'identity',
        'Host': 'synthetic.test',
      }).get<dynamic>('/start');

      final sent = a.seen.single.headers;
      expect(sent['user-agent'], 'synthetic-app/1.0');
      expect(sent['host'], startsWith('synthetic.test'));
      final followed = b.seen.single.headers;
      expect(followed['user-agent'], startsWith('Dart/'));
      expect(followed['accept-encoding'], 'gzip');
      expect(followed['host'], '127.0.0.1:${b.port}');
    });
  });

  group('a redirect that leads nowhere fails as it did', () {
    for (final (name, status, location, cause) in [
      ('no Location', 302, null, isA<RedirectException>()),
      ('another scheme', 302, 'ftp://127.0.0.1/end', isA<ArgumentError>()),
      ('no host', 302, 'http:///end', isA<ArgumentError>()),
      ('an unreadable one', 302, 'http://[', isA<FormatException>()),
    ]) {
      test(name, () async {
        a.answer = (_) => (status, location);
        await expectLater(
          redirectClient(a.origin).get<dynamic>('/start'),
          throwsA(isA<ApiException>()
              .having((e) => e.originalError, 'originalError', cause)),
        );
        expect(a.seen, hasLength(1));
      });
    }

    test('a loop', () async {
      redirect(a, {'/start': '/start'});
      await expectLater(
        redirectClient(a.origin).get<dynamic>('/start'),
        throwsA(isA<ApiException>().having(
            (e) => e.originalError, 'originalError', isA<RedirectException>())),
      );
      expect(a.seen, hasLength(2));
    });

    for (final (maxRedirects, requests) in [(null, 6), (2, 3), (0, 1)]) {
      test('more than ${maxRedirects ?? 'the default 5'} redirects', () async {
        a.answer = (r) => (302, '${r.path}x');
        await expectLater(
          redirectClient(a.origin).get<dynamic>(
            '/start',
            options: Options(maxRedirects: maxRedirects),
          ),
          throwsA(isA<ApiException>().having((e) => e.originalError,
              'originalError', isA<RedirectException>())),
        );
        expect(a.seen, hasLength(requests));
      });
    }

    test('a refresh caught in a loop keeps the session', () async {
      a.answer = (r) => switch (r.path) {
            '/auth/refresh' => (303, '/loop'),
            '/loop' => (302, '/loop'),
            _ => (401, null),
          };
      var signOuts = 0;
      final client =
          redirectClient(a.origin, onAuthFailure: () async => signOuts++);
      await expectLater(
        client.get<dynamic>('/me'),
        throwsA(isA<ApiException>().having(
            (e) => e.originalError, 'originalError', isA<RedirectException>())),
      );
      expect(a.seen.map((r) => r.path), ['/me', '/auth/refresh', '/loop']);
      expect(signOuts, 0);
    });
  });

  group('cancelling', () {
    /// Never answers, and says when the request is there.
    Future<void> hang(LocalServer server) {
      final arrived = Completer<void>();
      server.handle = (_, __) async {
        arrived.complete();
        return true;
      };
      return arrived.future;
    }

    Future<void> expectCancelled(Future<Response<dynamic>> call) =>
        expectLater(call, throwsA(isA<CancelledException>()));

    test('while the first server is thinking', () async {
      final arrived = hang(a);
      final token = CancelToken();
      final call =
          redirectClient(a.origin).get<dynamic>('/start', cancelToken: token);
      final cancelled = expectCancelled(call);
      await arrived;
      token.cancel();
      await cancelled;
      expect(b.seen, isEmpty);
    });

    test('between two requests, the next one is not sent', () async {
      final token = CancelToken();
      final adapter = ScriptedAdapter((options, i) => ResponseBody(
            Stream.fromFuture(Future(() {
              token.cancel();
              return Uint8List(0);
            })),
            302,
            headers: {
              'location': ['https://other.test/end'],
            },
          ));
      await expectCancelled(
        redirectClient('https://api.test', adapter: adapter)
            .get<dynamic>('/start', cancelToken: token),
      );
      await pumpEventQueue();
      expect(adapter.callCount, 1);
    });

    test('while the second server is thinking', () async {
      redirect(a, {'/start': '${b.origin}/end'});
      final arrived = hang(b);
      final token = CancelToken();
      final cancelled = expectCancelled(
          redirectClient(a.origin).get<dynamic>('/start', cancelToken: token));
      await arrived;
      token.cancel();
      await cancelled;
    });

    test('while the last body is coming', () async {
      redirect(a, {'/start': '${b.origin}/end'});
      final started = Completer<void>();
      b.handle = (_, request) async {
        request.response
          ..contentLength = 100
          ..write('partial');
        await request.response.flush();
        started.complete();
        return true;
      };
      final token = CancelToken();
      final cancelled = expectCancelled(
          redirectClient(a.origin).get<dynamic>('/start', cancelToken: token));
      await started.future;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      token.cancel();
      await cancelled;
    });

    test('during a redirect whose body never ends, lets go of it', () async {
      final adapter = _EndlessRedirect();
      final token = CancelToken();
      final cancelled = expectCancelled(redirectClient('https://api.test',
              adapter: adapter, receiveTimeout: Duration.zero)
          .get<dynamic>('/start', cancelToken: token));
      await pumpEventQueue();
      expect(adapter.isRead, isTrue);
      token.cancel();
      await cancelled;
      await pumpEventQueue();
      expect(adapter.isDropped, isTrue);
      expect(adapter.calls, 1);
    });

    // In fake time, where a timer still pending fails the test by itself.
    testWidgets('leaves no timer behind', (tester) async {
      final token = CancelToken();
      final adapter = _NeverAnswersTheSecond();
      Object? error;
      unawaited(redirectClient('https://api.test', adapter: adapter)
          .get<dynamic>('/start', cancelToken: token)
          .then<void>((_) {}, onError: (Object e) => error = e));
      await tester.pump(const Duration(milliseconds: 1));
      expect(adapter.calls, 2, reason: 'the second request is not under way');

      token.cancel();
      await tester.pump(const Duration(milliseconds: 1));
      expect(error, isA<CancelledException>());
    });
  });

  group('receiveTimeout', () {
    const limit = Duration(milliseconds: 600);

    Future<void> expectTimeout(Future<Response<dynamic>> call) => expectLater(
          call,
          throwsA(isA<TimeoutException>()
              .having((e) => e.duration, 'duration', limit)
              .having(
                  (e) => (e.originalError! as DioException).requestOptions,
                  'request',
                  isA<RequestOptions>()
                      .having((r) => r.path, 'path', '/start'))),
        );

    test('covers the chain, not each request of it', () async {
      a.delay = const Duration(milliseconds: 350);
      redirect(a, {'/start': '/middle', '/middle': '${b.origin}/end'});
      await expectTimeout(redirectClient(a.origin, receiveTimeout: limit)
          .get<dynamic>('/start'));
      expect(b.seen, isEmpty);
    });

    test('leaves alone a chain that keeps within it', () async {
      a.delay = const Duration(milliseconds: 50);
      redirect(a, {'/start': '/middle', '/middle': '${b.origin}/end'});
      expect(
        await statusOf(
            redirectClient(a.origin, receiveTimeout: const Duration(seconds: 5))
                .get<dynamic>('/start')),
        200,
      );
    });

    test('covers a redirect whose body never ends', () async {
      a.handle = (_, request) async {
        request.response
          ..statusCode = 302
          ..contentLength = 100
          ..headers.set('location', '${b.origin}/end')
          ..write('partial');
        await request.response.flush();
        return true;
      };
      await expectTimeout(redirectClient(a.origin, receiveTimeout: limit)
          .get<dynamic>('/start'));
      expect(b.seen, isEmpty);
    });

    test('lets go of that body', () async {
      final adapter = _EndlessRedirect();
      await expectTimeout(redirectClient('https://api.test',
              adapter: adapter, receiveTimeout: limit)
          .get<dynamic>('/start'));
      expect(adapter.isDropped, isTrue);
    });

    test('does not count the time spent sending the body', () async {
      redirect(a, {'/start': '${b.origin}/end'}, status: 303);
      final body = Stream<List<int>>.periodic(
          const Duration(milliseconds: 300), (i) => [i]).take(3);
      expect(
        await statusOf(redirectClient(a.origin, receiveTimeout: limit)
            .post<dynamic>('/start', data: body)),
        200,
      );
      expect(b.seen, hasLength(1));
    });

    // dio 5.4 raises this one from the adapter's own stream, about the copy of
    // the request the adapter was given.
    // By hand: with dio 5.4 the adapter itself never ends the wait for a body
    // that stops half-way, redirected or not.
    test('on the last body, is about the request the app made', () async {
      await expectTimeout(redirectClient('https://api.test',
              receiveTimeout: limit, adapter: _TimesOutOnTheLastBody())
          .get<dynamic>('/start'));
    });
  });

  group('one call', () {
    test('is one request to every observer', () async {
      redirect(a, {'/start': '/middle', '/middle': '${b.origin}/end'});
      final metrics = <RequestMetrics>[];
      final logged = <LogEntry>[];
      final requests = <RequestOptions>[];
      await redirectClient(
        a.origin,
        metricsConfig: MetricsConfig(onMetrics: metrics.add),
        loggerConfig: LoggerConfig(logHandler: logged.add),
        interceptors: [_Recorder(requests)],
      ).get<dynamic>('/start');

      expect(a.seen.length + b.seen.length, 3);
      expect(metrics.map((m) => m.path), ['/start']);
      expect(requests, hasLength(1));
      expect(logged.map((entry) => entry.url).toSet(), hasLength(1));
    });

    test('retried after the second server fails, starts over with the token',
        () async {
      redirect(a, {'/start': '${b.origin}/end'});
      b.handle = (_, request) async {
        if (b.seen.length > 1) return false;
        final Socket socket =
            await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return true;
      };
      final metrics = <RequestMetrics>[];
      final requests = <RequestOptions>[];
      final status = await statusOf(redirectClient(
        a.origin,
        headerName: 'X-Session',
        retryConfig:
            const RetryConfig(baseDelayMs: 1, retryOnConnectionError: true),
        metricsConfig: MetricsConfig(onMetrics: metrics.add),
        interceptors: [_Recorder(requests)],
      ).get<dynamic>('/start', queryParameters: {'page': '1'}));

      expect(status, 200);
      expect(a.seen.map((r) => r.uri.toString()),
          ['/start?page=1', '/start?page=1']);
      expect(a.seen.every((r) => r.carries(syntheticToken)), isTrue);
      expect(b.seen, hasLength(2));
      expect(b.seen.any((r) => r.carries(syntheticToken)), isFalse);
      expect(metrics.map((m) => m.path), ['/start']);
      expect(identical(requests.first, requests.last), isTrue);
    });

    test('leaves the request of the app as it was', () async {
      redirect(a, {'/start': '${b.origin}/end'});
      final requests = <RequestOptions>[];
      final response = await redirectClient(a.origin,
          headerName: 'X-Session',
          interceptors: [_Recorder(requests)]).get<dynamic>('/start');

      final request = requests.single;
      expect(identical(response.requestOptions, request), isTrue);
      expect(request.headers.containsKey('X-Session'), isTrue);
      expect(request.followRedirects, isTrue);
      expect(request.uri.toString(), '${a.origin}/start');
    });
  });

  // The other half: nothing changes where there is nothing to protect.
  group('left to the HTTP client', () {
    Future<void> expectUntouched(
      ApiClient Function(HttpClientAdapter adapter, Interceptor recorder)
          create, {
      Options? options,
    }) async {
      final adapter = ScriptedAdapter((_, __) => jsonResponse({}, 200));
      final requests = <RequestOptions>[];
      await create(adapter, _Recorder(requests))
          .get<dynamic>('/start', options: options);
      expect(identical(adapter.seen.single, requests.single), isTrue);
    }

    test('a request without a credential', () async {
      await expectUntouched((adapter, recorder) => ApiClientFactory.create(
            baseUrl: 'https://api.test',
            headers: traceHeader,
            httpClientAdapter: adapter,
            interceptors: [recorder],
          ));
    });

    test('a request sent before anyone signed in', () async {
      await expectUntouched((adapter, recorder) => redirectClient(
            'https://api.test',
            tokens: StubTokenProvider(accessToken: null),
            adapter: adapter,
            interceptors: [recorder],
          ));
    });

    test('a request that is not to be followed', () async {
      await expectUntouched(
        (adapter, recorder) => redirectClient('https://api.test',
            adapter: adapter, interceptors: [recorder]),
        options: Options(followRedirects: false),
      );
    });

    test('and dart:io follows it as before', () async {
      redirect(a, {'/start': '/middle', '/middle': '${b.origin}/end'});
      final client =
          ApiClientFactory.create(baseUrl: a.origin, headers: traceHeader);
      addTearDown(() => client.close(force: true));
      final response = await client.get<dynamic>('/start');
      expect(b.seen.single.names, contains('x-trace'));
      // Relative, as only dart:io leaves it.
      expect(response.redirects.first.location.toString(), '/middle');
    });
  });

  group('the adapter', () {
    test('by default can still be configured as an IOHttpClientAdapter',
        () async {
      redirect(a, {'/start': '${b.origin}/end'});
      final client = redirectClient(a.origin, headerName: 'X-Session');
      final checked = <int>[];
      (client.dio.httpClientAdapter as IOHttpClientAdapter)
          .validateCertificate = (X509Certificate? _, String __, int port) {
        checked.add(port);
        return true;
      };
      await client.get<dynamic>('/start');

      // At each server, where dart:io only had the last one checked.
      expect(checked, [a.port, b.port]);
      expect(credentialsOf(b.seen.single), isEmpty);
    });

    test('by default refuses a second server its certificate check refuses',
        () async {
      redirect(a, {'/start': '${b.origin}/end'});
      final client = redirectClient(a.origin);
      (client.dio.httpClientAdapter as IOHttpClientAdapter)
              .validateCertificate =
          (X509Certificate? _, String __, int port) => port == a.port;
      await expectLater(
        client.get<dynamic>('/start'),
        throwsA(isA<NetworkException>()),
      );
    });

    test('given by the app is closed with the client', () {
      final adapter = _Closable();
      ApiClientFactory.create(
              baseUrl: 'https://api.test', httpClientAdapter: adapter)
          .close(force: true);
      expect(adapter.closedWithForce, isTrue);
    });

    test('given by the app has its redirects followed', () async {
      final adapter = ScriptedAdapter((options, i) => i == 0
          ? jsonResponse({}, 302,
              headers: {
                'Location': ['https://other.test/end'],
              })
          : jsonResponse({'from': options.uri.host}, 200));
      final response = await redirectClient('https://api.test',
              headerName: 'X-Session', adapter: adapter)
          .get<dynamic>('/start');

      expect(bodyOf(response), {'from': 'other.test'});
      expect(adapter.seen.map((r) => r.followRedirects), [false, false]);
      expect(adapter.seen.last.headers.containsKey('x-session'), isFalse);
    });

    test('lets go of the last answer, and has its notes passed on', () async {
      // dio only closes an answer from 5.5 on: what it does without a redirect
      // is what it has to do after one.
      Future<(bool, Object?)> endOf({required bool redirected}) async {
        final last = _Answer(404)..extra['note'] = 'kept';
        final adapter = ScriptedAdapter((_, i) => redirected && i == 0
            ? jsonResponse({}, 302,
                headers: {
                  'location': ['/end'],
                })
            : last);
        try {
          await redirectClient('https://api.test', adapter: adapter)
              .dio
              .get<dynamic>('/start',
                  options: Options(receiveDataWhenStatusError: false));
        } on DioException catch (e) {
          return (last.isClosed, e.response?.extra['note']);
        }
        fail('a 404 is an error');
      }

      final direct = await endOf(redirected: false);
      expect(direct.$2, 'kept');
      expect(await endOf(redirected: true), direct);
    });
  });
}

/// Keeps what reaches the end of the interceptor chain.
class _Recorder extends Interceptor {
  _Recorder(this.requests);

  final List<RequestOptions> requests;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    requests.add(options);
    handler.next(options);
  }
}

/// Redirects once, then neither answers nor listens to a cancellation.
class _NeverAnswersTheSecond implements HttpClientAdapter {
  int calls = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    calls++;
    if (calls > 1) return Completer<ResponseBody>().future;
    return Future.value(ResponseBody.fromString('', 302, headers: {
      'location': ['/end'],
    }));
  }

  @override
  void close({bool force = false}) {}
}

/// Redirects once, then runs out of time while the body is coming, and says so
/// about the request it was given, as dio's adapter does.
class _TimesOutOnTheLastBody implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.path == '/start') {
      return ResponseBody.fromString('', 302, headers: {
        'location': ['/end'],
      });
    }
    return ResponseBody(
      Stream.error(DioException.receiveTimeout(
        timeout: options.receiveTimeout!,
        requestOptions: options,
      )),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Redirects with a body that is never finished.
class _EndlessRedirect implements HttpClientAdapter {
  int calls = 0;
  bool isRead = false;
  bool isDropped = false;

  // Its listener is what the tests are about; nothing is left open after them.
  // ignore: close_sinks
  late final _body = StreamController<Uint8List>(
    onListen: () => isRead = true,
    onCancel: () => isDropped = true,
  );

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    return ResponseBody(_body.stream, 302, headers: {
      'location': ['/end'],
    });
  }

  @override
  void close({bool force = false}) {}
}

class _Closable extends ScriptedAdapter {
  _Closable() : super((_, __) => jsonResponse({}, 200));

  bool? closedWithForce;

  @override
  void close({bool force = false}) => closedWithForce = force;
}

class _Answer extends ResponseBody {
  _Answer(int status) : super(const Stream.empty(), status);

  bool isClosed = false;

  // dio 5.4 has no such method to override.
  // ignore: annotate_overrides
  void close() => isClosed = true;
}

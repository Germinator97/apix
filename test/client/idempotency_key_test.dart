import 'dart:io';

import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

const _header = 'Idempotency-Key';
const _key = 'synthetic-key-0001';

/// `Options.withIdempotencyKey` and `ApiClient.generateIdempotencyKey`.
void main() {
  const retry = RetryConfig(maxAttempts: 2, baseDelayMs: 1, maxDelayMs: 1);

  ({ApiClient client, ScriptedAdapter adapter}) wire(
    int Function(RequestOptions options, int call) status, {
    AuthConfig? authConfig,
    DeduplicationConfig? deduplicationConfig,
  }) {
    final adapter = ScriptedAdapter((options, call) => jsonResponse({
          'data': {'call': call}
        }, status(options, call)));
    return (
      client: ApiClientFactory.create(
        baseUrl: 'https://api.test',
        retryConfig: retry,
        authConfig: authConfig,
        deduplicationConfig: deduplicationConfig,
        httpClientAdapter: adapter,
      ),
      adapter: adapter,
    );
  }

  List<Object?> keysSent(ScriptedAdapter adapter) =>
      [for (final request in adapter.seen) request.headers[_header]];

  group('withIdempotencyKey', () {
    test('sends the key, on the raw and on the typed methods', () async {
      final w = wire((_, __) => 200);
      final options = Options().withIdempotencyKey(_key);
      Object? decode(Map<String, dynamic> json) => json['call'];

      await w.client.post<dynamic>('/a', data: {'n': 1}, options: options);
      await w.client.patch<dynamic>('/a', data: {'n': 1}, options: options);
      await w.client.delete<dynamic>('/a', options: options);
      await w.client
          .postAndDecodeData('/a', {'n': 1}, decode, options: options);
      await w.client.putAndDecodeData('/a', {'n': 1}, decode, options: options);

      expect(w.adapter.seen.map((r) => r.method),
          ['POST', 'PATCH', 'DELETE', 'POST', 'PUT']);
      expect(keysSent(w.adapter), List.filled(5, _key));
    });

    test('sends no header when it is not called', () async {
      final w = wire((_, __) => 200);

      await w.client.post<dynamic>('/a', data: {'n': 1});
      await w.client.post<dynamic>('/a', data: {'n': 1}, options: Options());

      for (final request in w.adapter.seen) {
        expect(request.headers.containsKey(_header), isFalse);
      }
    });

    test('keeps every other option, and leaves the original alone', () {
      final original = Options(
        method: 'POST',
        contentType: 'application/json',
        responseType: ResponseType.bytes,
        receiveTimeout: const Duration(seconds: 7),
        headers: {'X-Trace': 't-1'},
        extra: {forceRetryKey: true},
      );

      final copy = original.withIdempotencyKey(_key);

      expect(copy.method, 'POST');
      expect(copy.contentType, 'application/json');
      expect(copy.responseType, ResponseType.bytes);
      expect(copy.receiveTimeout, const Duration(seconds: 7));
      expect(copy.extra, {forceRetryKey: true});
      expect(copy.headers, {'X-Trace': 't-1', _header: _key});
      expect(original.headers, {'X-Trace': 't-1'});
    });

    test('replaces a key already there, whatever its case', () async {
      // On the wire, through dart:io: that is where two spellings of one name
      // would become two values.
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = <List<String>?>[];
      server.listen((request) async {
        received.add(request.headers[_header]);
        await request.drain<void>();
        await request.response.close();
      });
      final client = ApiClientFactory.create(
        baseUrl: 'http://${server.address.address}:${server.port}',
        headers: {'IDEMPOTENCY-KEY': 'from-the-client'},
      );
      addTearDown(() => client.dio.close(force: true));

      final options = Options(headers: {'idempotency-key': 'by-hand'})
          .withIdempotencyKey(_key);
      await client.post<dynamic>('/a', options: options);

      // One entry; dio keeps the spelling that was there first.
      expect(options.headers, hasLength(1));
      expect(options.headers?[_header], _key);
      expect(received, [
        [_key]
      ]);
    });

    test('refuses a key that cannot travel, without quoting it', () {
      const unusable = {
        'empty': '',
        'blank': '   ',
        'line break': 'secret-part\nX-Admin: 1',
        'trailing line break': 'secret-part\n',
        'carriage return': 'secret-part\r',
        'not ASCII': 'secret-part-é',
        'control character': 'secret-part\u0000',
      };

      unusable.forEach((what, key) {
        expect(
          () => Options().withIdempotencyKey(key),
          throwsA(isA<ArgumentError>().having(
            (e) => e.toString(),
            'message',
            allOf(contains('idempotency key'), isNot(contains('secret-part'))),
          )),
          reason: what,
        );
      });
    });
  });

  group('across attempts', () {
    test('a PUT is retried with the same key', () async {
      final w = wire((_, call) => call < 2 ? 503 : 200);

      await w.client.put<dynamic>('/a',
          data: {'n': 1}, options: Options().withIdempotencyKey(_key));

      expect(keysSent(w.adapter), [_key, _key, _key]);
    });

    test('a POST with forceRetryKey is retried with the same key', () async {
      final w = wire((_, call) => call < 2 ? 503 : 200);

      await w.client.post<dynamic>(
        '/a',
        data: {'n': 1},
        options: Options(extra: {forceRetryKey: true}).withIdempotencyKey(_key),
      );

      expect(keysSent(w.adapter), [_key, _key, _key]);
    });

    test('a POST with a key alone is sent once', () async {
      // The key says a replay would be safe; it does not ask for one.
      expect(retry.shouldRetryMethod('POST'), isFalse);
      final w = wire((_, __) => 503);

      await expectLater(
        w.client.post<dynamic>('/a',
            data: {'n': 1}, options: Options().withIdempotencyKey(_key)),
        throwsA(isA<ServerException>()),
      );

      expect(keysSent(w.adapter), [_key]);
    });

    test('the replay after a token refresh carries the same key', () async {
      final tokens = StubTokenProvider();
      final w = wire(
        (options, call) => options.path == '/a' && call == 0 ? 401 : 200,
        authConfig: AuthConfig(
          tokenProvider: tokens,
          refreshEndpoint: '/auth/refresh',
          onTokenRefreshed: (_) => tokens.saveTokens('token-B', 'ref-B'),
        ),
      );

      await w.client.post<dynamic>('/a',
          data: {'n': 1}, options: Options().withIdempotencyKey(_key));

      final writes = w.adapter.seen.where((r) => r.path == '/a').toList();
      expect(writes.map((r) => r.headers[_header]), [_key, _key]);
      expect(tokens.saved, [('token-B', 'ref-B')]);
    });
  });

  group('with deduplication extended to POST', () {
    Future<List<Object?>> twoAtOnce(DeduplicationConfig config) async {
      final w = wire((_, __) => 200, deduplicationConfig: config);
      await Future.wait([
        for (final key in ['key-1', 'key-2'])
          w.client.post<dynamic>('/a',
              data: {'n': 1}, options: Options().withIdempotencyKey(key)),
      ]);
      return keysSent(w.adapter);
    }

    // What the README warns about.
    test('two keys on the same body are one request', () async {
      expect(
        await twoAtOnce(const DeduplicationConfig(methods: ['GET', 'POST'])),
        ['key-1'],
      );
    });

    // And the way out it gives.
    test('they are two once the key is in varyHeaders', () async {
      expect(
        await twoAtOnce(const DeduplicationConfig(
          methods: ['GET', 'POST'],
          varyHeaders: ['Authorization', _header],
        )),
        unorderedEquals(<String>['key-1', 'key-2']),
      );
    });
  });

  group('in the log and the error tracker', () {
    Future<({String log, String tracker})> observed(
        [List<String>? redactedHeaders]) async {
      final logged = <Object?>[];
      final tracked = <Object?>[];
      final client = ApiClientFactory.create(
        baseUrl: 'https://api.test',
        httpClientAdapter: ScriptedAdapter((_, __) => jsonResponse({}, 500)),
        loggerConfig: LoggerConfig(
          logHandler: (entry) => logged.add(entry.headers),
        ).copyWith(redactedHeaders: redactedHeaders),
        errorTrackingConfig: ErrorTrackingConfig(
          onError: (e, {stackTrace, extra, tags}) async => tracked.add(extra),
        ).copyWith(redactedHeaders: redactedHeaders),
      );
      await expectLater(
        client.post<dynamic>('/a', options: Options().withIdempotencyKey(_key)),
        throwsA(isA<ServerException>()),
      );
      return (log: logged.join(' | '), tracker: tracked.join(' | '));
    }

    // What the README says of the default.
    test('the key is in clear by default', () async {
      final seen = await observed();

      expect(seen.log, contains('$_header: $_key'));
      expect(seen.tracker, contains('$_header: $_key'));
    });

    // And the list it gives to withhold it.
    test('redactedHeaders withholds it, along with the default list', () async {
      final seen =
          await observed([...const LoggerConfig().redactedHeaders, _header]);

      for (final text in [seen.log, seen.tracker]) {
        expect(text, contains('$_header: [REDACTED]'));
        expect(text, isNot(contains(_key)));
      }
      expect(const LoggerConfig().redactedHeaders, contains('Authorization'));
      expect(const ErrorTrackingConfig().redactedHeaders,
          const LoggerConfig().redactedHeaders);
    });
  });

  group('generateIdempotencyKey', () {
    test('is a UUID v4, different each time', () {
      final keys = {
        for (var i = 0; i < 500; i++) ApiClient.generateIdempotencyKey(),
      };

      expect(keys, hasLength(500));
      final v4 = RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
      expect(keys.where((key) => !v4.hasMatch(key)), isEmpty);
    });

    test('is accepted as a key', () {
      final key = ApiClient.generateIdempotencyKey();
      expect(Options().withIdempotencyKey(key).headers, {_header: key});
    });
  });
}

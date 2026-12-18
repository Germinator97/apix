import 'dart:async';
import 'dart:convert';

import 'package:apix/apix.dart';
import 'package:apix/src/observability/trace_lifecycle_record.dart';
import 'package:apix/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

/// What a request leaves in a **real** Sentry hub, under both trace lifecycles.
///
/// `tracing_interceptor_test` proves the interceptor's own logic against a fake
/// span starter, and that is exactly why it could not see this: sentry_flutter
/// 10 made `SentryTraceLifecycle.stream` the default, and in that mode
/// `Sentry.getSpan()` is null and `startChild` does nothing. The default span
/// starter kept compiling and kept returning null — every network span gone,
/// no error, no log. Only a hub that actually records spans can say whether
/// one was produced, so this file starts one and reads what it would send.
///
/// The three cases are the three places a request can find itself in:
///
/// * a static transaction is bound to the scope — the pre-10 world;
/// * a streamed span is active — a screen, a `Sentry.startSpan` callback;
/// * nothing is active — app start, a background refresh.
void main() {
  late List<SentrySpanV2> streamed;
  late List<SentryTransaction> transactions;
  late List<SentryEvent> events;

  // Streamed spans that ended, and those that reached beforeSendSpan. The
  // two differ for a while: see [captured].
  var ended = 0;
  var delivered = 0;

  void countStreamedSpans(SentryOptions options) {
    // `@internal`, but the only signal Sentry raises synchronously when a
    // span ends, before the asynchronous capture that leads to
    // beforeSendSpan.
    // ignore: invalid_use_of_internal_member
    options.lifecycleRegistry.registerCallback<OnSpanEndV2>((event) {
      if (event.span is RecordingSentrySpanV2) ended++;
    });
    options.beforeSendSpan = (span, hint) {
      delivered++;
      streamed.add(span);
    };
  }

  /// Waits until every streamed span that ended has reached beforeSendSpan.
  ///
  /// The capture is asynchronous, and on Linux it reads `/proc/meminfo` in a
  /// subprocess before calling beforeSendSpan: in the CI image that took 61
  /// to 545 event-loop turns, where `pumpEventQueue()` waits 20. On macOS the
  /// read is skipped and the span arrives on the first turn, which is why the
  /// fixed wait held there and failed on Linux, a different test each run.
  /// So this waits for the deliveries themselves; the deadline only turns a
  /// capture that never arrives into a failure that says so.
  Future<void> captured() async {
    final watch = Stopwatch()..start();
    while (delivered < ended) {
      if (watch.elapsed > const Duration(seconds: 10)) {
        fail('$ended streamed spans ended, only $delivered reached '
            'beforeSendSpan after ${watch.elapsed}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  Future<void> initSentry(SentryTraceLifecycle lifecycle) => Sentry.init(
        (options) {
          options.dsn = 'https://public@example.test/1';
          options.transport = _DiscardingTransport();
          options.tracesSampleRate = 1.0;
          options.traceLifecycle = lifecycle;
          countStreamedSpans(options);
          options.beforeSendTransaction = (transaction, hint) {
            transactions.add(transaction);
            return null;
          };
          options.beforeSend = (event, hint) {
            events.add(event);
            return null;
          };
        },
      );

  ApiClient client({ErrorTrackingConfig? errorTrackingConfig}) =>
      ApiClientFactory.create(
        baseUrl: 'https://api.test',
        // The default starter, the one every app gets: a fake here would
        // measure the fake.
        tracingConfig: const TracingConfig(),
        errorTrackingConfig: errorTrackingConfig,
        httpClientAdapter: _JsonAdapter(),
      );

  setUp(() {
    streamed = [];
    transactions = [];
    events = [];
    ended = 0;
    delivered = 0;
  });

  tearDown(() => Sentry.close());

  Iterable<SentrySpanV2> httpSpans() => streamed.where(
        (s) => s.attributes['sentry.op']?.value == 'http.client',
      );

  group('static lifecycle', () {
    test('a request inside a transaction becomes its child span', () async {
      await initSentry(SentryTraceLifecycle.static);

      final transaction =
          Sentry.startTransaction('screen', 'ui.load', bindToScope: true);
      await client().get<dynamic>('/users/42');
      await transaction.finish();
      await pumpEventQueue();

      final spans = transactions.single.spans
          .where((s) => s.context.operation == 'http.client')
          .toList();
      expect(spans, hasLength(1),
          reason: 'one request, one span under the transaction');
      expect(spans.single.context.description, 'GET /users/42');
      expect(spans.single.data['http.response.status_code'], 200);
      expect(spans.single.status, const SpanStatus.ok());
    });
  });

  group('static lifecycle, no transaction bound', () {
    // What Sentry's SDK logs about itself; `@internal`, but the only place
    // the unsupported-API warning lands, and it is what this group measures.
    late List<String> sdkLog;

    setUp(() async {
      await initSentry(SentryTraceLifecycle.static);
      sdkLog = [];
      // ignore: invalid_use_of_internal_member
      SentryInternalLogger.configure(
        isEnabled: true,
        logOutput: ({
          required name,
          required level,
          required message,
          error,
          stackTrace,
        }) =>
            sdkLog.add(message),
      );
    });

    tearDown(() {
      // ignore: invalid_use_of_internal_member
      SentryInternalLogger.configure(isEnabled: false);
      TraceLifecycleRecord.configured = null;
    });

    Iterable<String> unsupportedWarnings() =>
        sdkLog.where((m) => m.contains('span creation is not supported'));

    test('under SentrySetup, nothing is traced and nothing is logged',
        () async {
      // The same path SentrySetup.init takes, with the lifecycle chosen the
      // way an app chooses it: in configureOptions.
      SentrySetup.configureForTesting(
        SentryFlutterOptions(),
        SentrySetupOptions(
          dsn: 'https://public@example.test/1',
          environment: 'production',
          configureOptions: (o) =>
              o.traceLifecycle = SentryTraceLifecycle.static,
        ),
      );
      // configureForTesting turns the SDK's own debug log on or off; the
      // capture above has to survive it.
      // ignore: invalid_use_of_internal_member
      SentryInternalLogger.configure(isEnabled: true);

      await client().get<dynamic>('/users/42');
      await client().get<dynamic>('/users/42');
      await pumpEventQueue();

      expect(httpSpans(), isEmpty);
      expect(transactions, isEmpty);
      expect(unsupportedWarnings(), isEmpty,
          reason: 'as in 5.x: no transaction, no span — and no call to the '
              'streaming API, which only logs that it is unsupported here');
    });

    test('the log above can see that warning', () async {
      // The instrument's proof: with the lifecycle unknown to apix — Sentry
      // initialised directly — the streaming API is asked, and says so.
      TraceLifecycleRecord.configured = null;

      await client().get<dynamic>('/users/42');
      await pumpEventQueue();

      expect(httpSpans(), isEmpty);
      expect(unsupportedWarnings(), hasLength(1));
    });
  });

  group('stream lifecycle — the sentry_flutter 10 default', () {
    test('a request under an active span becomes its child', () async {
      await initSentry(SentryTraceLifecycle.stream);

      late SentrySpanV2 screen;
      await Sentry.startSpan('screen', (span) async {
        screen = span;
        await client().get<dynamic>('/users/42');
      });
      await captured();

      final spans = httpSpans().toList();
      expect(spans, hasLength(1),
          reason: 'startChild is a no-op in stream mode: a starter still '
              'relying on it produces nothing here, silently');
      final span = spans.single;
      expect(span.name, 'GET /users/42');
      expect(span.parentSpan?.spanId, screen.spanId,
          reason: 'parented to the span the request ran under');
      expect(span.attributes['http.request.method']?.value, 'GET');
      expect(span.attributes['url.path']?.value, '/users/42');
      expect(span.attributes['http.response.status_code']?.value, 200);
      expect(span.status, SentrySpanStatusV2.ok);
      expect(span.isEnded, isTrue);
    });

    test('with no active span, a request is a root span of its own', () async {
      await initSentry(SentryTraceLifecycle.stream);

      await client().get<dynamic>('/users/42');
      await captured();

      final spans = httpSpans().toList();
      expect(spans, hasLength(1),
          reason: 'a sampled request outside any screen is still traced');
      expect(spans.single.parentSpan, isNull);
      expect(spans.single.name, 'GET /users/42');
    });

    test('under SentrySetup, a request is still traced', () async {
      // The case of every app on the apix default: SentrySetup records the
      // stream lifecycle, and the static-mode shortcut must not fire.
      SentrySetup.configureForTesting(
        SentryFlutterOptions(),
        const SentrySetupOptions(
          dsn: 'https://public@example.test/1',
          environment: 'production',
        ),
      );
      addTearDown(() => TraceLifecycleRecord.configured = null);
      expect(TraceLifecycleRecord.configured, SentryTraceLifecycle.stream);
      await initSentry(SentryTraceLifecycle.stream);

      await client().get<dynamic>('/users/42');
      await captured();

      expect(httpSpans(), hasLength(1));
    });

    test('a failed status marks the span as an error', () async {
      await initSentry(SentryTraceLifecycle.stream);

      await expectLater(
        client().get<dynamic>('/missing'),
        throwsA(isA<ApiException>()),
      );
      await captured();

      final span = httpSpans().single;
      expect(span.attributes['http.response.status_code']?.value, 404);
      expect(span.status, SentrySpanStatusV2.error);
    });

    // A request that ends without a response has no status code to map, and
    // a streamed span is `ok` until told otherwise: timeouts, dropped
    // connections and cancellations all landed in Sentry as successes, so the
    // failure rate it showed ignored every transport failure.
    group('a request that never got a response is an error', () {
      Future<SentrySpanV2> spanOf(Future<Object?> request) async {
        await expectLater(request, throwsA(isA<ApiException>()));
        await captured();
        final span = httpSpans().single;
        expect(span.isEnded, isTrue);
        expect(span.attributes['http.response.status_code'], isNull,
            reason: 'there was no response, so no code to report');
        return span;
      }

      test('a timeout', () async {
        await initSentry(SentryTraceLifecycle.stream);

        final span = await spanOf(client().get<dynamic>('/timeout'));

        expect(span.status, SentrySpanStatusV2.error);
      });

      test('a dropped connection', () async {
        await initSentry(SentryTraceLifecycle.stream);

        final span = await spanOf(client().get<dynamic>('/offline'));

        expect(span.status, SentrySpanStatusV2.error);
      });

      test('a cancellation', () async {
        await initSentry(SentryTraceLifecycle.stream);

        // The streamed status has only `ok` and `error`: a cancelled request
        // did not succeed, so it is an error, like the other two.
        final token = CancelToken();
        final request = client().get<dynamic>('/hang', cancelToken: token);
        await pumpEventQueue();
        token.cancel('the screen went away');

        final span = await spanOf(request);

        expect(span.status, SentrySpanStatusV2.error);
      });
    });

    test('nothing is traced when tracesSampleRate is 0', () async {
      await Sentry.init((options) {
        options.dsn = 'https://public@example.test/1';
        options.transport = _DiscardingTransport();
        options.tracesSampleRate = 0.0;
        countStreamedSpans(options);
      });

      await client().get<dynamic>('/users/42');
      await captured();

      expect(httpSpans(), isEmpty,
          reason: 'the root span is subject to sampling like any other');
    });

    test('without Sentry, the default starter opens no span at all', () {
      // Sentry hands back a no-op span when it cannot create one; the starter
      // turns that into null, so the interceptor skips the request rather
      // than carry a span that records nothing.
      expect(
        TracingConfig.defaultSpanStarter('http.client', 'GET /users/42'),
        isNull,
      );
    });
  });

  group('breadcrumbs', () {
    test('SentrySetup.addBreadcrumbFromMap lands each request on the scope',
        () async {
      await initSentry(SentryTraceLifecycle.stream);

      await client(
        errorTrackingConfig: const ErrorTrackingConfig(
          onBreadcrumb: SentrySetup.addBreadcrumbFromMap,
        ),
      ).get<dynamic>('/users/42');
      await Sentry.captureMessage('probe');
      await pumpEventQueue();

      final messages = events.single.breadcrumbs
              ?.where((b) => b.category == 'http')
              .map((b) => b.message)
              .toList() ??
          const [];
      expect(messages, [
        'GET https://api.test/users/42',
        'GET https://api.test/users/42 [200]',
      ]);
    });
  });
}

class _DiscardingTransport implements Transport {
  @override
  Future<SentryId?> send(SentryEnvelope envelope) async =>
      const SentryId.empty();
}

/// `200` with a JSON body, except on `/missing`, which answers `404`, and on
/// three paths that never answer: `/timeout` times out, `/offline` loses the
/// connection, `/hang` waits until the request is cancelled.
class _JsonAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<dynamic>? cancelFuture,
  ) async {
    switch (options.uri.path) {
      case '/timeout':
        throw DioException.receiveTimeout(
          timeout: const Duration(seconds: 30),
          requestOptions: options,
        );
      case '/offline':
        throw DioException.connectionError(
          requestOptions: options,
          reason: 'Connection reset by peer',
        );
      case '/hang':
        // Dio settles a cancelled request itself, racing this future against
        // the token; it is never meant to complete.
        await Completer<void>().future;
    }
    final missing = options.uri.path == '/missing';
    return ResponseBody.fromBytes(
      utf8.encode(jsonEncode({'value': 'ok'})),
      missing ? 404 : 200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

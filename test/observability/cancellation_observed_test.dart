import 'dart:async';
import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// What a cancellation leaves behind in the metrics and the traces.
///
/// The error dio raises for it names the last request built with the token,
/// whichever request it is delivered to.
void main() {
  _Watched wire(String deduplication, {HttpClientAdapter? adapter}) {
    final metrics = <RequestMetrics>[];
    final breadcrumbs = <RequestBreadcrumb>[];
    final spans = <_Span>[];
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      deduplicationConfig:
          deduplication == 'standalone' ? const DeduplicationConfig() : null,
      cacheConfig: deduplication == 'cache' ? CacheConfig() : null,
      metricsConfig:
          MetricsConfig(onMetrics: metrics.add, onBreadcrumb: breadcrumbs.add),
      tracingConfig: TracingConfig(startSpan: (operation, description) {
        spans.add(_Span());
        return spans.last;
      }),
      httpClientAdapter: adapter ?? _SilentAdapter(),
    );
    return (
      client: client,
      metrics: metrics,
      breadcrumbs: breadcrumbs,
      spans: spans,
      inFlight: () => client.dio.interceptors
          .whereType<MetricsInterceptor>()
          .single
          .inFlightCount,
    );
  }

  Future<void> settle(Future<Object?> call) =>
      call.then<void>((_) {}, onError: (Object _) {});

  for (final deduplication in ['none', 'standalone', 'cache']) {
    test('a cancelled request is measured once (deduplication: $deduplication)',
        () async {
      final w = wire(deduplication);
      final token = CancelToken();
      final call = settle(w.client.get<dynamic>('/x', cancelToken: token));
      await pumpEventQueue();
      expect(w.inFlight(), 1);

      token.cancel();
      await call;
      await pumpEventQueue();

      expect(w.metrics, hasLength(1));
      expect(w.metrics.single.success, isFalse);
      expect(w.metrics.single.errorType, 'cancel');
      expect(w.metrics.single.path, '/x');
      expect(w.inFlight(), 0);
      expect(w.breadcrumbs.map((b) => b.type),
          [BreadcrumbType.request, BreadcrumbType.error]);
      expect(w.spans.map((s) => s.finished), [1]);
    });
  }

  test('one token for two requests: each is measured', () async {
    final w = wire('none');
    final token = CancelToken();
    final calls = [
      settle(w.client.get<dynamic>('/a', cancelToken: token)),
      settle(w.client.get<dynamic>('/b', cancelToken: token)),
    ];
    await pumpEventQueue();

    token.cancel();
    await Future.wait(calls);
    await pumpEventQueue();

    expect(w.metrics.map((m) => m.path), unorderedEquals(['/a', '/b']));
    expect(w.inFlight(), 0);
    expect(w.spans.map((s) => s.finished), [1, 1]);
  });

  test('cancelling once the answer is in changes nothing', () async {
    final w = wire('cache',
        adapter: ScriptedAdapter((options, i) => jsonResponse({}, 200)));
    final token = CancelToken();
    await w.client.get<dynamic>('/x', cancelToken: token);

    token.cancel();
    await pumpEventQueue();

    expect(w.metrics.map((m) => m.success), [true]);
    expect(w.breadcrumbs, hasLength(2));
    expect(w.spans.map((s) => s.finished), [1]);
  });
}

typedef _Watched = ({
  ApiClient client,
  List<RequestMetrics> metrics,
  List<RequestBreadcrumb> breadcrumbs,
  List<_Span> spans,
  int Function() inFlight,
});

class _Span implements ApiSpan {
  int finished = 0;

  @override
  void setData(String key, Object? value) {}

  @override
  void finish({int? statusCode}) => finished++;
}

/// Never answers.
class _SilentAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      Completer<ResponseBody>().future;

  @override
  void close({bool force = false}) {}
}

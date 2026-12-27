import 'package:dio/dio.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import 'observer_guard.dart';
import 'trace_lifecycle_record.dart';
import '../http/observation_marker.dart';

/// A performance span opened for a single request.
///
/// Abstracted so the interceptor can be tested without a live Sentry hub, and
/// so a consumer can route spans elsewhere.
abstract class ApiSpan {
  /// Attaches a key/value to the span.
  void setData(String key, Object? value);

  /// Closes the span, optionally recording the HTTP [statusCode] that ended it.
  void finish({int? statusCode});
}

/// Opens a span for a request. Returning null means "don't trace this one".
typedef SpanStarter = ApiSpan? Function(String operation, String description);

/// Configuration for [TracingInterceptor].
class TracingConfig {
  /// Whether tracing is active.
  final bool enabled;

  /// Opens the span. Defaults to [defaultSpanStarter], which follows the
  /// trace lifecycle Sentry was initialised with.
  final SpanStarter startSpan;

  /// Creates a [TracingConfig].
  const TracingConfig({
    this.enabled = true,
    this.startSpan = defaultSpanStarter,
  });

  /// Creates a disabled config.
  factory TracingConfig.disabled() => const TracingConfig(enabled: false);

  /// Opens the request's span in whichever trace lifecycle Sentry runs.
  ///
  /// * **Static** (`SentryTraceLifecycle.static`): a child of the transaction
  ///   bound to the scope. With none bound, nothing is traced, as before
  ///   sentry_flutter 10 — and when `SentrySetup` configured Sentry, the
  ///   streaming API is not even asked, since in this lifecycle it only logs
  ///   that it is unsupported. Sentry initialised some other way leaves apix
  ///   unable to tell, and that warning can then appear in Sentry's debug log.
  /// * **Stream** (`SentryTraceLifecycle.stream`, sentry_flutter 10's
  ///   default): a child of the active span — a screen, a `Sentry.startSpan`
  ///   callback — and, when none is active, a **root span** of its own. Its
  ///   sampling follows the current trace, which Sentry renews on return
  ///   to the foreground after a while or, with a `SentryNavigatorObserver`,
  ///   on navigation if `enableNewTraceOnNavigation` is set: every request in
  ///   a trace is traced, or none is.
  ///
  /// Both branches are needed. In stream mode there is no transaction, so
  /// `Sentry.getSpan()` is null, and `startChild` would be a no-op anyway: a
  /// starter written for the static world keeps compiling and silently
  /// traces nothing. In static mode it is the streaming API that does
  /// nothing. Which mode is live is not public, and neither is the active
  /// span, so the transaction is tried first and the streaming API second —
  /// each answers only in its own mode — unless `SentrySetup` recorded the
  /// static lifecycle, where the second ask is skipped.
  static ApiSpan? defaultSpanStarter(String operation, String description) {
    final transaction = Sentry.getSpan();
    if (transaction != null) {
      return _SentryApiSpan(
        transaction.startChild(operation, description: description),
      );
    }

    // Static lifecycle, no transaction bound: nothing to trace, as in 5.x.
    if (TraceLifecycleRecord.configured == SentryTraceLifecycle.static) {
      return null;
    }

    final span = Sentry.startInactiveSpan(
      description,
      attributes: {'sentry.op': SentryAttribute.string(operation)},
    );
    // Not sampled, tracing disabled, or the static lifecycle with no
    // transaction bound under a Sentry apix did not configure: there is
    // nothing to record.
    if (span is NoOpSentrySpanV2) return null;
    return _StreamedApiSpan(span);
  }
}

/// Interceptor that opens one performance span per network request.
///
/// apix already had both halves of this — `SentrySetup` initialises tracing,
/// `MetricsConfig` measures duration, size and status of every request — but
/// nothing ever created a span. Durations could therefore only land in a
/// breadcrumb: visible *after* an incident, never aggregated. Spotting an
/// endpoint that is merely slow, before it becomes a timeout, meant leaving
/// the tool.
///
/// ## Where this must sit in the chain
///
/// **After the cache interceptor.** When the cache answers from storage it
/// calls `handler.resolve(...)`, which ends the chain without running the
/// following `onResponse` handlers. A span opened before the cache would then
/// never be closed — a leak on exactly the requests that were fastest.
///
/// Sitting after it means a cache hit never reaches this interceptor at all,
/// which is also the honest outcome: a served-from-cache response has no
/// network time to report. `ApiClientFactory` wires this order for you.
class TracingInterceptor extends Interceptor {
  /// The tracing configuration.
  final TracingConfig config;

  /// Creates a [TracingInterceptor].
  TracingInterceptor({TracingConfig? config})
      : config = config ?? const TracingConfig();

  /// Key under which the in-flight span rides on the request.
  static const String _spanKey = '_apix_span';

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    ObservationMarker.beginAttempt(options);
    // A retried request re-enters the chain carrying the same `extra` map, so
    // an unconditional start would open one span per attempt while only the
    // last one ever reached onError — the earlier ones leaking, silently. One
    // span covers the whole logical request instead, which is also what the
    // caller actually waited for: retries and backoff included.
    if (config.enabled && !_isOpen(options)) {
      // Guarded like every other observation callback: a span starter that
      // throws — no hub, a finished parent, a consumer bug — must not turn a
      // request that would have succeeded into a failure.
      guardObserver(() {
        // The description carries the *path*, never the full URI: query
        // strings routinely carry identifiers, and a span description is not
        // the place to leak one.
        final span = config.startSpan(
          'http.client',
          '${options.method} ${options.uri.path}',
        );
        if (span != null) {
          span.setData('http.request.method', options.method);
          span.setData('server.address', options.uri.host);
          span.setData('url.path', options.uri.path);
          final open = _OpenSpan(span);
          options.extra[_spanKey] = open;
          // `onError` cannot be relied on to close it: the error of a
          // cancellation names the last request built with the token, which for
          // a deduplicated call is the outer one. The span stayed open.
          options.cancelToken?.whenCancel.then((_) => open.finish()).ignore();
        }
      });
    }
    handler.next(options);
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    _finish(response.requestOptions, response.statusCode);
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    // Deduplication sends the same request through the error chain twice.
    // Claim it once so a single logical failure is not logged, measured and
    // reported twice.
    if (!ObservationMarker.claim(err.requestOptions, Observers.tracing)) {
      handler.next(err);
      return;
    }

    _finish(err.requestOptions, err.response?.statusCode);
    handler.next(err);
  }

  /// Closes the span riding on [options], if any.
  ///
  /// Removes it first: a request replayed by the retry interceptor comes back
  /// through here with the same `extra` map, and finishing a span twice is
  /// how a trace ends up with impossible durations.
  void _finish(RequestOptions options, int? statusCode) {
    final open = options.extra.remove(_spanKey);
    if (open is _OpenSpan) open.finish(statusCode);
  }

  static bool _isOpen(RequestOptions options) {
    final open = options.extra[_spanKey];
    return open is _OpenSpan && open.span != null;
  }
}

/// A span until it is finished, which happens once.
///
/// Let go of then, so a cancel token that outlives the request holds nothing.
class _OpenSpan {
  _OpenSpan(this.span);

  ApiSpan? span;

  void finish([int? statusCode]) {
    final open = span;
    span = null;
    if (open != null) guardObserver(() => open.finish(statusCode: statusCode));
  }
}

/// Bridges [ApiSpan] onto a Sentry span.
class _SentryApiSpan implements ApiSpan {
  _SentryApiSpan(this._span);

  final ISentrySpan _span;

  @override
  void setData(String key, Object? value) => _span.setData(key, value);

  @override
  void finish({int? statusCode}) {
    if (statusCode != null) {
      _span.setData('http.response.status_code', statusCode);
      _span.status = SpanStatus.fromHttpStatusCode(statusCode);
    }
    _span.finish();
  }
}

/// Bridges [ApiSpan] onto a streamed Sentry span (sentry_flutter 10).
class _StreamedApiSpan implements ApiSpan {
  _StreamedApiSpan(this._span);

  final SentrySpanV2 _span;

  @override
  void setData(String key, Object? value) {
    final attribute = _attributeOf(value);
    if (attribute != null) _span.setAttribute(key, attribute);
  }

  @override
  void finish({int? statusCode}) {
    if (statusCode != null) {
      _span.setAttribute(
        'http.response.status_code',
        SentryAttribute.int(statusCode),
      );
    }
    _span.status = _statusOf(statusCode);
    _span.end();
  }

  /// A streamed span has two statuses, and is `ok` unless told otherwise.
  ///
  /// A code is read the way the legacy span reads it, so `2xx` is ok in both
  /// lifecycles. **No code** means the request never got a response — a
  /// timeout, a dropped connection, a cancellation — and none of those
  /// succeeded: left at the default, every transport failure reached Sentry
  /// as a success. `SentrySpanStatusV2` has no finer value for a
  /// cancellation, so it is an error too.
  static SentrySpanStatusV2 _statusOf(int? statusCode) => statusCode != null &&
          SpanStatus.fromHttpStatusCode(statusCode) == const SpanStatus.ok()
      ? SentrySpanStatusV2.ok
      : SentrySpanStatusV2.error;

  static SentryAttribute? _attributeOf(Object? value) => switch (value) {
        null => null,
        final int v => SentryAttribute.int(v),
        final double v => SentryAttribute.double(v),
        final bool v => SentryAttribute.bool(v),
        // Strings land here too: `toString()` is the identity on them.
        _ => SentryAttribute.string(value.toString()),
      };
}

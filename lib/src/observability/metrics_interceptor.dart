import 'package:dio/dio.dart';
import 'observer_guard.dart';
import '../http/body_size.dart';
import '../http/observation_marker.dart';
import '../http/redacted_uri.dart';

/// Request metrics data.
class RequestMetrics {
  /// Unique request identifier.
  final String requestId;

  /// HTTP method.
  final String method;

  /// Request URL.
  final String url;

  /// Request path.
  final String path;

  /// Request start time.
  final DateTime startTime;

  /// Request end time (null if still in progress).
  final DateTime? endTime;

  /// Request duration in milliseconds (null if still in progress).
  final int? durationMs;

  /// HTTP status code (null if failed before response).
  final int? statusCode;

  /// Whether the request succeeded.
  final bool success;

  /// Error message if failed.
  final String? error;

  /// Error type if failed.
  final String? errorType;

  /// Size in bytes of the body the request sent, or null when it cannot be
  /// told.
  ///
  /// Once the request has gone out, the `Content-Length` dio computed while
  /// encoding the body; while it is in flight, measured on raw bytes, text and
  /// form data only. Never a rendering of the body — this used to be the
  /// length of `toString()`: characters of Dart's `{key: value}` form, not
  /// bytes, at the cost of building that string.
  final int? requestSize;

  /// Size in bytes of the body received, after any transport decompression,
  /// or null when it cannot be told.
  ///
  /// Measured on raw bytes; for JSON and text, counted by apix as the bytes
  /// arrive; otherwise the `Content-Length` of a body that was not
  /// content-encoded. A stream is not measured. It used to be the length of
  /// `toString()`: 23,960,010 for a 5,242,880-byte download.
  final int? responseSize;

  /// Additional metadata.
  final Map<String, dynamic> extra;

  const RequestMetrics({
    required this.requestId,
    required this.method,
    required this.url,
    required this.path,
    required this.startTime,
    this.endTime,
    this.durationMs,
    this.statusCode,
    this.success = true,
    this.error,
    this.errorType,
    this.requestSize,
    this.responseSize,
    this.extra = const {},
  });

  /// Creates a copy with updated fields.
  RequestMetrics copyWith({
    DateTime? endTime,
    int? durationMs,
    int? statusCode,
    bool? success,
    String? error,
    String? errorType,
    int? requestSize,
    int? responseSize,
    Map<String, dynamic>? extra,
  }) {
    return RequestMetrics(
      requestId: requestId,
      method: method,
      url: url,
      path: path,
      startTime: startTime,
      endTime: endTime ?? this.endTime,
      durationMs: durationMs ?? this.durationMs,
      statusCode: statusCode ?? this.statusCode,
      success: success ?? this.success,
      error: error ?? this.error,
      errorType: errorType ?? this.errorType,
      requestSize: requestSize ?? this.requestSize,
      responseSize: responseSize ?? this.responseSize,
      extra: extra ?? this.extra,
    );
  }

  /// Converts to a map for breadcrumb data.
  Map<String, dynamic> toMap() {
    return {
      'request_id': requestId,
      'method': method,
      'url': url,
      'path': path,
      'start_time': startTime.toIso8601String(),
      if (endTime != null) 'end_time': endTime!.toIso8601String(),
      if (durationMs != null) 'duration_ms': durationMs,
      if (statusCode != null) 'status_code': statusCode,
      'success': success,
      if (error != null) 'error': error,
      if (errorType != null) 'error_type': errorType,
      if (requestSize != null) 'request_size': requestSize,
      if (responseSize != null) 'response_size': responseSize,
      if (extra.isNotEmpty) ...extra,
    };
  }

  @override
  String toString() {
    final status = statusCode != null ? '[$statusCode]' : '';
    final duration = durationMs != null ? '${durationMs}ms' : 'pending';
    return 'RequestMetrics($method $path $status $duration)';
  }
}

/// Breadcrumb data for request tracking.
class RequestBreadcrumb {
  /// Breadcrumb type.
  final BreadcrumbType type;

  /// Breadcrumb message.
  final String message;

  /// Breadcrumb category.
  final String category;

  /// Timestamp.
  final DateTime timestamp;

  /// Breadcrumb data.
  final Map<String, dynamic> data;

  const RequestBreadcrumb({
    required this.type,
    required this.message,
    required this.category,
    required this.timestamp,
    this.data = const {},
  });

  /// Converts to a map.
  Map<String, dynamic> toMap() {
    return {
      'type': type.name,
      'message': message,
      'category': category,
      'timestamp': timestamp.toIso8601String(),
      'data': data,
    };
  }
}

/// Breadcrumb types.
enum BreadcrumbType {
  /// HTTP request started.
  request,

  /// HTTP response received.
  response,

  /// HTTP error occurred.
  error,
}

/// Signature for metrics handler.
typedef MetricsHandler = void Function(RequestMetrics metrics);

/// Signature for breadcrumb handler.
typedef BreadcrumbHandler = void Function(RequestBreadcrumb breadcrumb);

/// Configuration for the metrics interceptor.
class MetricsConfig {
  /// Whether metrics collection is enabled.
  final bool enabled;

  /// Handler for completed request metrics.
  final MetricsHandler? onMetrics;

  /// Handler for breadcrumbs.
  final BreadcrumbHandler? onBreadcrumb;

  /// Whether to include request size in metrics, in bytes — see
  /// [RequestMetrics.requestSize].
  final bool trackRequestSize;

  /// Whether to include response size in metrics, in bytes — see
  /// [RequestMetrics.responseSize].
  final bool trackResponseSize;

  /// Whether query-parameter **values** and `user:password@` are replaced by
  /// `[REDACTED]` in the URL, the path and the error of every metric and
  /// breadcrumb. Names are kept.
  ///
  /// **Defaults to `true` since 6.1**: these are usually relayed to a third
  /// party, and carried the whole address. Set to `false` to get it back.
  final bool redactUrls;

  /// Custom request ID generator.
  final String Function()? requestIdGenerator;

  const MetricsConfig({
    this.enabled = true,
    this.onMetrics,
    this.onBreadcrumb,
    this.trackRequestSize = false,
    this.trackResponseSize = false,
    this.redactUrls = true,
    this.requestIdGenerator,
  });

  /// Creates a disabled config.
  factory MetricsConfig.disabled() => const MetricsConfig(enabled: false);

  /// Renders [uri] as it should appear in a metric.
  String renderUrl(Uri uri) =>
      redactUrls ? redactQueryValues(uri) : uri.toString();

  /// Renders [path], a `RequestOptions.path`, which may hold a query or be a
  /// whole URL.
  String renderPath(String path) => redactUrls ? redactPath(path) : path;

  /// Renders the message of an error, which may quote the address.
  String renderError(String message) =>
      redactUrls ? redactUrlsIn(message) : message;
}

/// Interceptor that tracks request metrics and breadcrumbs.
///
/// Example:
/// ```dart
/// final dio = Dio();
/// dio.interceptors.add(MetricsInterceptor(
///   config: MetricsConfig(
///     onMetrics: (metrics) {
///       debugPrint('${metrics.method} ${metrics.path} - ${metrics.durationMs}ms');
///     },
///     onBreadcrumb: (breadcrumb) {
///       Sentry.addBreadcrumb(Breadcrumb(
///         message: breadcrumb.message,
///         category: breadcrumb.category,
///         data: breadcrumb.data,
///       ));
///     },
///   ),
/// ));
/// ```
class MetricsInterceptor extends Interceptor {
  /// Configuration for metrics.
  final MetricsConfig config;

  /// In-flight requests metrics.
  final Map<String, RequestMetrics> _inFlight = {};

  /// The request behind each entry of [_inFlight], for as long as it is there.
  final Map<String, RequestOptions> _sent = {};

  /// Monotonically increasing counter for unique request IDs.
  int _requestCounter = 0;

  /// Maximum age for in-flight entries before they are considered orphaned.
  static const Duration _orphanThreshold = Duration(minutes: 5);

  MetricsInterceptor({
    MetricsConfig? config,
  }) : config = config ?? const MetricsConfig();

  /// Returns current in-flight requests.
  Map<String, RequestMetrics> get inFlightRequests =>
      Map.unmodifiable(_inFlight);

  /// Returns count of in-flight requests.
  int get inFlightCount => _inFlight.length;

  /// Removes in-flight entries older than [_orphanThreshold].
  ///
  /// Called automatically on each new request to prevent unbounded growth
  /// from cancelled or timed-out requests that bypassed the interceptor.
  void _cleanupOrphans() {
    if (_inFlight.isEmpty) return;
    final now = DateTime.now();
    _inFlight.removeWhere((_, metrics) {
      final age = now.difference(metrics.startTime);
      return age > _orphanThreshold;
    });
    _sent.removeWhere((id, _) => !_inFlight.containsKey(id));
  }

  @override
  void onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) {
    ObservationMarker.beginAttempt(options);
    if (config.enabled) {
      _cleanupOrphans();

      // A replay keeps measuring the entry it already has.
      //
      // Every attempt comes back through here carrying the same `extra` map,
      // and an unconditional `_createMetrics` overwrote the id while leaving
      // the previous entry in `_inFlight` with nobody left to complete it.
      // Measured on a two-retry request: three attempts, one metric emitted,
      // **two entries stranded** until the five-minute orphan sweep — so
      // `inFlightCount` was wrong for five minutes after every retried request.
      //
      // Reusing it also makes the duration cover what the caller actually
      // waited for, backoff included, which is the same reasoning
      // `TracingInterceptor` states for keeping one span across attempts.
      // The breadcrumb below still fires per attempt: a retry storm belongs in
      // the trail even when it is one metric.
      final replayed = _replayedMetrics(options);
      if (replayed == null) {
        final metrics = _createMetrics(options);
        _inFlight[metrics.requestId] = metrics;
        options.extra['_metrics_request_id'] = metrics.requestId;
        _sent[metrics.requestId] = options;
        _recordCancellation(metrics.requestId, options.cancelToken);
      }

      _emitBreadcrumb(
        type: BreadcrumbType.request,
        message: '→ ${options.method} ${config.renderPath(options.path)}',
        data: {
          'method': options.method,
          'url': config.renderUrl(options.uri),
          'path': config.renderPath(options.path),
        },
      );
    }

    handler.next(options);
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    if (config.enabled) {
      final requestId = response.requestOptions.extra['_metrics_request_id'];
      if (requestId != null) {
        final metrics = _completeMetrics(
          requestId: requestId as String,
          statusCode: response.statusCode,
          success: true,
          requestSize: _getRequestSize(response.requestOptions),
          responseSize: _getResponseSize(response),
        );

        if (metrics != null) {
          guardObserver(() => config.onMetrics?.call(metrics));
        }

        _emitBreadcrumb(
          type: BreadcrumbType.response,
          message:
              '← ${response.requestOptions.method} ${config.renderPath(response.requestOptions.path)} [${response.statusCode}]',
          data: {
            'method': response.requestOptions.method,
            'url': config.renderUrl(response.requestOptions.uri),
            'status_code': response.statusCode,
            if (metrics != null) 'duration_ms': metrics.durationMs,
          },
        );
      }
    }

    handler.next(response);
  }

  @override
  void onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) {
    // Deduplication sends the same request through the error chain twice.
    // Claim it once so a single logical failure is not logged, measured and
    // reported twice.
    if (!ObservationMarker.claim(err.requestOptions, Observers.metrics)) {
      handler.next(err);
      return;
    }

    _recordError(err, err.requestOptions);
    handler.next(err);
  }

  /// Ends the measure [requestId] when [token] is cancelled.
  ///
  /// `onError` cannot be relied on for it. The error of a cancellation belongs
  /// to the token, and names one request only: the last one built with it. For
  /// a deduplicated call that is the outer request, which never came through
  /// here — no metric, and an entry in flight for five minutes.
  ///
  /// The listener keeps the id alone: a token may live as long as the app.
  void _recordCancellation(String requestId, CancelToken? token) {
    token?.whenCancel.then((err) {
      final options = _sent[requestId];
      if (options != null) _recordError(err, options);
    }).ignore();
  }

  void _recordError(DioException err, RequestOptions options) {
    if (config.enabled) {
      final requestId = options.extra['_metrics_request_id'];
      final error = err.message ?? err.error?.toString();
      // A cancellation comes from the token and from `onError`: once is enough.
      final isRecorded = err.type == DioExceptionType.cancel &&
          !_inFlight.containsKey(requestId);
      if (requestId != null && !isRecorded) {
        final metrics = _completeMetrics(
          requestId: requestId as String,
          statusCode: err.response?.statusCode,
          success: false,
          error: error == null ? null : config.renderError(error),
          errorType: err.type.name,
          requestSize: _getRequestSize(options),
          responseSize:
              err.response != null ? _getResponseSize(err.response!) : null,
        );

        if (metrics != null) {
          guardObserver(() => config.onMetrics?.call(metrics));
        }

        _emitBreadcrumb(
          type: BreadcrumbType.error,
          message:
              '✖ ${options.method} ${config.renderPath(options.path)} [${err.type.name}]',
          data: {
            'method': options.method,
            'url': config.renderUrl(options.uri),
            'error_type': err.type.name,
            if (err.response?.statusCode != null)
              'status_code': err.response!.statusCode,
            if (err.message != null) 'error': config.renderError(err.message!),
            if (metrics != null) 'duration_ms': metrics.durationMs,
          },
        );
      }
    }
  }

  /// The in-flight entry [options] is already being measured under, when this
  /// pass is a replay of a request that has one.
  ///
  /// Null on a genuinely new request — including a `RequestOptions` a consumer
  /// re-executes themselves, which [ObservationMarker.isReplay] does not count
  /// as a replay and which must get a measurement of its own.
  RequestMetrics? _replayedMetrics(RequestOptions options) {
    if (!ObservationMarker.isReplay(options)) return null;
    final id = options.extra['_metrics_request_id'];
    if (id is! String) return null;
    return _inFlight[id];
  }

  RequestMetrics _createMetrics(RequestOptions options) {
    final requestId = config.requestIdGenerator?.call() ?? _generateRequestId();
    final now = DateTime.now();

    return RequestMetrics(
      requestId: requestId,
      method: options.method,
      url: config.renderUrl(options.uri),
      path: config.renderPath(options.path),
      startTime: now,
      requestSize: _getRequestSize(options),
    );
  }

  RequestMetrics? _completeMetrics({
    required String requestId,
    int? statusCode,
    required bool success,
    String? error,
    String? errorType,
    int? requestSize,
    int? responseSize,
  }) {
    final metrics = _inFlight.remove(requestId);
    _sent.remove(requestId);
    if (metrics == null) return null;

    final endTime = DateTime.now();
    final durationMs = endTime.difference(metrics.startTime).inMilliseconds;

    return metrics.copyWith(
      endTime: endTime,
      durationMs: durationMs,
      statusCode: statusCode,
      success: success,
      error: error,
      errorType: errorType,
      // Measured again at the end: dio writes the exact `Content-Length`
      // while it encodes the body, after this request was first seen.
      requestSize: requestSize,
      responseSize: responseSize,
    );
  }

  void _emitBreadcrumb({
    required BreadcrumbType type,
    required String message,
    required Map<String, dynamic> data,
  }) {
    if (config.onBreadcrumb == null) return;

    guardObserver(() => config.onBreadcrumb!(RequestBreadcrumb(
          type: type,
          message: message,
          category: 'http',
          timestamp: DateTime.now(),
          data: data,
        )));
  }

  String _generateRequestId() {
    return '${DateTime.now().millisecondsSinceEpoch}_${_requestCounter++}';
  }

  int? _getRequestSize(RequestOptions options) =>
      config.trackRequestSize ? requestBodySize(options) : null;

  int? _getResponseSize(Response<dynamic> response) =>
      config.trackResponseSize ? responseBodySize(response) : null;
}

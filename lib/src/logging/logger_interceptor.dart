import 'package:dio/dio.dart';

import 'logger_config.dart';
import '../observability/observer_guard.dart';
import '../http/observation_marker.dart';

/// Interceptor that logs HTTP requests and responses.
///
/// Example:
/// ```dart
/// final dio = Dio();
/// dio.interceptors.add(LoggerInterceptor(
///   config: LoggerConfig.debug(),
/// ));
/// ```
class LoggerInterceptor extends Interceptor {
  /// Configuration for the logger.
  final LoggerConfig config;

  LoggerInterceptor({
    LoggerConfig? config,
  }) : config = config ?? const LoggerConfig();

  @override
  void onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) {
    ObservationMarker.beginAttempt(options);
    options.recordStartTime();

    if (config.shouldLog(LogLevel.info)) {
      _logRequest(options);
    }

    handler.next(options);
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    if (config.shouldLog(LogLevel.info)) {
      _logResponse(response);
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
    if (!ObservationMarker.claim(err.requestOptions, Observers.logger)) {
      handler.next(err);
      return;
    }

    if (config.logErrors && config.shouldLog(LogLevel.error)) {
      _logError(err);
    }

    handler.next(err);
  }

  void _logRequest(RequestOptions options) {
    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: LogLevel.info,
      message: '→ Request',
      method: options.method,
      url: config.renderUrl(options.uri),
      headers: config.logRequestHeaders
          ? config.redactHeaders(Map<String, dynamic>.from(options.headers))
          : null,
      body: config.logRequestBody ? options.data : null,
    );

    _emit(entry);

    if (_printsDetails) {
      _printRequestDetails(options);
    }
  }

  void _logResponse(Response<dynamic> response) {
    final options = response.requestOptions;
    final durationMs = options.durationMs;

    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: LogLevel.info,
      message: '← Response',
      method: options.method,
      url: config.renderUrl(options.uri),
      statusCode: response.statusCode,
      durationMs: durationMs,
      headers: config.logResponseHeaders
          ? config.redactHeaders(
              Map<String, dynamic>.from(response.headers.map),
            )
          : null,
      body: config.logResponseBody ? response.data : null,
    );

    _emit(entry);

    if (_printsDetails) {
      _printResponseDetails(response);
    }
  }

  void _logError(DioException err) {
    final options = err.requestOptions;
    final durationMs = options.durationMs;
    final error = err.message ?? err.error?.toString();

    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: LogLevel.error,
      message: '✖ Error',
      method: options.method,
      url: config.renderUrl(options.uri),
      statusCode: err.response?.statusCode,
      durationMs: durationMs,
      error: error == null ? null : config.renderError(error),
      // Behind `logResponseBody`, like the success path — this line used to
      // carry the body unconditionally. An error body is still a response
      // body: it holds whatever the endpoint chose to return about the user
      // who failed. Leaving it out of the switch made 5.0's "no bodies by
      // default" true for `onResponse` and false for `onError`, and emptied
      // `LoggerConfig.minimal()` on the one path where a body is most likely
      // to carry server-side context.
      body: config.logResponseBody ? err.response?.data : null,
      extra: {
        'type': err.type.name,
      },
    );

    _emit(entry);

    if (_printsDetails) {
      _printErrorDetails(err);
    }
  }

  /// Whether to print the lines `trace` adds below an entry.
  ///
  /// Only without a [LoggerConfig.logHandler]: the entry a handler receives
  /// already carries the headers, the body and the error those lines spell
  /// out, and printing them too sent them past the sink that was chosen.
  bool get _printsDetails =>
      config.level == LogLevel.trace && config.logHandler == null;

  /// Hands [entry] to the consumer's sink, or prints it.
  ///
  /// Guarded: a log sink that throws — a closed file, a full disk, a remote
  /// logger that is down — used to fail the request being logged, turning an
  /// observation problem into an outage.
  void _emit(LogEntry entry) {
    guardObserver(() {
      if (config.logHandler != null) {
        config.logHandler!(entry);
      } else {
        _defaultPrint(entry);
      }
    });
  }

  void _defaultPrint(LogEntry entry) {
    final buffer = StringBuffer();

    if (config.includeTimestamp) {
      buffer.write('[${_formatTime(entry.timestamp)}] ');
    }

    buffer.write(entry.message);

    if (entry.method != null) {
      buffer.write(' ${entry.method}');
    }
    if (entry.url != null) {
      buffer.write(' ${entry.url}');
    }
    if (entry.statusCode != null) {
      buffer.write(' [${entry.statusCode}]');
    }
    if (entry.durationMs != null) {
      buffer.write(' (${entry.durationMs}ms)');
    }
    if (entry.error != null) {
      buffer.write(' - ${entry.error}');
    }

    // ignore: avoid_print
    print(buffer.toString());
  }

  void _printRequestDetails(RequestOptions options) {
    if (config.logRequestHeaders && options.headers.isNotEmpty) {
      final redacted = config.redactHeaders(
        Map<String, dynamic>.from(options.headers),
      );
      // ignore: avoid_print
      print('  Headers: $redacted');
    }

    if (config.logRequestBody && options.data != null) {
      // ignore: avoid_print
      print('  Body: ${config.truncateBody(options.data)}');
    }
  }

  void _printResponseDetails(Response<dynamic> response) {
    if (config.logResponseHeaders && response.headers.map.isNotEmpty) {
      final redacted = config.redactHeaders(
        Map<String, dynamic>.from(response.headers.map),
      );
      // ignore: avoid_print
      print('  Headers: $redacted');
    }

    if (config.logResponseBody && response.data != null) {
      // ignore: avoid_print
      print('  Body: ${config.truncateBody(response.data)}');
    }
  }

  void _printErrorDetails(DioException err) {
    // ignore: avoid_print
    print('  Type: ${err.type.name}');
    if (err.message != null) {
      // ignore: avoid_print
      print('  Message: ${config.renderError(err.message!)}');
    }
    // Same guard as `_printResponseDetails`, which had it and this one did not.
    if (config.logResponseBody && err.response?.data != null) {
      // ignore: avoid_print
      print('  Response: ${config.truncateBody(err.response?.data)}');
    }
  }

  String _formatTime(DateTime time) {
    return '${time.hour.toString().padLeft(2, '0')}:'
        '${time.minute.toString().padLeft(2, '0')}:'
        '${time.second.toString().padLeft(2, '0')}.'
        '${time.millisecond.toString().padLeft(3, '0')}';
  }
}

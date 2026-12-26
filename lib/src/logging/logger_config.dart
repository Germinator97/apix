import 'package:dio/dio.dart';

import '../http/body_preview.dart';
import '../http/redacted_headers.dart';
import '../http/redacted_uri.dart';

/// Log level for filtering log output.
enum LogLevel {
  /// No logging.
  none,

  /// Log only errors.
  error,

  /// The same as [error]: apix logs nothing at this level.
  warn,

  /// Log errors, requests and responses.
  info,

  /// Log everything including trace details.
  trace,
}

/// Extension to add emoji prefixes to log levels.
extension LogLevelExtension on LogLevel {
  /// Returns the emoji prefix for this log level.
  String get prefix {
    switch (this) {
      case LogLevel.none:
        return '';
      case LogLevel.error:
        return '[❌ ERROR 🔥]';
      case LogLevel.warn:
        return '[⚠️ WARN ⚡]';
      case LogLevel.info:
        return '[ℹ️ INFO 💡]';
      case LogLevel.trace:
        return '[🔍 TRACE 🐛]';
    }
  }
}

/// Structured log entry for request/response logging.
class LogEntry {
  /// Timestamp of the log entry.
  final DateTime timestamp;

  /// Log level.
  final LogLevel level;

  /// Log message.
  final String message;

  /// HTTP method (GET, POST, etc.).
  final String? method;

  /// Request URL.
  final String? url;

  /// HTTP status code.
  final int? statusCode;

  /// Request/response duration in milliseconds.
  final int? durationMs;

  /// Request headers.
  final Map<String, dynamic>? headers;

  /// Request/response body.
  final dynamic body;

  /// Error if any.
  final Object? error;

  /// Additional context data.
  final Map<String, dynamic>? extra;

  const LogEntry({
    required this.timestamp,
    required this.level,
    required this.message,
    this.method,
    this.url,
    this.statusCode,
    this.durationMs,
    this.headers,
    this.body,
    this.error,
    this.extra,
  });

  @override
  String toString() {
    final buffer = StringBuffer()
      ..write('${level.prefix} ')
      ..write(message);

    if (method != null && url != null) {
      buffer.write(' $method $url');
    }
    if (statusCode != null) {
      buffer.write(' ($statusCode)');
    }
    if (durationMs != null) {
      buffer.write(' ${durationMs}ms');
    }

    return buffer.toString();
  }
}

/// Signature for custom log handlers.
typedef LogHandler = void Function(LogEntry entry);

/// Configuration for the logger interceptor.
class LoggerConfig {
  /// Whether logging is enabled.
  final bool enabled;

  /// Minimum log level to output.
  final LogLevel level;

  /// Whether to log request headers.
  final bool logRequestHeaders;

  /// Whether to log request body.
  ///
  /// **Defaults to `false` since 5.0.** It used to default to `true`, so a
  /// plain `LoggerConfig()` printed the body of every request — the password in
  /// a `POST /login` included. Header redaction never covered bodies, and
  /// nothing warned. Turn it on deliberately, in the environments where you
  /// want it.
  final bool logRequestBody;

  /// Whether to log response headers.
  final bool logResponseHeaders;

  /// Whether to log response body.
  ///
  /// **Defaults to `false` since 5.0**, for the same reason as
  /// [logRequestBody]: a response body holds whatever the endpoint returns —
  /// tokens, personal records, whatever the server knows of the user.
  final bool logResponseBody;

  /// Whether to log errors.
  final bool logErrors;

  /// Maximum body length for the text this config renders — the default
  /// printer's output and anything you pass through [truncateBody].
  ///
  /// **It does not bound [LogEntry.body]**, which a custom [logHandler]
  /// receives whole and unmodified. That is deliberate: a handler forwarding to
  /// a structured logger wants the object, not a string clipped mid-token, and
  /// truncating it would change its type. If your handler ships bodies
  /// somewhere, bound them there — or leave [logRequestBody] and
  /// [logResponseBody] off, which is now the default.
  final int maxBodyLength;

  /// Headers whose value is replaced by `[REDACTED]`, whatever their case.
  ///
  /// Defaults to `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie`
  /// and `X-Api-Key`; a list given here replaces that one. `ApiClientFactory`
  /// adds the headers it is told carry a credential — `AuthConfig.headerName`
  /// and the names in `AuthConfig.refreshHeaders`. An empty list redacts
  /// nothing, those included.
  final List<String> redactedHeaders;

  /// Whether query-parameter **values** and `user:password@` are replaced by
  /// `[REDACTED]` in [LogEntry.url] and [LogEntry.error]. Names are kept.
  ///
  /// **Defaults to `true` since 6.1.** The whole address used to be logged, so
  /// a token or an e-mail in the query ended up in logcat — under
  /// [LoggerConfig.minimal] too, for every failed request.
  ///
  /// Set to `false` to log the address as it was sent.
  final bool redactUrls;

  /// Custom log handler. If null, uses default print-based logging.
  ///
  /// When set, nothing is printed: everything apix logs, the details of
  /// [LogLevel.trace] included, is in the [LogEntry] it receives.
  final LogHandler? logHandler;

  /// Whether to include timestamps in default log output.
  final bool includeTimestamp;

  const LoggerConfig({
    this.enabled = true,
    this.level = LogLevel.info,
    this.logRequestHeaders = true,
    this.logRequestBody = false,
    this.logResponseHeaders = false,
    this.logResponseBody = false,
    this.logErrors = true,
    this.maxBodyLength = 1024,
    this.redactedHeaders = defaultRedactedHeaders,
    this.redactUrls = true,
    this.logHandler,
    this.includeTimestamp = false,
  });

  /// Creates a config suitable for debug/development mode.
  factory LoggerConfig.trace() => const LoggerConfig(
        level: LogLevel.trace,
        logRequestHeaders: true,
        logRequestBody: true,
        logResponseHeaders: true,
        logResponseBody: true,
        includeTimestamp: true,
      );

  /// Creates a minimal config for production.
  factory LoggerConfig.minimal() => const LoggerConfig(
        level: LogLevel.error,
        logRequestHeaders: false,
        logRequestBody: false,
        logResponseHeaders: false,
        logResponseBody: false,
      );

  /// Creates a disabled config.
  factory LoggerConfig.disabled() => const LoggerConfig(enabled: false);

  /// Returns true if the given level should be logged.
  bool shouldLog(LogLevel logLevel) {
    if (!enabled) return false;
    return logLevel.index <= level.index && logLevel != LogLevel.none;
  }

  /// Renders [uri] as it should appear in a log.
  String renderUrl(Uri uri) =>
      redactUrls ? redactQueryValues(uri) : uri.toString();

  /// Renders the message of an error, which may quote the address.
  String renderError(String message) =>
      redactUrls ? redactUrlsIn(message) : message;

  /// Redacts sensitive headers from a headers map.
  Map<String, dynamic> redactHeaders(Map<String, dynamic> headers) {
    final result = Map<String, dynamic>.from(headers);
    for (final header in redactedHeaders) {
      final lowerHeader = header.toLowerCase();
      for (final key in result.keys.toList()) {
        if (key.toLowerCase() == lowerHeader) {
          result[key] = '[REDACTED]';
        }
      }
    }
    return result;
  }

  /// Renders [body] in at most [maxBodyLength] characters, then
  /// `... [truncated]`.
  ///
  /// A `Uint8List` — a binary download or upload — renders as
  /// `<binary: N bytes>` without being read. Maps, lists and sets render as
  /// their `toString()` would, but only as far as the cut keeps: nothing is
  /// turned into text beyond what is printed. It used to render the whole
  /// body first, which for a 5 MB file meant a 24-million-character string on
  /// every log line.
  String truncateBody(dynamic body) => previewBody(body, maxBodyLength);

  /// Creates a copy with updated values.
  LoggerConfig copyWith({
    bool? enabled,
    LogLevel? level,
    bool? logRequestHeaders,
    bool? logRequestBody,
    bool? logResponseHeaders,
    bool? logResponseBody,
    bool? logErrors,
    int? maxBodyLength,
    List<String>? redactedHeaders,
    bool? redactUrls,
    LogHandler? logHandler,
    bool? includeTimestamp,
  }) {
    return LoggerConfig(
      enabled: enabled ?? this.enabled,
      level: level ?? this.level,
      logRequestHeaders: logRequestHeaders ?? this.logRequestHeaders,
      logRequestBody: logRequestBody ?? this.logRequestBody,
      logResponseHeaders: logResponseHeaders ?? this.logResponseHeaders,
      logResponseBody: logResponseBody ?? this.logResponseBody,
      logErrors: logErrors ?? this.logErrors,
      maxBodyLength: maxBodyLength ?? this.maxBodyLength,
      redactedHeaders: redactedHeaders ?? this.redactedHeaders,
      redactUrls: redactUrls ?? this.redactUrls,
      logHandler: logHandler ?? this.logHandler,
      includeTimestamp: includeTimestamp ?? this.includeTimestamp,
    );
  }
}

/// Extension to attach timing data to requests.
extension LoggerRequestExtension on RequestOptions {
  static const _startTimeKey = '_loggerStartTime';

  /// Records the start time for duration calculation.
  void recordStartTime() {
    extra[_startTimeKey] = DateTime.now().millisecondsSinceEpoch;
  }

  /// Returns the start time if recorded.
  int? get startTime => extra[_startTimeKey] as int?;

  /// Calculates duration since start time.
  int? get durationMs {
    final start = startTime;
    if (start == null) return null;
    return DateTime.now().millisecondsSinceEpoch - start;
  }
}

import 'dart:convert';
import 'dart:io'
    show
        ContentType,
        HttpClient,
        HttpRequest,
        HttpServer,
        InternetAddress,
        Socket;

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:dio/io.dart' show IOHttpClientAdapter;
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

/// Real servers and a client for the redirect suites.
///
/// Every credential is made up here. Expectations compare header *names* and
/// booleans, so that a failure never prints a value.
const syntheticToken = 'synthetic-access-token';
const syntheticApiKey = 'synthetic-api-key';
const syntheticRefreshKey = 'synthetic-refresh-key';
const syntheticRefreshToken = 'synthetic-refresh-token';

/// Not sensitive, sent with every request: a server that does not see it
/// proves nothing by not seeing the others.
const traceHeader = {'X-Trace': 'trace-1'};

/// One request as a server received it.
class Received {
  Received(this.method, this.uri, this.headers, this.body);

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String body;

  String get path => uri.path;

  Set<String> get names => headers.keys.toSet();

  String? get host => headers['host'];

  bool carries(String secret) =>
      body.contains(secret) || headers.values.any((v) => v.contains(secret));
}

/// A real HTTP server on loopback that records what it receives.
class LocalServer {
  LocalServer._(this._http) {
    _http.listen(_serve);
  }

  /// Starts a server that stops with the test.
  static Future<LocalServer> start() async {
    final server = LocalServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    addTearDown(() => server._http.close(force: true));
    return server;
  }

  final HttpServer _http;
  final List<Received> seen = [];

  /// Status and `Location` for a request, or `null` for a plain `200 {}`.
  (int, String?)? Function(Received request) answer = (_) => null;

  /// How long each answer waits.
  Duration delay = Duration.zero;

  /// Answers by hand, for what [answer] cannot say; `false` leaves it to it.
  Future<bool> Function(Received received, HttpRequest request)? handle;

  int get port => _http.port;

  String get origin => 'http://127.0.0.1:$port';

  Future<void> _serve(HttpRequest request) async {
    final headers = <String, String>{};
    request.headers.forEach((name, values) => headers[name] = values.join(','));
    final received = Received(
      request.method,
      request.uri,
      headers,
      await utf8.decodeStream(request),
    );
    seen.add(received);
    if (await handle?.call(received, request) ?? false) return;
    if (delay > Duration.zero) await Future<void>.delayed(delay);

    final (status, location) = answer(received) ?? (200, null);
    final response = request.response..statusCode = status;
    if (location != null) response.headers.set('location', location);
    response.headers.contentType = ContentType.json;
    response.write('{}');
    await response.close();
  }
}

/// dart:io's own client, sending for real; only where a name leads is decided
/// here, so that no lookup leaves the machine.
///
/// `https` is played without TLS: the connection given is used as it is.
IOHttpClientAdapter adapterTo(int Function(Uri uri) portOf) =>
    IOHttpClientAdapter(
      createHttpClient: () => HttpClient()
        ..findProxy = ((_) => 'DIRECT')
        ..connectionFactory = (uri, _, __) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, portOf(uri)),
    );

/// A client carrying the synthetic credentials, closed with the test.
ApiClient redirectClient(
  String baseUrl, {
  String headerName = 'Authorization',
  List<String>? trustedHosts,
  Map<String, dynamic> headers = const {},
  Map<String, String>? refreshHeaders,
  StubTokenProvider? tokens,
  Future<void> Function(Response<dynamic> response)? onTokenRefreshed,
  Future<void> Function()? onAuthFailure,
  Duration receiveTimeout = const Duration(seconds: 30),
  RetryConfig? retryConfig,
  MetricsConfig? metricsConfig,
  LoggerConfig? loggerConfig,
  List<Interceptor>? interceptors,
  HttpClientAdapter? adapter,
}) {
  final client = ApiClientFactory.create(
    baseUrl: baseUrl,
    headers: {...traceHeader, ...headers},
    receiveTimeout: receiveTimeout,
    retryConfig: retryConfig,
    metricsConfig: metricsConfig,
    loggerConfig: loggerConfig,
    interceptors: interceptors,
    httpClientAdapter: adapter,
    authConfig: AuthConfig(
      tokenProvider: tokens ??
          StubTokenProvider(
            accessToken: syntheticToken,
            refreshToken: syntheticRefreshToken,
          ),
      headerName: headerName,
      trustedHosts: trustedHosts,
      refreshEndpoint: '/auth/refresh',
      refreshHeaders: refreshHeaders,
      onTokenRefreshed: onTokenRefreshed ?? (_) async {},
      onAuthFailure: (_, __) async => onAuthFailure?.call(),
    ),
  );
  addTearDown(() => client.close(force: true));
  return client;
}

/// The status [call] ended with, whether it returned or threw.
Future<int?> statusOf(Future<Response<dynamic>> call) async {
  try {
    return (await call).statusCode;
  } on ApiException catch (e) {
    return e.statusCode;
  }
}

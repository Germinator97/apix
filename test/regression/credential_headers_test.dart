import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

/// An app that authenticates with a header of its own has named it once, in
/// `AuthConfig`. The log and the tracker redacted `Authorization` all the same
/// and printed the real one.
void main() {
  const token = 'synthetic-session-token';
  const deviceKey = 'synthetic-device-key';

  Future<String> everythingObserved({
    LoggerConfig Function(LoggerConfig base)? tuneLogger,
    ErrorTrackingConfig Function(ErrorTrackingConfig base)? tuneTracker,
    AuthConfig? auth,
    Map<String, dynamic>? headers,
    int status = 500,
  }) async {
    final seen = <Object?>[];
    var logger = LoggerConfig(
      logHandler: (entry) => seen.add(entry.headers),
    );
    var tracker = ErrorTrackingConfig(
      onError: (e, {stackTrace, extra, tags}) async => seen.add(extra),
    );
    if (tuneLogger != null) logger = tuneLogger(logger);
    if (tuneTracker != null) tracker = tuneTracker(tracker);

    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((options, i) =>
          jsonResponse({}, options.path == '/auth/refresh' ? 500 : status)),
      headers: headers,
      authConfig: auth,
      loggerConfig: logger,
      errorTrackingConfig: tracker,
    );
    await expectLater(client.get<dynamic>('/x'), throwsA(isA<ApiException>()));
    expect(seen, isNotEmpty);
    return seen.join(' | ');
  }

  AuthConfig customHeader() => AuthConfig(
        tokenProvider: StubTokenProvider(accessToken: token),
        headerName: 'X-Session',
        headerPrefix: '',
        refreshEndpoint: '/auth/refresh',
        refreshHeaders: const {'X-Device-Key': deviceKey},
        onTokenRefreshed: (_) async {},
      );

  test('the header AuthConfig names is redacted in the log and the tracker',
      () async {
    final seen = await everythingObserved(auth: customHeader());

    expect(seen, isNot(contains(token)));
    expect(seen, contains('X-Session: [REDACTED]'));
  });

  test('so are the headers of the refresh request', () async {
    final seen = await everythingObserved(auth: customHeader(), status: 401);

    expect(seen, contains('X-Device-Key: [REDACTED]'));
    expect(seen, isNot(contains(deviceKey)));
  });

  test('a list of your own does not lose it', () async {
    final seen = await everythingObserved(
      auth: customHeader(),
      tuneLogger: (c) => c.copyWith(redactedHeaders: ['X-Other']),
      tuneTracker: (c) => ErrorTrackingConfig(
          onError: c.onError, redactedHeaders: const ['X-Other']),
    );

    expect(seen, isNot(contains(token)));
  });

  test('X-Api-Key and Proxy-Authorization are redacted by default', () async {
    final seen = await everythingObserved(headers: {
      'x-api-key': 'synthetic-api-key',
      'Proxy-Authorization': 'synthetic-proxy-key',
      'X-Trace': 'visible',
    });

    expect(seen, isNot(contains('synthetic-api-key')));
    expect(seen, isNot(contains('synthetic-proxy-key')));
    expect(seen, contains('visible'),
        reason: 'only what carries a credential is withheld');
  });

  test('an empty list redacts nothing, as asked', () async {
    final seen = await everythingObserved(
      auth: customHeader(),
      tuneLogger: (c) => c.copyWith(redactedHeaders: []),
    );

    expect(seen, contains(token));
  });

  test('ErrorTrackingConfig.copyWith keeps what it is not given', () {
    Future<void> onError(Object e,
        {StackTrace? stackTrace,
        Map<String, dynamic>? extra,
        Map<String, String>? tags}) async {}
    void onBreadcrumb(Map<String, dynamic> data) {}
    final base = ErrorTrackingConfig(
      enabled: false,
      environment: 'staging',
      onError: onError,
      onBreadcrumb: onBreadcrumb,
      captureStatusCodes: const {418},
      captureRequestBody: true,
      captureResponseBody: true,
      redactedHeaders: const ['X-Mine'],
      redactUrls: false,
      maxBodyLength: 7,
    );

    for (final copy in [base.copyWith(), base.copyWith(maxBodyLength: 9)]) {
      expect(copy.enabled, isFalse);
      expect(copy.environment, 'staging');
      expect(copy.onError, same(base.onError));
      expect(copy.onBreadcrumb, same(base.onBreadcrumb));
      expect(copy.captureStatusCodes, {418});
      expect(copy.captureRequestBody, isTrue);
      expect(copy.captureResponseBody, isTrue);
      expect(copy.redactedHeaders, ['X-Mine']);
      expect(copy.redactUrls, isFalse);
    }
    expect(base.copyWith().maxBodyLength, 7);
    expect(base.copyWith(maxBodyLength: 9).maxBodyLength, 9);
  });
}

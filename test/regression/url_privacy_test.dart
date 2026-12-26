import 'dart:async';
import 'dart:io' as io;

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

/// The error tracker redacted query values; the log and the metrics, which see
/// the same addresses and are relayed to the same places, wrote them whole.
void main() {
  const secret = 'synthetic-query-secret';

  ResponseBody ok(RequestOptions options) => jsonResponse({}, 200);
  ResponseBody refused(RequestOptions options) => jsonResponse({}, 500);
  // What dart:io raises when the connection drops mid-body: its text ends with
  // the whole address.
  ResponseBody dropped(RequestOptions options) =>
      throw io.HttpException('Connection closed while receiving data',
          uri: options.uri);

  /// Everything the log and the metrics emitted for one request, the default
  /// printer's output included.
  Future<({String logged, String measured})> observe(
    String path,
    ResponseBody Function(RequestOptions options) answer, {
    LoggerConfig logger = const LoggerConfig(level: LogLevel.trace),
    bool redactUrls = true,
  }) async {
    final logged = <Object?>[];
    final measured = <Object?>[];
    void send(LoggerConfig config) => ApiClientFactory.create(
          baseUrl: 'https://api.test',
          httpClientAdapter: ScriptedAdapter((options, i) => answer(options)),
          loggerConfig: config,
          metricsConfig: MetricsConfig(
            redactUrls: redactUrls,
            onMetrics: (m) => measured.add(m.toMap()),
            onBreadcrumb: (b) => measured.add(b.toMap()),
          ),
        )
            .get<dynamic>(path)
            .then<void>((_) {}, onError: (Object _) {})
            .ignore();

    runZoned(
      () {
        send(logger);
        send(logger.copyWith(
            logHandler: (e) => logged.addAll([e.url, e.error, e.message])));
      },
      zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => logged.add(line)),
    );
    await pumpEventQueue();
    expect(logged, isNotEmpty);
    expect(measured, isNotEmpty);
    return (logged: logged.join('\n'), measured: measured.join('\n'));
  }

  for (final (outcome, answer) in [
    ('a success', ok),
    ('a 500', refused),
    ('a connection dropped mid-body', dropped),
  ]) {
    for (final path in [
      '/reset?token=$secret',
      'https://user:$secret@api.test/reset?token=$secret',
    ]) {
      test('$outcome on ${path.split(secret).first}… is reported without it',
          () async {
        final seen = await observe(path, answer);

        expect(seen.logged, isNot(contains(secret)));
        expect(seen.measured, isNot(contains(secret)));
        expect(seen.logged, contains('/reset?token=[REDACTED]'));
        expect(seen.measured, contains('/reset?token=[REDACTED]'));
      });
    }
  }

  test('redactUrls: false reports the address as it was sent', () async {
    final seen = await observe(
      '/reset?token=$secret',
      dropped,
      logger: const LoggerConfig(redactUrls: false),
      redactUrls: false,
    );

    expect(seen.logged,
        contains('✖ Error GET https://api.test/reset?token=$secret'));
    expect(seen.logged, contains('uri = https://api.test/reset?token=$secret'));
    expect(seen.measured, contains('path: /reset?token=$secret'));
    expect(
        seen.measured, contains('uri = https://api.test/reset?token=$secret'));
  });

  test('a value that is not UTF-8 does not fail the request', () async {
    final entries = <LogEntry>[];
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((options, i) => ok(options)),
      loggerConfig: LoggerConfig(logHandler: entries.add),
      metricsConfig: const MetricsConfig(),
    );

    expect((await client.get<dynamic>('/search?q=%E9')).statusCode, 200);
    expect(entries.first.url, 'https://api.test/search?q=[REDACTED]');
  });

  test('an address with nothing to withhold is left alone', () async {
    final seen = await observe('/users/42', refused);

    expect(seen.logged, contains('GET https://api.test/users/42 '));
    expect(seen.measured, contains('path: /users/42'));
    expect(seen.logged, isNot(contains('REDACTED')));
  });
}

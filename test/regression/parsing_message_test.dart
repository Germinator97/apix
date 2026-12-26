import 'dart:convert';

import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

void main() {
  test('a parsing failure does not quote the data it failed on', () async {
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter(
          (options, i) => jsonResponse({'born': 'synthetic-value'}, 200)),
    );

    await expectLater(
      client.getAndDecode<DateTime>(
          '/me', (json) => DateTime.parse(json['born'] as String)),
      throwsA(isA<ParsingException>()
          .having((e) => '$e ${e.message}', 'text',
              isNot(contains('synthetic-value')))
          .having((e) => e.message, 'message', contains('FormatException'))
          .having((e) => '${e.originalError}', 'originalError',
              contains('synthetic-value'))),
    );
  });

  test('nor does JSON that does not parse', () async {
    final reported = <Object>[];
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((options, i) => textResponse(
          '{"born": "synthetic-value", oops', 200,
          contentType: 'application/json')),
      errorTrackingConfig: ErrorTrackingConfig(
        onError: (e, {stackTrace, extra, tags}) async => reported.add('$e'),
      ),
    );

    await expectLater(
      // Decoded from text, as every response is on dio 5.4: decoded straight from
      // the bytes, the error has no source to quote.
      client.get<dynamic>(
        '/me',
        options: Options(responseDecoder: (bytes, _, __) => utf8.decode(bytes)),
      ),
      throwsA(isA<ParsingException>()
          .having((e) => '$e ${e.message}', 'text',
              isNot(contains('synthetic-value')))
          .having((e) => e.message, 'message', contains('FormatException'))
          .having((e) => '${e.originalError}', 'originalError',
              contains('synthetic-value'))),
    );
    expect('$reported', isNot(contains('synthetic-value')));
  });
}

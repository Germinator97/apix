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
}

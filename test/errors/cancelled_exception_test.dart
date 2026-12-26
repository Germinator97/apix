import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

void main() {
  for (final cacheConfig in [null, CacheConfig()]) {
    final path = cacheConfig == null ? 'direct' : 'deduplicated';

    test('a cancelled request throws a CancelledException ($path)', () async {
      final token = CancelToken();
      final client = ApiClientFactory.create(
        baseUrl: 'https://api.test',
        cacheConfig: cacheConfig,
        httpClientAdapter: ScriptedAdapter((options, i) {
          token.cancel('left the screen');
          return jsonResponse({}, 200);
        }),
      );

      await expectLater(
        client.get<dynamic>('/x', cancelToken: token),
        throwsA(isA<CancelledException>()
            .having((e) => e.message, 'message', 'Request cancelled')
            .having((e) => e.statusCode, 'statusCode', isNull)),
      );
    });
  }

  test('a failure nobody asked for is not one', () async {
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((options, i) => throw StateError('x')),
    );

    await expectLater(client.get<dynamic>('/x'),
        throwsA(allOf(isA<ApiException>(), isNot(isA<CancelledException>()))));
  });
}

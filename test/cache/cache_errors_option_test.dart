import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// What `CacheConfig.cacheErrors` says it needs, and what it does then.
void main() {
  for (final (cacheErrors, accepts, calls) in [
    (true, false, 2),
    (true, true, 1),
    (false, true, 2),
  ]) {
    test(
        'cacheErrors: $cacheErrors, validateStatus accepting: $accepts '
        '→ $calls calls for two reads', () async {
      final adapter =
          ScriptedAdapter((options, i) => jsonResponse({'n': i}, 404));
      final client = ApiClientFactory.create(
        baseUrl: 'https://api.test',
        cacheConfig: CacheConfig(
            strategy: CacheStrategy.cacheFirst, cacheErrors: cacheErrors),
        httpClientAdapter: adapter,
      );
      final options = accepts ? Options(validateStatus: (_) => true) : null;

      for (var i = 0; i < 2; i++) {
        final call = client.get<dynamic>('/x', options: options);
        if (accepts) {
          expect((await call).statusCode, 404);
        } else {
          await expectLater(call, throwsA(isA<NotFoundException>()));
        }
      }

      expect(adapter.callCount, calls);
    });
  }
}

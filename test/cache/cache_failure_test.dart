import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// `CacheFailure` is handed to the app's own logger, which prints it.
void main() {
  CacheFailure failure(String? key) => CacheFailure(
        operation: CacheOperation.write,
        key: key,
        error: 'disk full',
        stackTrace: StackTrace.empty,
      );

  test('a refused write prints no query value, and the key still has them',
      () async {
    final failures = <CacheFailure>[];
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((_, __) => jsonResponse({}, 200)),
      cacheConfig: CacheConfig(
        storage: FailingCacheStorage(),
        onCacheError: failures.add,
      ),
    );

    // The space matters: the key holds the value decoded.
    await client.get<dynamic>('/search',
        queryParameters: {'q': 'jean dupont', 'token': 'synthetic-secret'});

    final printed = failures.single.toString();
    for (final value in ['jean', 'dupont', 'synthetic-secret']) {
      expect(printed, isNot(contains(value)));
      expect(failures.single.key, contains(value));
    }
    expect(
        printed,
        startsWith(
            'CacheFailure(write GET:https://api.test/search?[REDACTED]):'));
  });

  test('a key with no query is printed whole, and none is left out', () {
    expect(failure('GET:https://api.test/x|v:0123').toString(),
        'CacheFailure(write GET:https://api.test/x|v:0123): disk full');
    expect(failure(null).toString(), 'CacheFailure(write): disk full');
  });
}

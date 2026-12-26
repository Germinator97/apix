import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import 'audit_harness.dart';

void main() {
  test('the tracker reads the error code where the caller does', () async {
    final tracked = <Object>[];
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      errorCodeKey: 'error_code',
      httpClientAdapter: ScriptedAdapter((options, i) =>
          jsonResponse({'error_code': 'STOCK_DOWN', 'code': 'other'}, 503)),
      errorTrackingConfig: ErrorTrackingConfig(
        onError: (e, {stackTrace, extra, tags}) async => tracked.add(e),
      ),
    );

    Object? caught;
    try {
      await client.get<dynamic>('/x');
    } on ApiException catch (e) {
      caught = e;
    }

    expect((caught! as ApiException).code, 'STOCK_DOWN');
    expect((tracked.single as ApiException).code, 'STOCK_DOWN');
  });
}

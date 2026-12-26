import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

Future<StackTrace> loadProfile(ApiClient client) async {
  try {
    await client.get<dynamic>('/profile');
  } on ApiException catch (_, stackTrace) {
    return stackTrace;
  }
  throw StateError('the request was meant to fail');
}

/// Trackers group by the top of the trace.
void main() {
  test('a failure is thrown from where the request was sent', () async {
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((options, i) => jsonResponse({}, 500)),
    );

    final trace = (await loadProfile(client)).toString();

    expect(trace.split('\n').first, isNot(contains('_execute')),
        reason: 'every failure of every endpoint used to start there');
    expect(trace, contains('loadProfile'));
  });
}

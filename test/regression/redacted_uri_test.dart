import 'package:apix/src/http/redacted_uri.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a path without a query comes back as written', () {
    expect(redactPath('/users/42'), '/users/42');
    expect(redactPath('http://[bad/reset'), 'http://[bad/reset');
  });

  test('a path that is no URI loses its query rather than leaking it', () {
    expect(redactPath('http://[bad/reset?token=abc'),
        'http://[bad/reset?[REDACTED]');
  });
}

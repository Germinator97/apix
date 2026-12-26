import 'package:apix/src/http/redacted_uri.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('names are decoded, listed once and sorted; values never appear', () {
    expect(
      redactQueryValues(Uri.parse(
          'https://api.test/x?b=1&filter%5Bname%5D=2&b=3&flag&bad%E9=4#top')),
      'https://api.test/x?b=[REDACTED]&bad%E9=[REDACTED]'
      '&filter[name]=[REDACTED]&flag=[REDACTED]#top',
    );
  });

  test('a path without a query comes back as written', () {
    expect(redactPath('/users/42'), '/users/42');
    expect(redactPath('http://[bad/reset'), 'http://[bad/reset');
  });

  test('a path that is no URI loses its query rather than leaking it', () {
    expect(redactPath('http://[bad/reset?token=abc'),
        'http://[bad/reset?[REDACTED]');
  });
}

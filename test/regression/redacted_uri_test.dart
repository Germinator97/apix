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

  test('credentials written before the host are withheld', () {
    const url = 'https://user:synthetic-password@api.test:8443/x';
    expect(redactPath(url), 'https://[REDACTED]@api.test:8443/x');
    expect(redactQueryValues(Uri.parse('$url?a=1')),
        'https://[REDACTED]@api.test:8443/x?a=[REDACTED]');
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

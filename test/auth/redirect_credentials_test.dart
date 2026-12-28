import 'package:apix/apix.dart';
import 'package:apix/src/auth/redirect_credentials.dart';
import 'package:dio/dio.dart' show RedirectRecord;
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

void main() {
  AuthConfig trusting(List<String>? hosts) => AuthConfig(
        tokenProvider: StubTokenProvider(),
        trustedHosts: hosts,
      );

  const api = 'https://api.example.test';

  bool follows(
    String header,
    String from,
    String to, {
    List<String>? trusted,
    String baseUrl = api,
  }) =>
      credentialFollows(
        header,
        from: Uri.parse(from),
        to: Uri.parse(to),
        baseUrl: baseUrl,
        auth: trusting(trusted),
      );

  /// No list, and lists that do not name the host of the API.
  const lists = <List<String>?>[
    null,
    [],
    ['files.example.test'],
  ];

  group('credentialFollows', () {
    test('any credential stays on the server it was sent to', () {
      for (final header in ['Authorization', 'X-Session', 'Cookie']) {
        for (final trusted in [null, <String>[]]) {
          expect(
            follows(header, '$api/a', 'https://API.example.test:443/b?c=d',
                trusted: trusted),
            isTrue,
            reason: '$header, trustedHosts: $trusted',
          );
        }
      }
    });

    test('without a list, none leaves it', () {
      for (final to in [
        'https://other.test/',
        'https://cdn.api.example.test/',
        'https://example.test/',
        'https://api.example.test:8443/',
        'http://api.example.test/',
      ]) {
        for (final header in ['Authorization', 'X-Session', 'Cookie']) {
          expect(follows(header, '$api/a', to), isFalse,
              reason: '$header to $to');
        }
      }
    });

    test('without an AuthConfig either', () {
      expect(
        credentialFollows('X-Api-Key',
            from: Uri.parse('$api/a'),
            to: Uri.parse('https://other.test/'),
            baseUrl: api),
        isFalse,
      );
    });

    test('with a list, the server it was sent to is not a reason to trust it',
        () {
      expect(
        follows('X-Session', 'https://other.test/a', 'https://third.test/b',
            trusted: ['files.example.test']),
        isFalse,
      );
    });

    test('from https to http, not even towards a listed host', () {
      // `trusts` only refuses this for a `baseUrl` in https.
      expect(
        follows('X-Session', 'https://files.example.test/a',
            'http://files.example.test/b',
            trusted: ['files.example.test'],
            baseUrl: 'http://api.example.test'),
        isFalse,
      );
    });

    // `Authorization` as any other header carrying the token, where dart:io
    // drops it. One line decides: see `singleServerCredentials`.
    group('Authorization goes further than dart:io lets it', () {
      for (final header in ['Authorization', 'X-Session', 'X-Api-Key']) {
        test('$header follows to a listed host', () {
          const to = 'https://files.example.test/b';
          expect(follows(header, '$api/a', to, trusted: ['files.example.test']),
              isTrue);
          expect(follows(header, '$api/a', to, trusted: ['example.test']),
              isFalse);
        });

        test('$header follows from http to https on the same host', () {
          const from = 'http://api.example.test/a';
          const to = 'https://api.example.test/a';
          for (final trusted in [
            ...lists,
            ['api.example.test'],
          ]) {
            expect(follows(header, from, to, baseUrl: from, trusted: trusted),
                isTrue,
                reason: 'trustedHosts: $trusted');
          }
        });
      }
    });

    test('from http to https, on any host and not only the one of baseUrl', () {
      for (final header in ['Authorization', 'X-Session', 'X-Api-Key']) {
        for (final trusted in lists) {
          expect(
              follows(header, 'http://partner.test/a', 'https://partner.test/a',
                  trusted: trusted),
              isTrue,
              reason: '$header, trustedHosts: $trusted');
        }
      }
    });

    test('http to https is the same host, on the default ports, and no more',
        () {
      for (final (from, to) in [
        ('http://api.example.test:8080/a', 'https://api.example.test/a'),
        ('http://api.example.test/a', 'https://api.example.test:8443/a'),
        ('http://api.example.test/a', 'http://api.example.test:443/a'),
        ('https://api.example.test:80/a', 'https://api.example.test/a'),
        ('http://api.example.test/a', 'https://www.api.example.test/a'),
        ('http://api.example.test/a', 'https://other.test/a'),
        ('https://api.example.test/a', 'http://api.example.test/a'),
      ]) {
        for (final trusted in lists) {
          expect(
              follows('X-Session', from, to, baseUrl: from, trusted: trusted),
              isFalse,
              reason: '$from → $to, trustedHosts: $trusted');
        }
      }
    });

    test('another scheme on the same port is another server', () {
      for (final (from, to) in [
        ('https://api.example.test:8443/a', 'http://api.example.test:8443/a'),
        ('http://api.example.test:8443/a', 'https://api.example.test:8443/a'),
      ]) {
        for (final header in ['Authorization', 'X-Session', 'Cookie']) {
          for (final trusted in lists) {
            expect(follows(header, from, to, baseUrl: from, trusted: trusted),
                isFalse,
                reason: '$header, $from → $to, trustedHosts: $trusted');
          }
        }
      }
    });

    test('a credential of one server never leaves it, whatever its case', () {
      const expected = {
        'cookie',
        'cookie2',
        'set-cookie',
        'www-authenticate',
        'proxy-authenticate',
        'proxy-authorization',
      };
      expect(singleServerCredentials, expected);
      for (final header in expected) {
        for (final name in [header, header.toUpperCase()]) {
          expect(
            follows(name, '$api/a', 'https://files.example.test/b',
                trusted: ['files.example.test']),
            isFalse,
            reason: name,
          );
          for (final trusted in [
            ...lists,
            ['api.example.test'],
          ]) {
            expect(
              follows(name, 'http://api.example.test/a',
                  'https://api.example.test/a',
                  trusted: trusted),
              isFalse,
              reason: '$name, trustedHosts: $trusted',
            );
          }
        }
      }
    });
  });

  group('credentialReachedAnswer', () {
    bool reached(List<String> locations, {List<String>? trusted}) =>
        credentialReachedAnswer(
          'Authorization',
          start: Uri.parse('$api/v1/start'),
          redirects: [
            for (final location in locations)
              RedirectRecord(302, 'GET', Uri.parse(location)),
          ],
          baseUrl: api,
          auth: trusting(trusted),
        );

    test('without a redirect, always', () {
      expect(reached([]), isTrue);
      expect(reached([], trusted: []), isTrue);
    });

    test('relative locations are the same server', () {
      expect(reached(['/v2/end', 'end?x=1'], trusted: []), isTrue);
    });

    test('a relative location is relative to the redirect before it', () {
      expect(reached(['https://other.test/a', '/b']), isFalse);
    });

    test('once left behind, it is not back with the first server', () {
      expect(reached(['https://other.test/a', '$api/end']), isFalse);
    });

    test('through a listed host, it is', () {
      expect(
        reached(['https://files.example.test/a', '$api/end'],
            trusted: ['files.example.test']),
        isTrue,
      );
    });
  });
}

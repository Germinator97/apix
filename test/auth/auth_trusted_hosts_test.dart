import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// dio ignores `baseUrl` when the path is a whole URL, so the token went to
/// whatever server the URL named.
void main() {
  /// The `Authorization` sent to [url], and how many refreshes its 401 caused.
  Future<({Object? header, int refreshes, int calls})> send(
    String url, {
    List<String>? trustedHosts,
    String baseUrl = 'https://api.test/v1',
    int status = 200,
    Map<String, dynamic>? headers,
  }) async {
    final tokens = StubTokenProvider(accessToken: 'token');
    var refreshes = 0;
    final adapter = ScriptedAdapter((options, i) => jsonResponse({}, status));
    final client = ApiClientFactory.create(
      baseUrl: baseUrl,
      httpClientAdapter: adapter,
      headers: headers,
      authConfig: AuthConfig(
        tokenProvider: tokens,
        trustedHosts: trustedHosts,
        onRefresh: (_) async {
          refreshes++;
          return true;
        },
      ),
    );
    await client.get<dynamic>(url).then<void>((_) {}, onError: (Object _) {});
    return (
      header: adapter.seen.first.headers['Authorization'],
      refreshes: refreshes,
      calls: adapter.callCount,
    );
  }

  test('by default the token goes everywhere, as it always has', () async {
    final r = await send('https://other.test/file', status: 401);
    expect(r.header, 'Bearer token');
    expect(r.refreshes, 1);
  });

  test('a list keeps it from any other server, and its 401 from refreshing',
      () async {
    final r = await send('https://other.test/x', trustedHosts: [], status: 401);
    expect(r.header, isNull);
    expect(r.refreshes, 0);
    expect(r.calls, 1);
  });

  test('the API itself is unaffected', () async {
    for (final url in ['/me', 'https://api.test/v2/me']) {
      final r = await send(url, trustedHosts: [], status: 401);
      expect(r.header, 'Bearer token', reason: url);
      expect(r.refreshes, 1, reason: url);
    }
  });

  test('which servers are trusted', () async {
    const hosts = ['Files.test', 'legacy.test:8443'];
    for (final (url, isTrusted) in [
      ('https://files.test/x', true),
      ('https://files.test:9000/x', true),
      ('https://legacy.test:8443/x', true),
      ('https://legacy.test/x', false),
      ('https://cdn.files.test/x', false),
      ('https://files.test.evil.test/x', false),
      ('https://files.test@evil.test/x', false),
      ('http://files.test/x', false),
      ('http://api.test/x', false),
      ('https://api.test:8443/x', false),
    ]) {
      final r = await send(url, trustedHosts: hosts);
      expect(r.header, isTrusted ? 'Bearer token' : isNull, reason: url);
    }
  });

  test('over http in development, a listed host is reached over http',
      () async {
    final r = await send('http://files.test/x',
        baseUrl: 'http://localhost:8080', trustedHosts: ['files.test']);
    expect(r.header, 'Bearer token');
  });

  test('a header the app sets itself is left alone', () async {
    final r = await send('https://other.test/x',
        trustedHosts: [], headers: {'Authorization': 'Basic mine'});
    expect(r.header, 'Basic mine');
  });

  test('copyWith keeps the list', () {
    final config =
        AuthConfig(tokenProvider: StubTokenProvider(), trustedHosts: const []);
    expect(config.copyWith(headerName: 'X').trustedHosts, isEmpty);
    expect(config.copyWith(trustedHosts: ['a']).trustedHosts, ['a']);
  });

  test('trusts() accepts any address until hosts are named', () {
    final config = AuthConfig(tokenProvider: StubTokenProvider());
    final elsewhere = Uri.parse('https://elsewhere.test/x');

    expect(config.trusts(elsewhere, baseUrl: 'https://api.test'), isTrue);
    expect(
      config.copyWith(trustedHosts: const []).trusts(elsewhere,
          baseUrl: 'https://api.test'),
      isFalse,
    );
  });
}

@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:apix/apix.dart';
import 'package:apix/testing.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// What the README says of certificates, against a TLS server on the loopback.
///
/// The server counts the bytes of **request** it reads: that is the only way to
/// tell a check made before anything is sent from one made after. Its
/// certificates are made for the test and thrown away with it.
void main() {
  late Directory directory;
  late _Identity expected;
  late _Identity other;

  setUpAll(() {
    directory = Directory.systemTemp.createTempSync('apix_tls_');
    expected = _Identity.create(directory, 'expected');
    other = _Identity.create(directory, 'other');
  });
  tearDownAll(() => directory.deleteSync(recursive: true));

  /// A client whose API answers `401`, and whose refresh goes to a server that
  /// presents [presented] through [adapter].
  Future<
      ({
        Object error,
        StubTokenProvider tokens,
        List<Object?> ended,
        _TlsServer server,
      })> refreshAgainst(
    _Identity presented,
    HttpClientAdapter adapter, {
    Future<void> Function(TokenProvider provider, Object? error)? onAuthFailure,
  }) async {
    final server = await _TlsServer.start(presented);
    addTearDown(server.close);
    addTearDown(() => adapter.close(force: true));
    final tokens =
        StubTokenProvider(accessToken: 'old', refreshToken: 'synthetic-ref');
    final ended = <Object?>[];
    final refreshUrl = 'https://localhost:${server.port}/auth/refresh';
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: _Routed(
        toServer: adapter,
        otherwise: ScriptedAdapter((_, __) => jsonResponse({}, 401)),
      ),
      authConfig: AuthConfig(
        tokenProvider: tokens,
        refreshEndpoint: refreshUrl,
        onAuthFailure: (provider, error) async {
          ended.add(error);
          await (onAuthFailure ?? (p, _) => p.clearTokens())(provider, error);
        },
      ),
    );

    final error = await client.get<dynamic>('/me').then<Object>(
          (_) => fail('the API only ever answers 401'),
          onError: (Object e) => e,
        );
    return (error: error, tokens: tokens, ended: ended, server: server);
  }

  group('validateCertificate runs once everything was sent', () {
    HttpClientAdapter refusing() => IOHttpClientAdapter(
          createHttpClient: () => HttpClient(context: expected.trusted()),
          validateCertificate: (_, __, ___) => false,
        );

    test('the refresh token has reached the server, and the session ends',
        () async {
      final r = await refreshAgainst(expected, refusing());

      expect(await r.server.received, contains('synthetic-ref'));
      expect(r.ended.single, _badCertificate);
      expect(r.tokens.accessToken, isNull);
      expect(r.error, isA<AuthException>());
    });

    test('onAuthFailure can keep the tokens, not spare the caller', () async {
      final r = await refreshAgainst(
        expected,
        refusing(),
        onAuthFailure: (provider, error) async {
          if (error is DioException &&
              error.type == DioExceptionType.badCertificate) {
            return;
          }
          await provider.clearTokens();
        },
      );

      expect(r.tokens.accessToken, 'old');
      expect(r.tokens.refreshToken, 'synthetic-ref');
      expect(r.error, isA<AuthException>());
    });
  });

  /// The two ways the README gives to check first, trusting [expected] only.
  final checks = <String, HttpClientAdapter Function()>{
    'a SecurityContext': () => IOHttpClientAdapter(
          createHttpClient: () => HttpClient(context: expected.trusted()),
        ),
    // Both authorities are trusted: only the comparison can refuse.
    'a connectionFactory': () => IOHttpClientAdapter(
          createHttpClient: () => HttpClient()
            ..findProxy = ((_) => 'DIRECT')
            ..connectionFactory = (uri, proxyHost, proxyPort) async {
              final task = await SecureSocket.startConnect(uri.host, uri.port,
                  context: expected.trusted(and: other));
              final checked = task.socket.then((socket) {
                if (expected.matches(socket.peerCertificate)) return socket;
                socket.destroy();
                throw const HandshakeException('Certificate not expected');
              });
              return ConnectionTask.fromSocket(checked, task.cancel);
            },
        ),
  };

  checks.forEach((name, adapter) {
    group('$name checks before anything is sent', () {
      test('another certificate: no byte of the request, session kept',
          () async {
        final r = await refreshAgainst(other, adapter());

        expect(await r.server.received, isEmpty);
        expect(r.ended, isEmpty, reason: 'onAuthFailure must not be called');
        expect(r.tokens.refreshToken, 'synthetic-ref');
        expect(
            r.error,
            isA<ApiException>()
                .having((e) => e, 'type', isNot(isA<AuthException>()))
                .having((e) => e.originalError, 'originalError',
                    isA<HandshakeException>()));
      });

      // Without this, a server that never counted anything would pass above.
      test('the expected one: the request goes through', () async {
        final r = await refreshAgainst(expected, adapter());

        expect(await r.server.received, contains('synthetic-ref'));
        // Answered 200, so the replay is what the API refused.
        expect(r.error, isA<UnauthorizedException>());
        expect(r.error, isNot(isA<AuthException>()));
        expect(r.ended, isEmpty);
      });
    });
  });
}

final _badCertificate = isA<DioException>()
    .having((e) => e.type, 'type', DioExceptionType.badCertificate);

/// A self-signed certificate for `localhost`, made by the `openssl` command.
class _Identity {
  _Identity._(this._certificate, this._key);

  factory _Identity.create(Directory directory, String name) {
    final path = '${directory.path}${Platform.pathSeparator}$name';
    File('$path.cnf').writeAsStringSync('''
[req]
distinguished_name=dn
x509_extensions=v3
prompt=no
[dn]
CN=localhost
O=$name
[v3]
subjectAltName=DNS:localhost
basicConstraints=critical,CA:TRUE
extendedKeyUsage=serverAuth
''');
    final made = Process.runSync('openssl', [
      ...['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2'],
      ...['-config', '$path.cnf'],
      ...['-keyout', '$path.key', '-out', '$path.pem'],
    ]);
    expect(made.exitCode, 0, reason: '${made.stderr}');
    return _Identity._(
      File('$path.pem').readAsBytesSync(),
      File('$path.key').readAsBytesSync(),
    );
  }

  final Uint8List _certificate;
  final Uint8List _key;

  /// What a client trusting this certificate, and no other authority, uses.
  SecurityContext trusted({_Identity? and}) {
    final context = SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificatesBytes(_certificate);
    if (and != null) context.setTrustedCertificatesBytes(and._certificate);
    return context;
  }

  SecurityContext get served => SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(_certificate)
    ..usePrivateKeyBytes(_key);

  bool matches(X509Certificate? certificate) {
    final body = LineSplitter.split(utf8.decode(_certificate))
        .where((line) => !line.startsWith('-----'))
        .join();
    return certificate != null && base64.encode(certificate.der) == body;
  }
}

/// Answers `200 {}` to its first connection, and keeps what it read.
class _TlsServer {
  _TlsServer._(this._socket) {
    _socket.listen(
      _serve,
      // A client that refuses the certificate shows up here, not as a socket.
      onError: (Object _) => _finish(),
    );
  }

  static Future<_TlsServer> start(_Identity identity) async =>
      _TlsServer._(await SecureServerSocket.bind(
          InternetAddress.loopbackIPv4, 0, identity.served));

  final SecureServerSocket _socket;
  final _read = BytesBuilder();
  final _over = Completer<String>();

  int get port => _socket.port;

  /// Every byte read by the time the first connection is over, as text.
  Future<String> get received => _over.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () => fail('no connection reached the server, or it is open'));

  void _serve(SecureSocket client) {
    client.listen(
      (chunk) {
        _read.add(chunk);
        if (_isWhole(latin1.decode(_read.toBytes()))) {
          client.write('HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n'
              'content-length: 2\r\nconnection: close\r\n\r\n{}');
          unawaited(client.close().then((_) {}, onError: (Object _) {}));
          _finish();
        }
      },
      onError: (Object _) => _finish(),
      onDone: () {
        client.destroy();
        _finish();
      },
    );
  }

  static bool _isWhole(String request) {
    final end = request.indexOf('\r\n\r\n');
    if (end < 0) return false;
    final length = RegExp(r'content-length: (\d+)', caseSensitive: false)
        .firstMatch(request);
    return length != null &&
        request.length - end - 4 >= int.parse(length.group(1)!);
  }

  void _finish() {
    if (!_over.isCompleted) _over.complete(latin1.decode(_read.toBytes()));
  }

  Future<void> close() => _socket.close();
}

/// Sends what is meant for the loopback to [toServer], the rest elsewhere.
class _Routed implements HttpClientAdapter {
  _Routed({required this.toServer, required this.otherwise});

  final HttpClientAdapter toServer;
  final HttpClientAdapter otherwise;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      (options.uri.host == 'localhost' ? toServer : otherwise)
          .fetch(options, requestStream, cancelFuture);

  @override
  void close({bool force = false}) {}
}

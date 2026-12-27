import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';

import '../regression/audit_harness.dart';

/// `ApiException.message` is the server's text, whatever the status — which is
/// why the README says not to show a `ServerException`'s to a user.
void main() {
  Future<HttpException> failWith(int status) async {
    final client = ApiClientFactory.create(
      baseUrl: 'https://api.test',
      httpClientAdapter: ScriptedAdapter((options, i) =>
          jsonResponse({'message': 'SQLSTATE[42P01] (synthetic)'}, status)),
    );
    try {
      await client.get<dynamic>('/x');
    } on HttpException catch (e) {
      return e;
    }
    fail('a $status must throw');
  }

  test('a 5xx carries it in a ServerException', () async {
    final error = await failWith(500);
    expect(error, isA<ServerException>());
    expect(error.message, 'SQLSTATE[42P01] (synthetic)');
  });

  test('a 4xx carries it in a ClientException', () async {
    final error = await failWith(422);
    expect(error, isA<ClientException>());
    expect(error.message, 'SQLSTATE[42P01] (synthetic)');
  });
}

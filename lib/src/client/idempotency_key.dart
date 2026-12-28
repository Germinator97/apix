import 'package:dio/dio.dart';

/// The header an idempotency key travels in.
const String _headerName = 'Idempotency-Key';

/// Extension to send an idempotency key with a write.
extension IdempotencyKeyExtension on Options {
  /// A copy of these options that sends [key] as `Idempotency-Key`.
  ///
  /// Usable wherever an `ApiClient` method takes `options`:
  ///
  /// ```dart
  /// final key = ApiClient.generateIdempotencyKey();
  /// await client.postAndDecode(
  ///   '/orders',
  ///   order.toJson(),
  ///   Order.fromJson,
  ///   options: Options().withIdempotencyKey(key),
  /// );
  /// ```
  ///
  /// The key identifies the operation, not the attempt: keep it and send it
  /// again when the user retries, take a new one for a new operation.
  ///
  /// **It does not enable any retry.** apix retries a `POST` or a `PATCH` only
  /// when asked, with `forceRetryKey` in `extra`; the key is what makes that
  /// safe, provided the server honours it. Every attempt carries the same key.
  ///
  /// The log and the error tracker show the key in clear, unless
  /// `Idempotency-Key` is among their `redactedHeaders`.
  ///
  /// Replaces an `Idempotency-Key` already in these headers, whatever its case.
  /// Throws an [ArgumentError] if [key] is blank or holds anything but
  /// printable ASCII, a line break for instance.
  Options withIdempotencyKey(String key) {
    // The message leaves the key out: it may end up in a log.
    if (key.trim().isEmpty) {
      throw ArgumentError('The idempotency key is empty.');
    }
    if (!_printableAscii.hasMatch(key)) {
      throw ArgumentError('The idempotency key must be printable ASCII on a '
          'single line: it is sent as an HTTP header.');
    }
    // dio merges names whatever their case, so this cannot send two.
    return copyWith(headers: {...?headers, _headerName: key});
  }

  static final RegExp _printableAscii = RegExp(r'^[ -~]+$');
}

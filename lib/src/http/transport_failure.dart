import 'dart:io' as io;

import '../errors/api_exception.dart';
import '../errors/network_exception.dart';

/// Whether [failure] is a transport failure: no usable answer came back.
///
/// True for every [NetworkException] — connection refused, timeouts, a
/// certificate the client would not accept — and for the low-level I/O errors
/// dio leaves untyped: a `Connection reset by peer` while the request is on
/// the wire arrives as `DioExceptionType.unknown` carrying a
/// `SocketException`, which the error mapper keeps in
/// [ApiException.originalError].
///
/// False for a cancellation, for any status the server did send, and for a
/// failure raised on the device before anything was sent.
bool isTransportFailure(ApiException failure) {
  if (failure is NetworkException) return true;
  if (failure.statusCode != null) return false;
  final cause = failure.originalError;
  return isDroppedConnection(cause) || cause is io.TlsException;
}

/// Whether [cause] is dart:io's word for a connection that failed or dropped.
///
/// TLS failures are not: the connection was made, and refused.
bool isDroppedConnection(Object? cause) =>
    cause is io.SocketException || cause is io.HttpException;

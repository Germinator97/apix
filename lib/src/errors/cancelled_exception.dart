import 'api_exception.dart';

/// Thrown when the caller cancelled the request through its `CancelToken`.
///
/// Nothing went wrong, so it is usually the one exception to ignore:
///
/// ```dart
/// try {
///   results = await client.getListAndDecodeData('/search', Result.fromJson,
///       cancelToken: token);
/// } on CancelledException {
///   return; // Replaced by the next keystroke.
/// } on ApiException catch (e) {
///   showError(e);
/// }
/// ```
class CancelledException extends ApiException {
  /// Creates a [CancelledException].
  const CancelledException({
    super.message = 'Request cancelled',
    super.originalError,
    super.stackTrace,
  });

  @override
  String toString() => 'CancelledException: $message';
}

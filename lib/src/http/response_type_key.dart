import 'package:dio/dio.dart';

/// The part of a cache or deduplication key that says what the body is decoded
/// into, or null for `ResponseType.json`, the default.
///
/// The same URL asked for as bytes and as JSON is two different answers: under
/// one key, a preview screen handed its `Uint8List` to the list that wanted a
/// `Map`. Null for JSON so that every key already stored stays valid.
String? responseTypeKey(RequestOptions options) =>
    options.responseType == ResponseType.json
        ? null
        : options.responseType.name;

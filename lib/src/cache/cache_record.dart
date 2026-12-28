import 'dart:convert';

import '../observability/observer_guard.dart';
import 'cache_entry.dart';
import 'cache_eviction.dart';

/// The text an entry is stored as, its key alongside.
///
/// Shared by the two built-in storages so that one `maxBytes` means the same
/// thing on both: what `FileCacheStorage` writes, `InMemoryCacheStorage` weighs.
String encodeCacheRecord(String key, CacheEntry entry) =>
    jsonEncode({'key': key, 'entry': entry.toJson()});

/// The weight of an encoded record: bytes, not characters.
int cacheRecordSize(String record) => utf8.encode(record).length;

/// Tells [callback] that a limit removed [key], whatever the callback does.
void notifyEviction(
  CacheEvictionCallback? callback,
  String key,
  EvictionReason reason,
) {
  if (callback == null) return;
  // An `async` callback is accepted where a `void` one is expected, and its
  // failure comes later, on a future nobody holds.
  final Object? Function(String, EvictionReason) observer = callback;
  guardObserver(() {
    final result = observer(key, reason);
    if (result is Future<Object?>) result.ignore();
  });
}

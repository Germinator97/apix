import 'cache_entry.dart';
import 'cache_eviction.dart';
import 'cache_record.dart';

/// Abstract interface for cache storage backends.
///
/// Implement this interface to provide custom storage for cached responses.
/// The default implementation uses in-memory storage.
///
/// Example:
/// ```dart
/// class SharedPrefsCacheStorage implements CacheStorage {
///   final SharedPreferences _prefs;
///
///   @override
///   Future<CacheEntry?> get(String key) async {
///     final json = _prefs.getString(key);
///     if (json == null) return null;
///     return CacheEntry.fromJson(jsonDecode(json));
///   }
///
///   // ... other methods
/// }
/// ```
abstract class CacheStorage {
  /// Retrieves a cached entry by key, **expired or not**.
  ///
  /// Returns null only when the key doesn't exist. Expiry is **not** a storage
  /// concern: `CacheInterceptor` decides what to do with a stale entry, because
  /// the right answer depends on the strategy — `cacheFirst` serves it while
  /// revalidating, `networkFirst` serves it only as an offline fallback, and
  /// `cacheOnly` refuses it.
  ///
  /// This used to be the storage's job, and that made the TTL a guarantee only
  /// as strong as the implementation: any backend that forgot to filter made
  /// `defaultTtl` silently inoperative. Implementations must now simply store
  /// and return.
  Future<CacheEntry?> get(String key);

  /// Stores a cache entry with the given key.
  Future<void> set(String key, CacheEntry entry);

  /// Removes a specific cache entry.
  Future<void> remove(String key);

  /// Clears all cached entries.
  Future<void> clear();

  /// Returns true if a **valid (non-expired)** entry exists for the key.
  ///
  /// Unlike [get], this one does filter on expiry — it answers "is there
  /// usable fresh data here?", which is the only question worth asking of a
  /// boolean.
  Future<bool> has(String key);

  /// Returns every stored key, **expired or not**, and removes nothing.
  ///
  /// Reading must not delete. Both built-in backends used to purge expired
  /// entries while walking, which made a listing destructive in a way its name
  /// gave no hint of — and destructive of the wrong thing: an expired entry is
  /// exactly what `networkFirst` serves when the network is gone, and what
  /// `cacheFirst` serves while it revalidates. Calling `getCacheKeys()` to see
  /// what was cached therefore threw away the offline fallback, silently,
  /// leaving a cache miss where there had been data.
  ///
  /// Use `CacheInterceptor.evictExpired()` when removing them is the intent.
  Future<List<String>> keys();

  /// Removes all entries matching the given pattern.
  ///
  /// The pattern can be a prefix (e.g., 'GET:https://api.com/users')
  /// or contain wildcards using '*' (e.g., 'GET:*/users/*').
  Future<int> removeWhere(bool Function(String key) predicate);

  /// Removes all entries whose keys start with the given prefix.
  Future<int> removeByPrefix(String prefix);
}

/// In-memory implementation of [CacheStorage].
///
/// Suitable for testing and short-lived caches that don't need persistence.
///
/// When [maxEntries] or [maxBytes] is set, the oldest entries are evicted when
/// the limit is exceeded (FIFO eviction), expired ones first.
class InMemoryCacheStorage implements CacheStorage {
  final Map<String, CacheEntry> _cache = {};

  /// Weight of each entry, filled only when [maxBytes] is set.
  final Map<String, int> _sizes = {};

  /// Sum of [_sizes].
  int _totalBytes = 0;

  /// Maximum number of entries to keep. `null` means unlimited.
  final int? maxEntries;

  /// Maximum total weight of the entries, in bytes. `null` means unlimited.
  ///
  /// An entry weighs its key, body and headers written as UTF-8 JSON — what
  /// `FileCacheStorage` would write for it. The memory it takes differs.
  ///
  /// An entry that weighs more than the limit on its own is not stored.
  final int? maxBytes;

  /// Called for each entry a limit evicts or refuses — see [EvictionReason],
  /// and [CacheEvictionCallback] for what it may do.
  final CacheEvictionCallback? onEviction;

  /// Creates an [InMemoryCacheStorage] with optional limits.
  InMemoryCacheStorage({this.maxEntries, this.maxBytes, this.onEviction})
      : assert(maxBytes == null || maxBytes > 0,
            'maxBytes must be positive, or null to disable the limit');

  @override
  Future<CacheEntry?> get(String key) async {
    // Expired entries are returned, not purged: the interceptor needs them to
    // serve stale-while-revalidating and offline fallbacks. See [CacheStorage.get].
    return _cache[key];
  }

  @override
  Future<void> set(String key, CacheEntry entry) async {
    final limit = maxBytes;
    if (limit != null) {
      final size = cacheRecordSize(encodeCacheRecord(key, entry));
      if (size > limit) {
        _drop(key);
        notifyEviction(onEviction, key, EvictionReason.oversized);
        return;
      }
      _totalBytes += size - (_sizes[key] ?? 0);
      _sizes[key] = size;
    }
    _cache[key] = entry;
    _evictIfNeeded(key);
  }

  /// Removes an entry and its weight.
  void _drop(String key) {
    _cache.remove(key);
    _totalBytes -= _sizes.remove(key) ?? 0;
  }

  bool get _isOverBytes => maxBytes != null && _totalBytes > maxBytes!;

  bool get _isWithinLimits =>
      !_isOverBytes && (maxEntries == null || _cache.length <= maxEntries!);

  /// Evicts entries until the cache is within [maxEntries] and [maxBytes].
  ///
  /// Expired entries go first — they are the ones least likely to be served
  /// again — then the oldest inserted (FIFO). Evicting purely by insertion
  /// order would drop a fresh entry while keeping a stale one.
  void _evictIfNeeded(String written) {
    if (_isWithinLimits) return;

    // Rewriting a key leaves it where it was, so a body that grew can pass
    // [maxBytes] while being the oldest: the entry just written goes last.
    final candidates = [..._cache.keys.where((key) => key != written), written];
    final evicted = <(String, EvictionReason)>[];

    for (final key in candidates) {
      if (_isWithinLimits) break;
      if (!_cache[key]!.isExpired) continue;
      _drop(key);
      evicted.add((key, EvictionReason.expired));
    }

    for (final key in candidates) {
      if (_isWithinLimits) break;
      if (!_cache.containsKey(key)) continue;
      final reason = _isOverBytes
          ? EvictionReason.maxBytesExceeded
          : EvictionReason.maxEntriesExceeded;
      _drop(key);
      evicted.add((key, reason));
    }

    // Once everything is settled: the callback may use the storage.
    for (final (key, reason) in evicted) {
      notifyEviction(onEviction, key, reason);
    }
  }

  @override
  Future<void> remove(String key) async {
    _drop(key);
  }

  @override
  Future<void> clear() async {
    _cache.clear();
    _sizes.clear();
    _totalBytes = 0;
  }

  @override
  Future<bool> has(String key) async {
    final entry = _cache[key];
    // Filters explicitly rather than delegating to [get], which no longer
    // rejects expired entries.
    return entry != null && entry.isValid;
  }

  @override
  Future<List<String>> keys() async {
    // Returns expired entries and removes nothing — see [CacheStorage.keys].
    return _cache.keys.toList();
  }

  @override
  Future<int> removeWhere(bool Function(String key) predicate) async {
    final keysToRemove = _cache.keys.where(predicate).toList();
    keysToRemove.forEach(_drop);
    return keysToRemove.length;
  }

  @override
  Future<int> removeByPrefix(String prefix) async {
    return removeWhere((key) => key.startsWith(prefix));
  }

  /// Returns the current number of cached entries.
  int get length => _cache.length;
}

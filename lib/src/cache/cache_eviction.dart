/// Why a storage limit chased an entry out, or kept it out.
///
/// Handed to [CacheEvictionCallback]. There is no value for an entry *you*
/// removed: `remove()`, `clear()` and the invalidations of `CacheInterceptor`
/// are not reported, so what the callback counts is the pressure on the cache.
/// One exception, with `FileCacheStorage`: an entry you remove while a limit is
/// evicting it may still be reported.
enum EvictionReason {
  /// The storage held more than `maxEntries`, and this entry was the oldest.
  maxEntriesExceeded,

  /// The entries weighed more than `maxBytes`, and this one was the oldest.
  ///
  /// Also the reason given when both limits were passed at once.
  maxBytesExceeded,

  /// The entry alone weighs more than `maxBytes`: it was not stored.
  ///
  /// The one stored before it under the same key is gone too, or it would be
  /// served from then on with nothing to replace it.
  oversized,

  /// A limit was passed and this entry, past its TTL, went first.
  ///
  /// An entry that merely expires is not reported: it stays stored, for the
  /// strategies that serve it when the network is gone.
  expired,
}

/// Signature for the `onEviction` of `InMemoryCacheStorage` and
/// `FileCacheStorage`.
///
/// Called during `set()`, once per entry, after the storage is back within its
/// limits. A callback that throws, or returns a future that fails, is ignored.
///
/// Once per entry holds within one storage: two `FileCacheStorage` on the same
/// directory, in two isolates for instance, may both report the same one.
///
/// Reading the storage and removing from it are safe here. So is writing one
/// entry of your own, always under the same key, fresh and within `maxBytes`,
/// even when it is the one reported. Never write back any other entry reported,
/// nor a new key each time: such a write can call this again, over and over.
///
/// The key holds the query values of the request in clear, like every cache key:
/// cut it at the `?` before sending it anywhere.
typedef CacheEvictionCallback = void Function(
  String key,
  EvictionReason reason,
);

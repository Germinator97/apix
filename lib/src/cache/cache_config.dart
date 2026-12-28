import '../http/redacted_uri.dart';
import 'cache_storage.dart';

/// A response served from storage rather than from the network.
///
/// Handed to [CacheConfig.onCacheHit], which exists because nothing else in
/// apix can report one. A hit is resolved from `onRequest`, which ends the
/// chain before the logger, the metrics and the tracing interceptor are
/// reached — deliberately, since a cached response spent no time on the
/// network and a span opened for it would never be closed. The cost of that
/// choice is that the *fastest* requests are the ones missing from every
/// dashboard, and that the cache's own hit rate is invisible from the
/// observability the package provides. This closes it without moving anything
/// in the chain.
class CacheHit {
  /// The storage key the body came from.
  final String key;

  /// The HTTP method of the request that was answered.
  final String method;

  /// The URI of the request that was answered.
  final Uri uri;

  /// Whether the body handed back was past its TTL.
  ///
  /// True in the two situations apix knowingly serves expired data:
  /// `cacheFirst` answering instantly while it revalidates behind, and the
  /// offline fallback of `networkFirst` / `httpCacheAware`. A hit rate that
  /// counts these together with fresh ones is measuring two different things.
  final bool isStale;

  /// The status code stored with the entry.
  final int statusCode;

  /// Creates a [CacheHit].
  const CacheHit({
    required this.key,
    required this.method,
    required this.uri,
    required this.isStale,
    required this.statusCode,
  });

  @override
  String toString() =>
      'CacheHit($method ${uri.path}${isStale ? ' stale' : ''} [$statusCode])';
}

/// Signature for [CacheConfig.onCacheHit].
typedef CacheHitHandler = void Function(CacheHit hit);

/// What the cache was doing when the storage backend refused.
enum CacheOperation {
  /// Reading an entry, on any strategy.
  read,

  /// Writing an entry after a response.
  write,
}

/// A storage failure the cache absorbed.
///
/// Handed to [CacheConfig.onCacheError]. Falling back to the network is the
/// right behaviour and does not change; what changes is that it stops being
/// silent.
///
/// The failure it exists for is not the noisy kind. A `CacheStorage` that
/// refuses every operation — a revoked directory permission, a rotated
/// encryption key, a full disk — degrades the client to "no cache" and keeps
/// working. Every request succeeds, every test passes, and the only symptom is
/// traffic nobody is measuring. Without a channel there is no moment at which
/// anyone could find out.
class CacheFailure {
  /// Whether the read or the write side refused.
  final CacheOperation operation;

  /// The entry key involved, when the failure happened against one.
  ///
  /// Holds the query values of the request in clear, unlike [toString].
  final String? key;

  /// What the storage threw.
  final Object error;

  /// Where it threw.
  final StackTrace stackTrace;

  /// Creates a [CacheFailure].
  const CacheFailure({
    required this.operation,
    required this.error,
    required this.stackTrace,
    this.key,
  });

  @override
  String toString() => 'CacheFailure(${operation.name}'
      '${key == null ? '' : ' ${_withoutQuery(key!)}'}): $error';

  /// [key] cut at its `?`.
  ///
  /// Not `redactUrlsIn`: a key holds the values decoded, and one with a space in
  /// it would be withheld up to that space only.
  static String _withoutQuery(String key) {
    final query = key.indexOf('?');
    return query < 0 ? key : '${key.substring(0, query)}?$redactedValue';
  }
}

/// Signature for [CacheConfig.onCacheError].
typedef CacheErrorHandler = void Function(CacheFailure failure);

/// Cache strategy options.
///
/// Only [cacheFirst] and [networkFirst] can hand back data that is past its
/// TTL; both flag it with `response.isStale`.
enum CacheStrategy {
  /// Serve the cache immediately, then update from the network
  /// (stale-while-revalidate).
  ///
  /// A valid entry is returned as-is and costs no request. An **expired** one
  /// is returned too — flagged `isStale` — while a single background request
  /// refreshes it. The caller never waits on the network when an entry exists.
  ///
  /// Network volume is the same as blocking on expiry would be; only the
  /// waiting disappears. In exchange, the body may be older than [
  /// CacheConfig.defaultTtl]: where that is unacceptable — a stock level, a
  /// quota, an authorisation — use [networkFirst], or surface `isStale` in
  /// the UI.
  cacheFirst,

  /// Try network first, fall back to cache when the network has failed.
  ///
  /// "Failed" means no response came back — connection, timeout, or any error
  /// that carries none —, the server answered `5xx`, or it answered `2xx` with
  /// JSON that cannot be read, cut short for instance. A `4xx` is an answer: it
  /// reaches the caller as its typed exception, never as the old body. A
  /// cancelled request is not answered from the cache either.
  ///
  /// An interceptor of yours that refuses a request must therefore say what it
  /// means: rejecting without a `response` reads as "offline" and is answered
  /// from the cache, rejecting with one is judged on its status.
  ///
  /// The fallback serves whatever is cached, expired included, because stale
  /// data beats no data when the network is gone; it is flagged `isStale` when
  /// so. This is the strategy to pick when freshness matters, since the cache
  /// is only ever consulted after the network has failed.
  networkFirst,

  /// Respect HTTP cache headers (Cache-Control, ETag, etc).
  ///
  /// Freshness is the server's call: a `304 Not Modified` serves the cached
  /// body as fresh regardless of the local TTL. Falls back to the cache in the
  /// same cases as [networkFirst].
  httpCacheAware,

  /// Always use network, never read or serve the cache.
  networkOnly,

  /// Serve the cache or fail — never any network.
  ///
  /// Never returns an expired entry: with no network to fall back on,
  /// honouring [CacheConfig.defaultTtl] is the only thing that keeps it
  /// meaningful. A miss and an expiry both raise `CacheException`.
  cacheOnly,
}

/// Configuration for cache behavior.
///
/// Example:
/// ```dart
/// final config = CacheConfig(
///   storage: InMemoryCacheStorage(),
///   strategy: CacheStrategy.networkFirst,
///   defaultTtl: Duration(minutes: 5),
/// );
/// ```
class CacheConfig {
  /// The storage backend for cached responses.
  final CacheStorage storage;

  /// The default caching strategy.
  final CacheStrategy strategy;

  /// Default time-to-live for cached entries.
  final Duration defaultTtl;

  /// Whether to cache error responses.
  ///
  /// Only the ones dio hands over as responses, so this needs a
  /// `validateStatus` that accepts them, on the call or on `client.dio`. With
  /// dio's default a `4xx` is thrown, and an exception is never cached.
  final bool cacheErrors;

  /// HTTP methods that should be cached.
  final List<String> cacheableMethods;

  /// Whether to deduplicate identical concurrent requests.
  final bool enableDeduplication;

  /// HTTP methods that should be deduplicated.
  final List<String> deduplicateMethods;

  /// Request headers whose value scopes a cache entry to whoever sent it.
  ///
  /// **Defaults to `['Authorization']`, and that default is load-bearing.**
  /// Without it the cache key is `method + url + query` and nothing else, so
  /// two different users on the same device share every entry: log out, log
  /// back in as someone else, and `GET /me` is served the previous account's
  /// body. With `FileCacheStorage` that survives process restarts, so the leak
  /// outlives the session that created it.
  ///
  /// Values are never stored — only a truncated digest of them reaches the key
  /// (see `varyFingerprint`), because cache keys are deliberately left in clear
  /// text even by `EncryptedCacheStorage`.
  ///
  /// Set to `const []` to opt out and restore the pre-5.0 key. Do that only
  /// where responses genuinely do not depend on the caller — a public price
  /// list, a static catalogue.
  ///
  /// ## Two consequences worth knowing
  ///
  /// A **token refresh changes the fingerprint**, so entries cached under the
  /// old access token stop being hit. That is a cache miss, never a wrong
  /// answer. Where it matters, vary on a header carrying a stable identity
  /// (`['X-User-Id']`) instead of the bearer token.
  ///
  /// The header must already be **on the request** when the cache reads it.
  /// `ApiClientFactory` installs `AuthInterceptor` before `CacheInterceptor`
  /// precisely so it is. Wiring the cache by hand *before* auth would scope
  /// nothing — and scoping nothing looks exactly like working.
  final List<String> varyHeaders;

  /// Called each time a response is answered from storage.
  ///
  /// The only way to see a cache hit from outside the cache. `LoggerConfig`,
  /// `MetricsConfig` and `TracingConfig` never observe one — see [CacheHit] for
  /// why, and why moving them in the chain would be worse.
  ///
  /// Guarded like every other consumer callback: a handler that throws cannot
  /// fail the request it was only meant to watch.
  ///
  /// ```dart
  /// cacheConfig: CacheConfig(
  ///   onCacheHit: (hit) => metrics.increment(
  ///     hit.isStale ? 'cache.stale' : 'cache.fresh',
  ///   ),
  /// )
  /// ```
  final CacheHitHandler? onCacheHit;

  /// Called when the storage backend refuses an operation.
  ///
  /// The cache falls back to the network on any storage failure, which is the
  /// right answer and is unchanged. What was missing is any way to learn that
  /// it is happening: the three `catch` blocks in `CacheInterceptor` swallowed
  /// the exception and passed the request through, so a backend that refuses
  /// *every* operation degraded the client to "no cache" permanently and
  /// silently. Every request still succeeds. Nothing fails, nothing is logged,
  /// and the only symptom is traffic nobody is measuring.
  ///
  /// Guarded like every other consumer callback.
  ///
  /// ```dart
  /// cacheConfig: CacheConfig(
  ///   storage: FileCacheStorage(dir),
  ///   onCacheError: (failure) => Sentry.captureException(
  ///     failure.error,
  ///     stackTrace: failure.stackTrace,
  ///   ),
  /// )
  /// ```
  final CacheErrorHandler? onCacheError;

  /// Creates a [CacheConfig] with the given parameters.
  CacheConfig({
    CacheStorage? storage,
    this.strategy = CacheStrategy.networkFirst,
    this.defaultTtl = const Duration(minutes: 5),
    this.cacheErrors = false,
    this.cacheableMethods = const ['GET'],
    this.enableDeduplication = true,
    this.deduplicateMethods = const ['GET'],
    this.varyHeaders = const ['Authorization'],
    this.onCacheHit,
    this.onCacheError,
  }) : storage = storage ?? InMemoryCacheStorage();

  /// Returns true if the given HTTP method should be cached.
  bool shouldCache(String method) =>
      cacheableMethods.contains(method.toUpperCase());

  /// Returns true if the given HTTP method should be deduplicated.
  bool shouldDeduplicate(String method) =>
      enableDeduplication && deduplicateMethods.contains(method.toUpperCase());

  /// Creates a copy with updated fields.
  CacheConfig copyWith({
    CacheStorage? storage,
    CacheStrategy? strategy,
    Duration? defaultTtl,
    bool? cacheErrors,
    List<String>? cacheableMethods,
    bool? enableDeduplication,
    List<String>? deduplicateMethods,
    List<String>? varyHeaders,
    CacheHitHandler? onCacheHit,
    CacheErrorHandler? onCacheError,
  }) {
    return CacheConfig(
      storage: storage ?? this.storage,
      strategy: strategy ?? this.strategy,
      defaultTtl: defaultTtl ?? this.defaultTtl,
      cacheErrors: cacheErrors ?? this.cacheErrors,
      cacheableMethods: cacheableMethods ?? this.cacheableMethods,
      enableDeduplication: enableDeduplication ?? this.enableDeduplication,
      deduplicateMethods: deduplicateMethods ?? this.deduplicateMethods,
      varyHeaders: varyHeaders ?? this.varyHeaders,
      onCacheHit: onCacheHit ?? this.onCacheHit,
      onCacheError: onCacheError ?? this.onCacheError,
    );
  }

  @override
  String toString() {
    return 'CacheConfig(strategy: $strategy, '
        'defaultTtl: $defaultTtl, '
        'cacheErrors: $cacheErrors, '
        'cacheableMethods: $cacheableMethods, '
        'enableDeduplication: $enableDeduplication, '
        'varyHeaders: $varyHeaders)';
  }
}

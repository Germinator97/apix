## 6.2.0

### Added

* `maxBytes` and `onEviction` on `InMemoryCacheStorage` and `FileCacheStorage`, off
  by default: the total size of the entries is bounded, and each entry a limit
  removes or refuses is reported with an `EvictionReason`.
* `Options.withIdempotencyKey` and `ApiClient.generateIdempotencyKey()`. The key
  does not enable a retry: for a `POST` or a `PATCH`, add
  `extra: {forceRetryKey: true}`.

### Docs

* README and `AuthConfig.trustedHosts`: a listed host never receives a header from
  `https` to `http`. Nothing changes in the code.
* 6.1.2 says Dart dropped `Authorization` towards every host of `trustedHosts`: Dart
  already sent it to a subdomain of the first server, same scheme and port.

## 6.1.2

### Fixed

* A redirect to another server (scheme, host or port) no longer takes these headers
  there: the one `headerName` names, `refreshHeaders`, `Authorization`, `X-Api-Key`,
  `Cookie` and `Proxy-Authorization`. A secret under any other name still follows.
* All but the last two still follow to a host of `trustedHosts` (never from `https`
  to `http`) and, whatever `trustedHosts` says, from `http` to `https` on the same
  host (default ports). For `Authorization` this is new: Dart dropped it in both
  cases.
* `Cookie` never follows, `trustedHosts` or not: a cookie session shared between
  subdomains no longer survives a redirect from one to another.
* A token refresh redirected to a server you did not declare loses `refreshHeaders`:
  if that server answers `401`, the user is signed out. Name it in `trustedHosts`,
  along with every other host that needs the token.
* None of this applies on the web, where the browser follows the redirects itself,
  and it is not tested with native adapters (Cronet, Cupertino).
* On a request that carries one of those headers, apix follows the redirects itself.
  `Response.realUri` and `redirects` are always whole addresses; `validateCertificate`
  is called for each server; the second server out of reach is a
  `ConnectionException` or a `TimeoutException`, no longer a plain `ApiException`; a
  `3xx` scripted by a fake adapter is followed. Once a redirect is followed,
  `receiveTimeout` also counts the time a request without a body took to connect.
* `client.dio.httpClientAdapter` is no longer the very object passed as
  `httpClientAdapter`: casting it back to your own type throws, so keep a reference
  to yours. On those requests, yours receives a copy of the `RequestOptions`, with
  `followRedirects: false`. The default one is still an `IOHttpClientAdapter`;
  assigning another after creation removes the protection above.
* A `401` from a server reached through a redirect the token may not follow no longer
  starts a refresh.

### Docs

* README and `AuthConfig.trustedHosts`: what follows a redirect and what does not.

## 6.1.1

### Fixed

* A token refresh no longer hangs, and every `401` after it, when `onRefresh` or
  `onTokenRefreshed` sends the request that is waiting for it and deduplication is
  on, as it is by default with a `cacheConfig`. Requests a refresh sends are no
  longer deduplicated.
* The answer to a request already sent when you call `clearCache()` or an
  `invalidate…` is no longer kept, whichever entry you aimed at. Its caller still
  gets it, but an older entry the invalidation did not remove may stay, and be
  served again without a network call until it expires (`cacheFirst`,
  `httpCacheAware`). On sign-out, clear the tokens before the cache: a request sent
  after `clearCache()` is stored as usual.
* A `400 invalid_grant` received as bytes ends the session. With a `responseType`
  of `bytes` and an answer not labelled JSON, it was kept for good.
* The same `RequestOptions` sent again with `client.dio.fetch` after a token
  refresh is refreshed, and retried, again. `AuthInterceptor.isAuthRetryKey` is
  therefore no longer in the `extra` of the final response.
* `CacheFailure.toString()` no longer prints the query values of the request;
  `CacheFailure.key` still has them.

### Docs

* README: keeping the tokens when `validateCertificate` refuses the server of a
  refresh, and checking a certificate before anything is sent, which
  `validateCertificate` does not do.
* README: cancel the requests in flight before another account signs in, and turn
  `captureFailedRequests` off on `SentrySetupOptions`, not in `configureOptions`.

## 6.1.0

### Added

* `RetryConfig.retryOnConnectionError` (off by default): a `GET` or `HEAD` whose
  connection failed or dropped is retried. Not timeouts, not TLS failures.
* `AuthConfig.trustedHosts` (off by default): the token is sent, and a `401`
  refreshed, only for the origin of `baseUrl` and the hosts listed. Without it, a
  request to a whole URL carries the token to any server.
* `CancelledException`, thrown when the caller cancelled the request. It extends
  `ApiException`, which was thrown before with the same message.
* `LoggerConfig.redactUrls` and `MetricsConfig.redactUrls`, `true` by default —
  see Observability below.
* `ErrorTrackingConfig.copyWith`.
* For interceptors of your own: `AuthConfig.trusts`,
  `ErrorTrackingInterceptor.errorCodeKey`, `renderUrl` and `renderError` on
  `LoggerConfig` and `MetricsConfig`, `renderPath` on `MetricsConfig` and
  `ErrorTrackingConfig`.

### Fixed

**Cache**

* The fallback of `networkFirst` and `httpCacheAware` answers when no response came
  back (connection, timeout, an error of your own interceptor that carries none),
  on a `5xx` and on a success whose JSON cannot be read. Any `4xx` and a
  cancellation now throw; they came back as a `200` carrying the old body. Only a
  `401` whose token refresh could not be answered (no connection, a `5xx`) still
  falls back.
* `isStale` stays true for as long as the network is gone, instead of turning
  false on the second offline read.
* A response marked `Cache-Control: no-store` is stored by no strategy and drops
  the entry kept before it; only `httpCacheAware` honoured it. `Set-Cookie` is no
  longer stored, so it is absent from a cached response.
* `cacheFirst` sends one background revalidation per entry, not one per read; its
  answer no longer comes back after `clearCache()` or an `invalidate…`, and a
  storage failure there reaches `onCacheError`.
* Cancelling a request no longer cancels the identical ones deduplicated with it.
* The same URL requested as bytes and as JSON no longer shares an entry or a
  deduplicated request. Entries of a `responseType` other than `json` are fetched
  again once.
* `invalidateUrl` works with a `baseUrl` ending in `/`.
* `CacheInterceptor.invalidate(key)` also removes an entry past its TTL; it left it,
  and the offline fallback served it.
* Two `FileCacheStorage` on one directory no longer lose a write when both store
  the same key at once.

**Auth**

* A token refresh the server could not answer no longer signs the user out: on
  `408`, `429`, `5xx` and a `400` other than `{"error": "invalid_grant"}`,
  `onAuthFailure` is not called and the waiting requests receive **the refresh's
  own exception** (`ServerException`, `TooManyRequestsException`,
  `ClientException`) instead of an `AuthException`. Every other status (`401`,
  `403`, `404`, `409`, `410`, `419`, `422`…), `false`, any other exception without
  a status and a token storage failure still end the session. In `onRefresh`, let
  the `DioException` out.
* Nor does a connection that drops while the refresh request is on the wire: the
  waiting requests receive an `ApiException` whose `originalError` is the
  `SocketException`.
* Nor does a secure connection that drops while being negotiated, or whose
  certificate the device refuses: nothing was sent. The waiting requests receive an
  `ApiException` whose `originalError` is the `HandshakeException`. A certificate
  refused by dio's `validateCertificate` still ends the session: dio calls it after
  the exchange, once the refresh token has reached that server. Except when your
  `onRefresh` calls through an `ApiClient`: it throws a `NetworkException`, and the
  session is kept, as in 6.0.0.
* **To do if your server refuses a dead refresh token with another `400`**
  (`{"message": "invalid refresh token"}`): the user is no longer signed out and
  stays on `ClientException`s. Answer `401` or `{"error": "invalid_grant"}`;
  failing that, use `onRefresh` and return `false` for that answer.
* With `refreshEndpoint` and `onTokenRefreshed`, signing out, or in as someone else,
  during a refresh is no longer undone by its answer: the waiting requests fail with
  an `AuthException`, without `onAuthFailure`. With `refreshEndpoint`, a **refused**
  refresh, with or without `onTokenRefreshed`, still calls `onAuthFailure`, unless
  the store holds another refresh token by then: that is someone else's session.
  When you save the tokens elsewhere, in `onRefresh` or in an interceptor, check
  first that the refresh token in store is still the one you sent.
* Store the new tokens in one place. With `onTokenRefreshed` **and** an interceptor
  that also stores them, a rotated refresh token looks like another sign-in and
  every refresh fails with an `AuthException`: keep one of the two.
* A `401` that arrives once the token was renewed replays the request with the new
  token instead of refreshing a second time.
* A request sent through the same client from `onRefresh`, `onTokenRefreshed` or
  `onAuthFailure` no longer hangs when it gets a `401`.
* `SecureTokenProvider.saveTokens` writes the refresh token first: an app killed
  between the two writes kept one the server had already replaced.

**Observability**

* Query values are redacted in the log and the metrics, as they were in the error
  tracker. `redactUrls: false` on either config restores the raw address.
* `AuthConfig.headerName` and the names in `refreshHeaders` are redacted in the log
  and the error tracker; the default list gains `Proxy-Authorization` and
  `X-Api-Key`. An empty list still redacts nothing.
* The error tracker also redacts a query written into `path` and `user:password@`,
  and receives failures whose query is not UTF-8.
* A cancelled request is no longer sent to the error tracker. It is logged and
  measured, also when it was deduplicated: it gave no metric, and its trace span
  was never closed. It counts as a failure, so failure rates can rise with nothing
  having got worse.
* `SentrySetup`'s network-noise filter lets through refused certificates, and errors
  of the app whose message mentions a connection. Expect new events.
* With a `logHandler`, `LogLevel.trace` no longer prints headers and bodies to the
  console: the handler receives all of it, in the `LogEntry`.
* The error tracker receives the same `ApiException.code` as the caller when
  `errorCodeKey` is set.
* `ParsingException.message` names the type of the error and no longer quotes its
  text, which can hold the data; `originalError` still has it.
* An `ApiException` carries the stack trace of the request, not of `ApiClient`.

**Client**

* `…DecodeDataOrNull` returns `null` on an empty list, which is how PHP writes an
  empty object; it threw a `ParsingException`.
* A map holding a `MultipartFile` is sent as `multipart/form-data`; it failed to
  encode as JSON.
* Cancelling a request that is waiting to be retried ends it at once.
* The same `RequestOptions` sent again with `client.dio.fetch` is retried again.

### Docs

* Flutter 3.44 and Swift Package Manager, required since 6.0.0, concern every app,
  not only the ones using Sentry.
* `CacheConfig.cacheErrors` needs a `validateStatus` accepting the errors;
  `LogLevel.warn` logs what `error` does; the message of a `ServerException` is the
  server's text, not one to show.

## 6.0.0

### Breaking

* Flutter 3.44 or newer (Dart 3.12), and `sentry_flutter` `>=10.4.0 <11.0.0`.
  Apps on an older Flutter stay on apix 5.x. sentry_flutter 10 drops
  CocoaPods: iOS/macOS apps build with Swift Package Manager.
* `SentrySetupOptions.profilesSampleRate` is removed (SDK profiling is gone in
  sentry_flutter 10): delete it at your call sites.
* `SentrySetupOptions.minTransactionDurationMs` and `customBeforeSendTransaction`
  are removed: sentry 10's default stream lifecycle creates no transaction, so
  they never ran. To keep transactions and your own filter, in
  `configureOptions`: `o.traceLifecycle = SentryTraceLifecycle.static;
  o.beforeSendTransaction = ...;`.
* In the default stream lifecycle your own `Sentry.startTransaction` and
  `startChild` trace nothing: use `Sentry.startSpan`, or the static lifecycle.
* `TracingConfig` spans follow the stream lifecycle: a child of the active span,
  else a root span of its own (counted against your span quota). Sampling is
  per trace, not per request. A request with no response ends as an error. The
  static lifecycle keeps the 5.x behaviour.

### Fixed

* `captureFailedRequests` still drives native failed-request capture
  (`captureNativeFailedRequests` in sentry_flutter 10, off by default there).

### Docs

* README: migration guide from 5.x. The demo app builds with AGP 9.3.1,
  Gradle 9.5.0 and Kotlin 2.4.20; apix imposes none of these on your app.

## 5.3.0

### Changed

* `flutter_secure_storage` 11 is accepted (`>=10.0.0 <12.0.0`). Pub picks it
  on Flutter ≥ 3.38 only; it needs Android minSdk 24 and iOS 13, and it reads
  Android data still in EncryptedSharedPreferences — written through apix ≤
  1.1.0 and never opened on plugin 10 since — as absent:
  `checkUpgradeStatus()` on your own `FlutterSecureStorage` reports it.

### Docs

* A restored Android backup leaves the secure store unusable on every launch
  (`storeUnusable`): the README has the backup rules that prevent it, and the
  recovery.
* `SecureStorageService` says which plugin versions each behaviour holds for;
  on Android 11 a `withBiometrics()` refusal arrives wrapped from the first call.

## 5.2.0

### Changed

* `HttpException.responseBody` is the decoded JSON when a JSON error body
  arrived as bytes or text; the raw value stays on
  `originalError.response.data`. If you decoded it yourself, drop that step.

### Added

* `getAndReadBytes` — and `post`/`put`/`patch`/`deleteAndReadBytes` — return
  a `BinaryResponse`: the bytes with their status and headers, `contentType`
  and a sanitised `fileName`, checked against `expectedContentTypes` if given.
* `RequestMetrics.copyWith` takes `requestSize`.

### Fixed

* `RequestMetrics.requestSize` and `responseSize` are byte counts, taken
  without rendering the body — they were the length of its `toString()`.
* A body that claims JSON and does not parse keeps its HTTP status: an error
  stays typed by it (a `401` refreshes again), a `2xx` raises
  `ParsingException` — raw verbs included — instead of
  `ApiException('Unknown error')`.
* A JSON error body keeps its `message` and `code` whatever the
  `responseType`; one over 64 KB is left as received.
* Logs and tracker fields no longer render a body beyond what they keep: a
  `Uint8List` prints `<binary: N bytes>`.
* A header sent twice no longer escapes as a raw `DioException`: a repeated
  `Retry-After` keeps a `429` typed and waits the longest delay; repeated
  `Cache-Control` lines combine.

## 5.1.0

### Changed

* `SecureStorageService` no longer deletes when the store's own key is unusable
  — it rethrows. Its message can contain `Bad padding`
  (`Key mismatch after algorithm change (Bad padding, …)`) and used to be read
  as a corrupted entry, taking a deletion the plugin cannot run: you got a purge
  report for a purge that never happened, and the cleanup's exception instead of
  the one naming the cause.
* `onBeforeRecoveryDelete` announces an imminent **attempt**, not an
  accomplished deletion. If the deletion fails, the original error is rethrown.

### Added

* `SecureStorageService.classify` and `SecureStorageFailure` —
  `unreadableEntry` / `storeUnusable` / `other`. Tells a lost entry from a store
  that needs a retry, without matching platform strings on your side.
* `IllegalBlockSizeException`, `WRONG_FINAL_BLOCK_LENGTH` and `error:1e00007b`
  now count as an unreadable entry, alongside their `BadPaddingException`
  sibling.

### Docs

* README says what to do on `storeUnusable`: retry once, and treat a second
  failure as permanent.
* …and warns that a purge instance with `resetOnError: true` has to share
  apix's store, so it governs apix's calls for the rest of the process.
* The per-store option freeze starts at plugin **10.2.0**, not 10.3.0. A
  consumer on 10.2.x was told they were safe.
* `withBiometrics()` on an unsecured device raises the bare
  `BIOMETRIC_UNAVAILABLE` only on the **first** run; afterwards it arrives
  wrapped in `Migration failed after algorithm change …`. Keying on the bare
  string sees it once and never again.
* Both example READMEs describe the two failure classes. `example/README.md`
  tagged its entries with the release that introduced them and had stopped at
  v2.3.0 — the tags are gone, and a guard keeps them gone.

## 5.0.0

Two audits of the package, then the consumer's review of both: 47 defects, 20
reproduced against the real client. None raised, logged or reddened a test.

**Nothing breaks your build** — no public symbol removed or narrowed, checked by
a 4.1.0-era consumer compiled against this release
(`test/migration_4_1_0_compiles_test.dart`). Everything below is runtime.

### Breaking — defaults

Four defaults used to send personal data to a third party out of the box.

* `SentrySetupOptions.sendDefaultPii` → **`false`**. It was `true`, against the
  SDK's own default: an app that configured nothing shipped request headers,
  cookies and the user's IP to the tracker.
* `ErrorTrackingConfig.captureResponseBody` → **`false`**.
* `ErrorTrackingConfig.redactUrls` → **`true`**: query *values* are replaced
  before a URL reaches the tracker. Names are kept.
* `LoggerConfig` logs no request or response body, error path included.
  `LoggerConfig.trace()` still keeps both.

⚠️ The middle two remove a field you may be diagnosing from. Set them back
deliberately rather than discovering thinner Sentry tickets.

### Breaking — behaviour

* Cache entries are scoped to the caller (`CacheConfig.varyHeaders`, default
  `['Authorization']`) and keyed on the request body. A token refresh is now a
  miss — vary on a stable identity header, or `const []` to opt out.
* `CacheStorage.keys()` no longer deletes expired entries — use
  `CacheInterceptor.evictExpired()`.
* A failing cache write no longer re-sends the request.
* A failed `SentrySetup.init` starts the app without Sentry, not at all.
* `SecureStorageService` stops the Android plugin repairing unreadable entries
  behind it (`resetOnError: false`). Under the plugin's default the read still
  answered `null` — after destroying a credential without `onBeforeRecoveryDelete`
  ever firing. A failed initialisation now raises instead of resetting: inject
  your own `FlutterSecureStorage` to keep the old behaviour.
* Expect a one-off rise in tracker events, in three classes that reached no
  observer before: broken sessions, `responseValidator` rejections, `cacheOnly`
  misses. Real failures, not new noise. A filter keyed on exception *names*
  cannot tell them from their `dart:io` namesakes.

### Added

* Every typed-method family on every verb — 12 shapes x 5 verbs. GET and POST
  had 12 each, PUT and PATCH 2, DELETE none.
* `onSendProgress` / `onReceiveProgress` on those methods.
* `ApiClient.cacheInterceptor` — the invalidation API on the instance in use.
* `CacheConfig.onCacheHit` / `onCacheError` — a hit reaches no observer, and a
  storage failure was absorbed in silence.
* `CacheInterceptor.evictExpired()`.
* `SecureStorageService.onBeforeRecoveryDelete` — fires before the recovery
  deletes a credential.
* `RequestOptions.forceRevalidate()`, `MultipartReplayException`,
  `CacheBodyEncoding`, `ErrorTrackingConfig.redactUrls`.

### Fixed

**Cache**

* Query parameters written into the path were dropped from the key, so
  `/users?page=1` and `?page=2` shared one entry.
* A failing write re-sent the request and returned the second response.
* A hit changed the body's type: `text/plain` `12345` came back an int.
* A `304` served the body as stale and never restarted the TTL.
* `no-cache` and `must-revalidate` were parsed and ignored.
* `invalidateUrl('/users')` also removed `/users-archived` and `/users/123`.
* `clearCache()` under-reported by the entries `keys()` had just swept.
* Concurrent `FileCacheStorage` writes to one key raced on a shared temp file.

**Multipart**

* Nested fields and files were dropped: `{'a': {'b': {'file': File}}}` sent an empty body, and returned `200`.
* An upload died after a token refresh or a retry, and its `StateError` replaced the server's status.

**Observability**

* A refresh failure reached no log and no tracker, and leaked its metric.
* A `responseValidator` rejection was recorded as a success, cached, then served unvalidated.
* An error body reached the log sink whatever `logResponseBody` said.
* `ErrorMapperInterceptor` rewrote an already-typed exception.
* A reused `RequestOptions` was observed once; every retry stranded a metric.
* `profilesSampleRate` and both replay rates were accepted and ignored;
  `customBeforeSendTransaction` got an empty `Hint`.

**Client**

* The `…OrEmpty` / `…OrNull` variants broke on a bare `[]`. They tolerate every
  shape of empty now, including an absent `data` key; the strict ones name the
  key they wanted.
* `ApiException.code` returned the HTTP status disguised as a business code.
* `RetryConfig` broke the `==` / `hashCode` contract.
* `RetryInterceptor` swallowed failures of its own retry machinery.
* A post-refresh token read did not raise `TokenProviderException`.
* A hanging `onAuthFailure` froze the refresh queue.

### Docs

* The README showed `extra: {'cacheTtl': …}` and `extra: {'forceRefresh': true}`,
  which **never existed in the code**. Use `defaultTtl` and `forceRevalidate()`.
* A cache hit reaches no logger, metric or span; an interceptor passed through
  `ApiClientConfig.interceptors` sees a raw `DioException`;
  `TokenProviderOperation.clear` is never raised by apix.
* `varyHeaders`, `forceRevalidate()`, `MultipartReplayException` and
  `CacheBodyEncoding` are documented at last.
* `SecureStorageService.withBiometrics()` **refuses** on a device with no PIN,
  pattern, password or enrolled biometric — it does not degrade silently, as
  this file previously claimed. Do not catch that refusal and keep writing: the
  plugin is left without a cipher for the rest of the process.

## 4.1.0

Two rounds of the same defect, reported by a consumer and then found by
auditing for others like it: a `Future` completed with an error that nobody
listens to is reported to the zone — a Sentry event nobody can act on.

### Fixed

* **`RequestDeduplicator` no longer reports an unhandled error on every failed
  request.** Its `Completer` exists for duplicates that usually never arrive,
  so nothing listens to it — harmless on success, but `completeError` with no
  listener reports to the zone. Invisible until a `CancelToken` made
  cancellation routine. `DeduplicationInterceptor`, added in 4.0.0, shares that
  deduplicator, so the defect had just become reachable without a cache.
* **`ErrorTrackingConfig.onError` no longer leaks the same way.** Its `Future`
  was neither awaited nor ignored, so a tracker failing asynchronously reported
  an error nobody could receive — from inside the component whose job is
  receiving errors.
* **A failing observation callback no longer breaks the request.** A
  `logHandler`, `onMetrics`, `onBreadcrumb` or span starter that threw turned a
  `200` into an `ApiException` — an analytics backend having a bad minute
  failed the business request it was only observing.
* **A deduplicated request is observed once.** Outer and inner requests share a
  `CancelToken`, so a cancellation put the outer one through the error chain
  twice: one network call, two log lines, two tracker events.

### Changed

* Expect **fewer** events on the deduplicated error path — one per request
  instead of two. Nothing to change on your side; the counts in your dashboard
  drop by design.

### Docs

* `EncryptedCacheStorage.has()` can delete (it decrypts to answer, and purges
  what it cannot open), `AuthInterceptor` swallows a throwing `onAuthFailure`
  to avoid deadlocking the refresh queue, and `TooManyRequestsException
  .retryAfter` is populated regardless of `RetryConfig.respectRetryAfter`.

## 4.0.0

This release answers an integration report from a consumer, filed after moving a
production app onto 3.0.0. Eight gaps, none of which broke a build — three of them
were only findable by reading apix's source, which is why they survived the
last release.

The theme is the same throughout: apix knew something the consumer could not
reach. An error code it read past, a `Retry-After` it parsed and dropped, a
duration it measured and never reported.

### Migration at a glance

| If you… | Then… |
|---|---|
| catch `on ClientException` for a 429 | still works — `TooManyRequestsException` is a subtype. Read `retryAfter` to say *how long* to wait |
| assert an exact retry delay in a test | add `jitter: 0` — delays are now spread ±20 % by default |
| rely on `CacheStrategy.networkOnly` writing to your store | it no longer writes. If you were counting on that, use `networkFirst` |
| wrote a no-op `CacheStorage` just to get deduplication | delete it — pass `deduplicationConfig` and no `cacheConfig` |
| group Sentry issues by the type passed to `onError` | the `onResponse` path now sends `HttpTrackingException` **as an `HttpException`**. Existing issues may regroup |
| `import 'package:dio/dio.dart'` for `ResponseType`, `Interceptor`, `FormData`… | import `package:apix/apix.dart` instead; adapters live in `package:apix/testing.dart` |
| subclass `ApiException` with your own `code` field | **remove it** and pass `super.code` — a same-typed field now shadows the inherited one, and a differently-typed one (`int code`) will not compile |
| use none of the above | nothing to do |

### ⚠️ Breaking behavior

* **Retry delays are no longer deterministic.** `RetryConfig.jitter` defaults to
  `0.2`, spreading each computed backoff across ±20 % of itself.
  - Opt-in was the safer-looking choice and the wrong one: a thundering herd
    harms whoever did *not* read this changelog. After an outage, every client
    that failed in the same second used to retry at the same instants.
  - `jitter: 0.0` restores the previous sequence exactly. Any test asserting a
    precise delay needs it.
  - A server-named `Retry-After` is never jittered.

* **`CacheStrategy.networkOnly` no longer writes to the store.** It always
  documented "never read cache"; only the reading half was enforced, so every
  response was still written — personal data included — through a store
  nobody ever read from.
  - The guard was missing from **two** write sites — `onResponse` and the
    deduplicated path — and a guard on the first alone still leaked on exactly
    the path a consumer enabling deduplication would take.

* **`ApiException` gained a `code` field**, which collides with any subclass
  that already declared one. Same type (`String`): the subclass shadows the
  inherited field and the analyzer warns. Different type (`int code`): it no
  longer compiles. Drop the field and forward `super.code` instead — this was
  found by rebuilding apix's own example app against 4.0.0, not by reading.

* **`HttpTrackingException` now extends `HttpException`.** The type handed to
  `ErrorTrackingConfig.onError` changes on the `onResponse` path, so trackers
  that group by runtime type may regroup existing issues.

### Added

* **`ApiException.code`** — the application error code, read from the response
  body under `errorCodeKey` (default `'code'`, configurable like `dataKey`).
  Branch on a stable business code instead of an HTTP status that drifts from
  `400` to `409` to `422` across server revisions. Always a `String`, even when
  the server sends a number; null on failures that have no body.

* **`TooManyRequestsException`** — a 429 with its parsed `retryAfter`, so the
  user can be told how long to wait instead of receiving the same generic
  message as for a malformed request.

* **`DeduplicationConfig` / `DeduplicationInterceptor`** — deduplication without
  a cache. `RequestDeduplicator` was only ever instantiated by
  `CacheInterceptor`, so getting one meant installing the other. When both are
  configured, the cache's own deduplication is switched off rather than
  collapsing each request twice.

* **`EncryptedCacheStorage`** — a decorator that seals body and headers before
  they reach any `CacheStorage`. You supply `encrypt`/`decrypt`, so apix takes
  on neither a crypto dependency nor your key. Cache keys stay in clear text —
  the invalidation API reads them — so keep identifiers out of URLs you cache.
  An entry that cannot be decrypted reads as a miss and is purged.

* **`TracingInterceptor` / `TracingConfig`** — one performance span per request,
  as a child of the current Sentry transaction. apix already measured duration,
  size and status; nothing ever opened a span, so durations could only land in a
  breadcrumb: visible after an incident, never aggregated.
  - One span covers the whole logical request, retries included.
  - A response served from cache opens none — it spent no time on the network.

* **`RetryInterceptor.onRetry`** — fires before each retry waits, carrying the
  attempt number, the delay and the cause. A retry storm used to be invisible:
  only the final failure surfaced.

* **`package:apix/testing.dart`** — `HttpClientAdapter`, `ResponseBody` and
  friends, so stubbing an adapter no longer forces a direct dio import (and with
  it, apix's dio version range) onto your test suite.

### Changed

* The dio barrel now also re-exports `ResponseType`, `RequestOptions`,
  `Interceptor` and its handlers, `DioException`, `DioExceptionType`,
  `FormData`, `MultipartFile` and `Headers` — derived from where apix's own API
  hands a dio type to a consumer. `create(interceptors:)` took a
  `List<Interceptor>` that could not be written without importing dio; binary
  downloads had no way to name `ResponseType`.

* `Retry-After` parsing moved to a shared helper used by both the retry
  interceptor and the error mapper, so what the caller is told to wait and what
  the interceptor actually waits cannot drift apart.

* The `onResponse` error-tracking path now attaches a stack trace. It had none,
  while the `onError` path always did.

## 3.0.0

This release is about the cache. Two of its promises were not kept: `cacheFirst`
did not refresh in the background despite saying so, and the TTL was only as
strong as whichever `CacheStorage` you plugged in. Both are now true. Error
tracking also stops flattening every failure into one `DioException`.

### Migration at a glance

| If you… | Then… |
|---|---|
| use `CacheStrategy.cacheFirst` | responses may now be **older than `defaultTtl`**. Check `response.isStale`, or move to `networkFirst` where freshness matters |
| call `CacheRequestExtension.isFromCache(response)` | replace with `response.isFromCache` |
| implement `CacheStorage` yourself | delete the expiry filter from `get` — keep it in `has` |
| inspect the argument of `ErrorTrackingConfig.onError` | it is the typed `ApiException` now, not a `DioException`. `e is DioException` stops matching **silently** — use `(e as ApiException).originalError` |
| catch `on ApiException` around a `cacheOnly` call | you will now actually catch `CacheException`; before, it slipped through |
| catch `on HttpException` for 4xx/5xx | still works — `ClientException` / `ServerException` are subtypes |
| use `SentrySetup` with `filterNetworkNoise` | your 5xx start reaching Sentry. Expect **more** events, not fewer — they were being dropped |
| use nothing but `networkFirst` (the default) | nothing to do |

### ⚠️ Breaking behavior

* **`CacheStrategy.cacheFirst` now serves stale data** — it does what it always
  documented: serve the cache immediately, refresh behind
  (stale-while-revalidate). An expired entry is returned, flagged `isStale`,
  while one background request renews it.
  - Network volume is unchanged: a fresh entry costs nothing, a stale one costs
    exactly one request — asserted by a test, not assumed. Only the waiting
    disappears.
  - **The risk to check**: a response may now be older than `defaultTtl`. Where
    that is unacceptable — a stock level, a quota, an authorisation — use
    `networkFirst`, or surface `response.isStale`.
  - Other strategies are unaffected.

### Breaking

* **`ErrorTrackingConfig.onError` receives the typed `ApiException`**, not the
  raw `DioException`. Trackers group by runtime type, so a 500, a 404 and a
  timeout used to land in a single issue titled `DioException`. Nothing fails to
  compile; `e is DioException` just stops matching — reach the original through
  `(e as ApiException).originalError`.

* **`CacheRequestExtension.isFromCache(response)` removed** — use
  `response.isFromCache`. The old form was a static on an extension of
  `RequestOptions` taking a `Response`, so autocomplete never surfaced it.

* **`CacheStorage.get` must no longer filter on expiry** — only affects custom
  implementations. It returns entries expired or not; `null` means absent. The
  interceptor owns the TTL, so a backend can no longer weaken it by forgetting
  to filter. `has` keeps filtering.

### Added

* **`response.isFromCache` / `response.isStale`** — `isStale` is true wherever
  apix knowingly returns expired data: `cacheFirst` revalidating, and the
  offline fallback of `networkFirst` / `httpCacheAware`. **On a stock level, a
  quota or a status, surface it.** A `304` is not stale. The underlying keys
  are exported as `fromCacheKey` / `fromCacheStaleKey`.

* **`FileCacheStorage`** — a cache that survives restarts, with **no new
  dependency**: one JSON file per entry, in a directory you supply.
  - **Bounded by default** (`maxEntries: 200`) — a process cache dies with the
    app, a disk cache does not. Expired entries are evicted first.
    `maxEntries: null` opts out.
  - Reads never throw (a corrupt file is a miss, and is discarded); writes are
    atomic; only its own files are touched.
  - ⚠️ Entries are stored **in clear text** — never point it at credentials,
    tokens or personal data.

### Fixed

* **`ClientException` and `ServerException` were never thrown** — `ErrorMapper`
  specialised only 401/403/404 and mapped everything else to a bare
  `HttpException`, leaving both clauses dead at every call site despite the
  documented hierarchy. Unspecialised 4xx now map to `ClientException`, 5xx to
  `ServerException`; other statuses stay `HttpException`. Not breaking — both
  are `HttpException` subtypes.

* **ApiX errors were discarded by ApiX's own Sentry filter** — `SentryException.type`
  is a bare class name, so the noise filter could not tell apix's
  `HttpException` from `dart:io`'s and **dropped every 5xx**. Classification is
  now by type hierarchy. Name matching is unchanged for everything else.

* **`CacheException` was not an `ApiException`** — a `cacheOnly` miss escaped
  the typed-error contract entirely, because `RequestInterceptorHandler.reject`
  skips the following error interceptors.

* **`cacheOnly` served expired entries** — it now rejects them, distinguishing a
  miss from an expiry.

* **Cache eviction ignored expiry** — `InMemoryCacheStorage` could drop a fresh
  entry while keeping a stale one.

---

## 2.3.0

### Changed

* **⚠️ BREAKING BEHAVIOR — Retry is now HTTP-method-aware; `POST` and `PATCH` are no longer retried by default**
  - Automatic retry previously replayed **any** request whose status code matched `retryStatusCodes`, ignoring the HTTP method. A `5xx` returned *after* the server had already committed (e.g. a gateway `502`/`504` timeout following an order) would replay a non-idempotent request and produce a **duplicate** (the same order placed twice).
  - `RetryInterceptor` now retries only requests whose method is in the new `RetryConfig.retryableMethods`, which defaults to the **idempotent** methods per RFC 7231 §4.2.2: `{GET, HEAD, OPTIONS, TRACE, PUT, DELETE}`. Method matching is case-insensitive.
  - **Migration** — if you relied on `POST`/`PATCH` being retried, either widen the set globally with `RetryConfig(retryableMethods: {...'POST'})`, or opt in **per request** (recommended) with `RequestOptions.forceRetry()` — see below.
  - Unchanged: no retry on a no-response network error (`statusCode == null`), `Retry-After` handling, and the per-request `disableRetry()` opt-out (still takes precedence).

### Added

* **`RetryConfig.retryableMethods`** — `Set<String>` of upper-case HTTP methods eligible for retry (default = idempotent methods)
  - Fully configurable: remove a method a backend mishandles, or add one you know is safe.

* **`RequestOptions.forceRetry()`** — per-request opt-in to retry a non-idempotent method
  - Overrides the method guard **only** — for a request that is provably safe to replay, typically a `POST`/`PATCH` protected by an `Idempotency-Key`.
  - Never overrides the no-response network guard, the status-code guard, or `maxAttempts`; `disableRetry()` still wins if both are set.
  - Symmetric counterpart of `disableRetry()`; backed by the exported `forceRetryKey` extra.

* **Dio `Options`, `CancelToken` and `Response` re-exported from the `apix` barrel** — no more direct `package:dio` import for common calls (`Options(extra: {noRetryKey: true})`, `cancelToken:`, typing a returned `Response<T>`, ...)

### Fixed

* **dio 5.10.0 compatibility across the declared `>=5.4.0 <7.0.0` range** — dio 5.10.0 introduced the `DioExceptionType.transformTimeout` enum value (breaking the exhaustive exception-mapping switches) and an optional parameter on `ErrorInterceptorHandler.reject`. Exception mapping now routes `transformTimeout` — and any future `DioExceptionType` — through its default branch (`ErrorMapperInterceptor` maps it to a generic `ApiException`; `AuthInterceptor` treats it as a non-network failure), so apix builds on both the floor and the latest of its declared dio range.

---

## 2.2.0

### Added

* **`SentrySetupOptions.configureOptions`** — Escape hatch for `SentryFlutterOptions` not exposed by apix
  - Callback `void Function(SentryFlutterOptions)` invoked **last** during `SentryFlutter.init`, after every apix default
  - Lets consumers enable Sentry options introduced in newer SDK versions without waiting for an apix release (e.g. `enableTombstone` in `sentry_flutter` 9.14+, `enableAppHangTrackingV2`, replay tuning)
  - Can override anything, including `beforeSend` / `beforeSendTransaction` — for composition that preserves apix's network-noise filter, prefer `customBeforeSend` / `customBeforeSendTransaction`
  - Exceptions thrown in the callback are swallowed in release builds and rethrown in debug, to avoid breaking app startup on a typo

---

## 2.1.0

### Fixed

* **`*AndDecode` / `*AndParse` — Parsing failures now surface as typed `ApiException`** (critical)
  - New `ParsingException` (extends `ApiException`) thrown when `fromJson` or a custom `parser` callback throws (e.g. truncated JSON, type mismatch)
  - Closes a gap in the 2.0.0 contract: `on ApiException catch` now catches **every** client-side parse failure
  - `originalError` and `stackTrace` are preserved
  - User-thrown `ApiException` from inside `fromJson`/`parser` is rethrown unchanged (no double-wrap)

* **`AuthInterceptor` — Network blip no longer logs the user out** (major)
  - When the refresh request fails with a connection / timeout error, the original request is rejected with `NetworkException` (typed: `ConnectionException`, `TimeoutException`)
  - `onAuthFailure` is **not** invoked on network failures
  - Real auth failures (401/403 from the refresh endpoint) still produce `AuthException` and call `onAuthFailure` (regression preserved)

* **`AuthInterceptor` — Token provider failures now typed** (moderate)
  - New `TokenProviderException(operation: read | write | clear)` (extends `ApiException`)
  - Wraps errors thrown by `getAccessToken`, `getRefreshToken`, and the user-supplied `onTokenRefreshed` callback
  - Surfaces directly to callers: `on TokenProviderException catch` distinguishes credential storage issues from network/HTTP errors

* **`AuthException` now preserves the underlying cause**
  - `AuthException(message, originalError: ..., stackTrace: ...)` — typed cause flows through to the caller via `originalError`

### Added

* **`RetryConfig.respectRetryAfter`** — Honor the server's `Retry-After` header on retryable responses (default `true`)
  - Parses both delta-seconds (`"60"`) and HTTP-date (`"Wed, 21 Oct 2026 07:28:00 GMT"`) formats per RFC 7231 §7.1.3
  - Capped at `RetryConfig.maxDelayMs`; falls back to exponential backoff if the header is absent or malformed
  - Public `RetryInterceptor.parseRetryAfter(value, {now})` exposed for advanced use and testing

* **`ApiClientConfig.strictContentType`** — Detect captive portals / wrong Content-Type (default `false`)
  - When `true`, `*AndDecode` methods verify the response's `Content-Type` starts with `application/json`
  - Throws `UnexpectedContentTypeException` (extends `ApiException`) on mismatch — exposes `expectedContentType` and `actualContentType` fields
  - `*AndParse` methods are unaffected (they accept any payload type by design)

* **`ApiClientConfig.responseValidator`** — Hook for legacy APIs that signal business errors via HTTP 200
  - `ResponseValidator` typedef: `ApiException? Function(Response)`
  - Returning a non-null exception fails the request with that typed exception; returning `null` lets the response pass through
  - Only fires on 2xx responses (4xx/5xx still go through `ErrorMapperInterceptor`)
  - Preserves the exact subclass returned (e.g. a custom `BusinessException`)

### Changed

* `*AndDecode` methods now use `<dynamic>` internally with explicit `_requireData` validation (instead of relying on Dio's eager generic cast)
  - Eliminates confusing `TypeError` on non-JSON responses; replaced by clear `ApiException` messages
  - `_requireData` now also throws `ApiException` when the body is non-null but not a `Map<String, dynamic>`

---

## 2.0.0

### Breaking

* **`ApiClient` methods now throw `ApiException` instead of `DioException`**
  - All HTTP methods (`get`, `post`, `put`, `delete`, `patch`) and typed variants unwrap `DioException` automatically
  - Code using `on DioException catch` on `ApiClient` methods must migrate to `on ApiException catch` (or subtypes)
  - `client.dio` (raw Dio access) still throws `DioException` — only `ApiClient` methods are affected
  - `getResult()` handles both `ApiException` and `DioException` (fallback for raw Dio usage)

### Fixed

* **`AuthInterceptor` — Refresh request isolation** (critical)
  - Refresh requests no longer inject the expired access token in the Authorization header
  - Refresh requests that return 401 no longer cause a deadlock (recursive refresh loop)
  - Auth-retried requests that fail again with 401 no longer trigger infinite refresh-retry loops

* **`ApiClient` methods now throw typed `ApiException` directly** (critical)
  - All HTTP methods (`get`, `post`, `put`, `delete`, `patch`) unwrap `DioException` automatically
  - `on ClientException catch`, `on UnauthorizedException catch`, etc. now work as expected
  - No need to catch `DioException` and extract `.error` manually
  - `getResult()` also works correctly with both `ApiException` and `DioException` (fallback for raw Dio usage)

* **`CacheInterceptor` — Cache key generation** (critical)
  - Fixed double-encoding of query parameters in cache keys
  - `invalidateUrl()` now resolves relative URLs against the client's base URL

* **`CacheInterceptor` — Deduplicated requests** (major)
  - Deduplicated requests now use the main Dio instance (with auth, logging, etc.) instead of a bare Dio that lost all interceptors

* **`ApiClient` — Null safety on response body** (major)
  - `*AndDecode` methods now throw `ApiException` instead of `TypeError` on null response body (e.g. 204 No Content)
  - `_extractData` now throws `ApiException` instead of `TypeError` on non-Map responses

* **`ErrorMapperInterceptor` — Nested error message extraction** (major)
  - Now extracts messages from nested error objects: `{ "error": { "message": "..." } }`
  - Supports common API formats: `error.message`, `error.detail`, `error.description`
  - `captureStatusCodes` filter now applies consistently in `onError` (previously only filtered in `onResponse`)

* **`MetricsInterceptor` — Request ID collisions** (moderate)
  - Uses monotonic counter instead of `_inFlight.length` for unique IDs
  - Adds orphan cleanup for entries older than 5 minutes

* **`SecureStorageService` — Corruption blast radius** (moderate)
  - `read()` and `containsKey()` now delete only the corrupted key instead of calling `deleteAll()`

* **Interceptor resilience** (moderate)
  - `AuthInterceptor`, `RetryInterceptor`, `CacheInterceptor` now wrap async `onRequest`/`onError`/`onResponse` in try/catch to prevent silent request hangs on unexpected exceptions

* **Sentry noise filter** (minor)
  - No longer accidentally filters out ApiX's own `TimeoutException`, `HttpException`, `ClientException`

### Added

* **`AuthConfig.onAuthFailure`** — Centralized callback when token refresh fails
  - Called exactly once per refresh attempt (even with concurrent requests queued)
  - Receives the error object for diagnostic: `onAuthFailure: (tokenProvider, error) async { ... }`
  - Use to clear tokens, redirect to login, or log the failure reason

* **`RetryConfig.maxDelayMs`** — Maximum delay cap for exponential backoff
  - Defaults to 30000ms (30 seconds)
  - Prevents overflow on high attempt counts

* **`InMemoryCacheStorage.maxEntries`** — Optional size limit with FIFO eviction

* **`CacheEntry.tryFromJson()`** — Null-safe factory for corrupted storage data

### Changed

* **`AuthException`** now extends `UnauthorizedException` (was `ApiException`)
  - Catchable with `on UnauthorizedException catch` alongside normal 401 errors
* **`OnAuthFailureCallback`** signature: `(TokenProvider, Object? error)` — includes the failure reason
* **Empty tokens** (`""`) are now ignored in `onRequest` and `_performSimplifiedRefresh`

---

## 1.4.0

### Added

* **`ApiClientConfig.dataKey`** - Configurable key for envelope unwrapping (default: `'data'`)
  - Used by all `*Data` methods to extract payload from `response.data[dataKey]`
  - Customizable per client: `ApiClientConfig(baseUrl: '...', dataKey: 'result')`

* **Data methods (envelope unwrapping)** - Extract and format `response.data[dataKey]` for envelope APIs
  - **GET single**: `getAndDecodeData`, `getAndDecodeDataOrNull`, `getAndParseData`, `getAndParseDataOrNull`
  - **GET list**: `getListAndDecodeData`, `getListAndDecodeDataOrNull`, `getListAndDecodeDataOrEmpty`, `getListAndParseData`, `getListAndParseDataOrNull`, `getListAndParseDataOrEmpty`
  - **POST single**: `postAndDecodeData`, `postAndDecodeDataOrNull`, `postAndParseData`, `postAndParseDataOrNull`
  - **POST list**: `postListAndDecodeData`, `postListAndDecodeDataOrNull`, `postListAndDecodeDataOrEmpty`, `postListAndParseData`, `postListAndParseDataOrNull`, `postListAndParseDataOrEmpty`

### Changed

* **`ApiClient` typed response methods redesigned** - 3 clear levels of response handling:
  - **Standard**: `get`, `post`, `put`, `delete`, `patch` → raw `Response<T>`
  - **Parse/Decode**: `{verb}AndParse`, `{verb}AndDecode` → format `response.data` (non-nullable, all verbs)
  - **Data**: `{verb}And{Parse|Decode}Data` → unwrap envelope then format (GET & POST only, with OrNull/List variants)

### Removed

* `getAndParseOrNull`, `getAndDecodeOrNull` - Replaced by `getAndParseDataOrNull`, `getAndDecodeDataOrNull`
* `postAndParseOrNull`, `postAndDecodeOrNull` - Replaced by `postAndParseDataOrNull`, `postAndDecodeDataOrNull`
* `getListAndDecode`, `getListAndParse` - Replaced by `getListAndDecodeData`, `getListAndParseData`
* `getListAndDecodeOrNull`, `getListAndDecodeOrEmpty` - Replaced by `getListAndDecodeDataOrNull`, `getListAndDecodeDataOrEmpty`
* `getListAndParseOrNull`, `getListAndParseOrEmpty` - Replaced by `getListAndParseDataOrNull`, `getListAndParseDataOrEmpty`

---

## 1.3.0

### Added

* **`SecureStorageService.withBiometrics()`** - Factory constructor for biometric-protected storage
  - iOS: Face ID / Touch ID via `userPresence` access control flag
  - Android: Biometric-backed encryption via `AndroidOptions.biometric()` (API 28+)
  - Customizable prompt titles for Android

* **`SentrySetup.addBreadcrumbFromMap()`** - Helper method for `ErrorTrackingConfig.onBreadcrumb`
  - Simplifies error tracking configuration to a single line
  - Example: `errorTrackingConfig: ErrorTrackingConfig(onError: SentrySetup.captureException, onBreadcrumb: SentrySetup.addBreadcrumbFromMap)`

* **`Result` functional methods** - Enhanced Result type with Either-like operations
  - `getOrElse(defaultValue)` - Returns value or default on failure
  - `flatMap(transform)` / `flatMapAsync` - Chains Result-returning operations
  - `mapError(transform)` - Transforms the error type
  - `recover(fallback)` - Recovers from failure with fallback value

* **`ApiClient` flexible parsing methods** - Support for any response type, not just JSON
  - `getAndParse(path, parser)` - Parse any response type (int, String, DateTime, etc.)
  - `putAndParse`, `patchAndParse` - PUT/PATCH variants
  - _Note: OrNull and List variants were redesigned in 1.4.0 as Data methods with envelope unwrapping_

### Fixed

* **`SecureStorageService`** - Auto-clear storage on bad padding exception
  - Handles corrupted encrypted data (e.g., after app reinstall or key rotation)
  - Affected methods: `read()`, `readAll()`, `containsKey()`
  - Returns safe defaults (`null`, `{}`, `false`) instead of throwing

---

## 1.2.0

### Added

* **`ErrorMapperInterceptor`** - Automatically transforms `DioException` into typed `ApiException` subclasses
  - Timeout errors → `TimeoutException`
  - Connection errors → `ConnectionException`
  - HTTP 401 → `UnauthorizedException`
  - HTTP 403 → `ForbiddenException`
  - HTTP 404 → `NotFoundException`
  - Other HTTP errors → `HttpException`
  - Message extracted from response body (`message`, `error`, `detail`, `error_description`)
  - Added automatically to all clients created via `ApiClientFactory`

### Changed

* **Dependencies updated** for latest versions compatibility:
  - `dio`: `>=5.4.0 <7.0.0` (was `>=5.0.0`)
  - `sentry_flutter`: `>=9.0.0 <10.0.0` (was `>=8.0.0`)
  - `flutter_secure_storage`: `>=10.0.0 <11.0.0` (was `>=9.0.0`)
* **`SecureStorageService`** - Uses new secure defaults (RSA OAEP + AES-GCM) on Android
* **`SentrySetup`** - Updated for sentry_flutter 9.x API compatibility

---

## 1.1.0

### Added

* **`authConfig` parameter** in `ApiClientFactory.create` - Configure authentication directly
* **`retryConfig` parameter** in `ApiClientFactory.create` - Configure retry logic directly
* **`cacheConfig` parameter** in `ApiClientFactory.create` - Configure caching directly
* **`loggerConfig` parameter** in `ApiClientFactory.create` - Configure logging directly
* **`errorTrackingConfig` parameter** in `ApiClientFactory.create` - Configure error tracking directly (Sentry, Crashlytics, etc.)
* **`metricsConfig` parameter** in `ApiClientFactory.create` - Configure request metrics directly

### Changed

* Renamed `captureException` → `onError`, `addBreadcrumb` → `onBreadcrumb`
* Updated README documentation to match actual API signatures

---

## 1.0.0

### 🎉 First Stable Release

ApiX is now production-ready with a complete feature set for Flutter/Dart API clients.

### Features

* **Core API Client** - Dio-powered client with configurable timeouts, headers, and interceptors
* **Authentication** - TokenProvider interface with refresh token queue and automatic retry
* **Secure Token Storage** - Built-in SecureTokenProvider with flutter_secure_storage
* **Retry Logic** - Exponential backoff with configurable status codes and max attempts
* **Smart Caching** - CacheFirst, NetworkFirst, and HTTP-aware strategies with TTL
* **Observability** - Logger, Metrics, and Sentry interceptors for debugging and monitoring
* **Result Pattern** - Functional error handling with Success/Failure types
* **Exception Hierarchy** - NetworkException, HttpException, and typed client/server errors

### Highlights

* 401 tests passing
* Full API documentation
* Example app included
* CI/CD with GitHub Actions

---

## 0.3.0

### Added
* **SecureStorageService**: Wrapper for `flutter_secure_storage` with simplified API
  - `write(key, value)`, `read(key)`, `delete(key)`, `deleteAll()`
  - `containsKey(key)`, `readAll()`
  - Default secure options for Android and iOS
  - Injectable `FlutterSecureStorage` for custom configuration

* **SecureTokenProvider**: Ready-to-use `TokenProvider` implementation
  - Zero-boilerplate token management
  - Configurable storage keys (`accessTokenKey`, `refreshTokenKey`)
  - Exposed `storage` getter for secondary usage (Firebase tokens, API keys)
  - Works with `SecureStorageService` via composition

* **Simplified Token Refresh**: New `refreshEndpoint` approach in `AuthConfig`
  - `refreshEndpoint`: Relative URL for automatic refresh calls
  - `refreshHeaders`: Optional custom headers for refresh request
  - `onTokenRefreshed`: Callback with raw `Response` for parsing
  - `refreshTokenBodyKey`: Configurable body key (default: 'refresh_token')
  - `hasSimplifiedRefresh`: Getter to check if simplified flow is configured

### Changed
* `AuthInterceptor` now supports both simplified and legacy refresh flows
* Simplified flow takes priority when `refreshEndpoint` is configured

### Backward Compatibility
* Existing `onRefresh` callback still works as before
* All new fields are optional with sensible defaults

## 0.0.1

* Initial release with core features:
  - ApiClient with configurable timeouts and interceptors
  - TokenProvider interface for authentication
  - AuthInterceptor with refresh token queue
  - RetryInterceptor with exponential backoff
  - CacheInterceptor with multiple strategies
  - LoggerInterceptor for debugging
  - ErrorTrackingInterceptor for error reporting
  - Result pattern for functional error handling

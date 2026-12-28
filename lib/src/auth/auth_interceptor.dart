import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../errors/api_exception.dart';
import '../errors/error_mapper_interceptor.dart';
import '../errors/http_exception.dart';
import '../http/refresh_zone.dart';
import '../http/transport_failure.dart';
import 'auth_config.dart';
import 'redirect_credentials.dart';
import 'token_provider.dart';
import 'token_provider_exception.dart';

/// Interceptor that automatically adds authentication headers to requests
/// and handles token refresh on configured status codes.
///
/// Uses [AuthConfig] to get the token, configure the header format,
/// and handle token refresh. Implements a queue pattern using [Completer]
/// to handle concurrent requests during token refresh.
///
/// Example:
/// ```dart
/// final authInterceptor = AuthInterceptor(authConfig, dio);
/// dio.interceptors.add(authInterceptor);
/// ```
class AuthInterceptor extends Interceptor {
  /// Key used in [RequestOptions.extra] to mark refresh requests.
  ///
  /// Refresh requests skip auth header injection and refresh-on-error logic
  /// to prevent recursive refresh loops and deadlocks.
  static const String isRefreshRequestKey = 'apix_is_refresh_request';

  /// Key used in [RequestOptions.extra] to mark auth-retried requests.
  ///
  /// Prevents infinite loop: if the retried request gets 401 again,
  /// the interceptor will not attempt another refresh.
  static const String isAuthRetryKey = 'apix_is_auth_retry';

  /// The authentication configuration.
  final AuthConfig config;

  /// The Dio instance for retrying requests after refresh.
  final Dio dio;

  /// Completer for coordinating concurrent refresh requests.
  /// When not null, a refresh is in progress and other requests should wait.
  Completer<_RefreshOutcome>? _refreshCompleter;

  /// Creates an [AuthInterceptor] with the given [config] and [dio].
  AuthInterceptor(this.config, this.dio);

  /// Whether a refresh is currently in progress.
  bool get isRefreshing => _refreshCompleter != null;

  /// Whether the current code was started by the refresh now in progress.
  ///
  /// A request the app sends through this very client from `onRefresh`,
  /// `onTokenRefreshed` or `onAuthFailure` must not wait for the refresh: the
  /// refresh is waiting for it, and neither would ever end. See
  /// [enclosingRefresh].
  ///
  /// Compared with the refresh of this interceptor: another client's refresh
  /// may well send a request through this one, whose `401` is then refreshed.
  bool get _isInsideRefresh {
    final running = _refreshCompleter;
    return running != null && identical(enclosingRefresh, running);
  }

  @override
  void onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    try {
      // Skip auth header for refresh requests to avoid injecting the expired
      // token, and for servers that must not see it.
      if (options.extra[isRefreshRequestKey] == true || !_isTrusted(options)) {
        handler.next(options);
        return;
      }

      String? token;
      try {
        token = await config.tokenProvider.getAccessToken();
      } catch (e, st) {
        // `true` so the observers still see it: a keychain that will not open
        // is a failure worth a log and a tracker event, not a silent 0-byte
        // request.
        handler.reject(
          DioException(
            requestOptions: options,
            error: TokenProviderException(
              operation: TokenProviderOperation.read,
              message: 'Token retrieval failed: $e',
              originalError: e,
              stackTrace: st,
            ),
            type: DioExceptionType.unknown,
          ),
          true,
        );
        return;
      }

      if (token != null && token.isNotEmpty) {
        options.headers[config.headerName] = config.formatHeaderValue(token);
      }

      handler.next(options);
    } catch (e) {
      handler.reject(
        DioException(
          requestOptions: options,
          error: e,
          type: DioExceptionType.unknown,
        ),
        true,
      );
    }
  }

  /// Handles a failure, refreshing the token and replaying the request when the
  /// status calls for it.
  ///
  /// ## Every exit uses `handler.next`, never `handler.reject`
  ///
  /// `reject` ends the error chain where it is called. This interceptor sits
  /// second, so rejecting here skipped tracing, logging, error tracking,
  /// metrics *and* the error mapper — every observer apix installs. The result
  /// was that a broken session, the single most consequential failure an
  /// authenticated app has, was the one failure nobody could see: no log, no
  /// tracker event, and a `MetricsInterceptor` in-flight entry that was never
  /// completed and lingered until the five-minute orphan sweep.
  ///
  /// What made it look fine is that the *refresh* call is a request of its own:
  /// its own `400` was logged and captured normally, so the dashboards were
  /// never empty — they just never showed the `401` the caller actually
  /// received.
  ///
  /// `next` carries the same typed exception to the rest of the chain, which
  /// ends at `ErrorMapperInterceptor` — and that one returns an `ApiException`
  /// unchanged, so the type callers catch is exactly what it was.
  ///
  /// It also has to be `next`: `ErrorInterceptorHandler.reject` gained its
  /// `callFollowingErrorInterceptor` flag after dio 5.4, which apix still
  /// supports, so `reject(err, true)` would not compile on the declared floor.
  @override
  void onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    try {
      // Never attempt refresh for refresh requests themselves (prevents deadlock)
      // or auth-retried requests (prevents infinite loop), nor for a server the
      // token was not sent to, asked directly or reached through a redirect: its
      // 401 says nothing about the token.
      if (err.requestOptions.extra[isRefreshRequestKey] == true ||
          err.requestOptions.extra[isAuthRetryKey] == true ||
          _isInsideRefresh ||
          !_isTrusted(err.requestOptions) ||
          !_reachedAnswer(err)) {
        handler.next(err);
        return;
      }

      final statusCode = err.response?.statusCode;

      // Check if we should refresh (simplified or legacy approach)
      final canRefresh =
          config.hasSimplifiedRefresh || config.onRefresh != null;
      if (statusCode != null &&
          config.shouldRefresh(statusCode) &&
          canRefresh) {
        // Another request may have renewed the token while this one was on its
        // way back. Replaying is then enough: a second refresh would, on a
        // backend that revokes the previous token at each refresh, break the
        // replay of the request that asked for the first.
        if (await _tokenChangedSince(err.requestOptions)) {
          try {
            handler.resolve(await _retryRequest(err.requestOptions));
            return;
          } on DioException catch (e) {
            // The newer token is refused too: this request has not had a
            // refresh of its own yet, so it still gets one.
            if (!config.shouldRefresh(e.response?.statusCode ?? 0)) {
              handler.next(e);
              return;
            }
          }
        }

        // Wait for refresh and retry
        final outcome = await _handleRefresh();

        switch (outcome) {
          case _RefreshSuccess():
            // Retry the original request with new token
            try {
              final response = await _retryRequest(err.requestOptions);
              handler.resolve(response);
              return;
            } on DioException catch (e) {
              handler.next(e);
              return;
            }
          case _RefreshUnavailable(exception: final unavailable):
            // The refresh could not be answered: its own exception reaches the
            // caller and the session stays. onAuthFailure was already skipped.
            handler.next(
              DioException(
                requestOptions: err.requestOptions,
                response: err.response,
                message: unavailable.message,
                error: unavailable,
                type: DioExceptionType.unknown,
              ),
            );
            return;
          case _RefreshAbandoned():
            // The session this request belongs to is over; the one that may
            // have replaced it has nothing to do with it.
            const ended = AuthException('Session changed during token refresh');
            handler.next(
              DioException(
                requestOptions: err.requestOptions,
                response: err.response,
                message: ended.message,
                error: ended,
                type: DioExceptionType.unknown,
              ),
            );
            return;
          case _RefreshAuthFailure(error: final cause):
            // Surface a typed TokenProviderException directly when present;
            // otherwise fall back to AuthException (preserves the 1.x/2.x
            // contract for opaque refresh failures while keeping the cause
            // accessible via originalError).
            final ApiException finalError = cause is TokenProviderException
                ? cause
                : AuthException(
                    'Token refresh failed',
                    originalError: cause,
                  );
            handler.next(
              DioException(
                requestOptions: err.requestOptions,
                response: err.response,
                message: finalError.message,
                error: finalError,
                type: DioExceptionType.unknown,
              ),
            );
            return;
        }
      }

      handler.next(err);
    } catch (e) {
      handler.next(
        DioException(
          requestOptions: err.requestOptions,
          response: err.response,
          error: e,
          type: DioExceptionType.unknown,
        ),
      );
    }
  }

  /// Whether [options] goes to a server that may see the token.
  bool _isTrusted(RequestOptions options) =>
      config.trustedHosts == null ||
      config.trusts(options.uri, baseUrl: dio.options.baseUrl);

  /// Whether the server that answered [err] is one the token may follow to.
  ///
  /// Always true without a redirect. See [credentialReachedAnswer].
  bool _reachedAnswer(DioException err) => credentialReachedAnswer(
        config.headerName,
        start: err.requestOptions.uri,
        redirects: err.response?.redirects ?? const [],
        baseUrl: dio.options.baseUrl,
        auth: config,
      );

  /// Whether the token in store is no longer the one [options] was sent with.
  ///
  /// False while a refresh is running — its outcome is what to wait for — and
  /// when either side is missing: a request that carried no token, or a store
  /// that holds none, is for the refresh to settle. A store that cannot be
  /// read is left to it as well, since it is what reports that failure.
  Future<bool> _tokenChangedSince(RequestOptions options) async {
    if (isRefreshing) return false;
    final sent = options.headers[config.headerName];
    if (sent is! String) return false;
    try {
      final token = await config.tokenProvider.getAccessToken();
      if (token == null || token.isEmpty || isRefreshing) return false;
      return config.formatHeaderValue(token) != sent;
    } catch (_) {
      return false;
    }
  }

  /// Handles token refresh with queue coordination.
  ///
  /// If a refresh is already in progress, waits for it to complete.
  /// Otherwise, initiates a new refresh and notifies all waiting requests.
  ///
  /// Supports two approaches:
  /// 1. **Simplified flow:** Uses [AuthConfig.refreshEndpoint] to make the
  ///    refresh call automatically, then invokes [AuthConfig.onTokenRefreshed].
  /// 2. **Legacy flow:** Delegates to [AuthConfig.onRefresh] callback.
  ///
  /// The simplified flow takes priority if [AuthConfig.refreshEndpoint] is set.
  ///
  /// Returns a [_RefreshOutcome] that distinguishes:
  /// - success,
  /// - an unavailable server (offline, `5xx`…) where we must NOT log the user
  ///   out,
  /// - an auth failure where the session is genuinely broken.
  Future<_RefreshOutcome> _handleRefresh() async {
    // If refresh is already in progress, wait for it
    if (_refreshCompleter != null) {
      return _refreshCompleter!.future;
    }

    // Start a new refresh, marking what it runs — see [_isInsideRefresh].
    final completer = _refreshCompleter = Completer<_RefreshOutcome>();
    return runInsideRefresh(completer, _runRefresh);
  }

  Future<_RefreshOutcome> _runRefresh() async {
    try {
      bool success;

      // Simplified refresh flow (priority)
      if (config.hasSimplifiedRefresh) {
        success = await _performSimplifiedRefresh();
      }
      // Legacy refresh flow
      else if (config.onRefresh != null) {
        success = await config.onRefresh!(config.tokenProvider);
      } else {
        success = false;
      }

      if (success) {
        const outcome = _RefreshSuccess();
        _refreshCompleter!.complete(outcome);
        return outcome;
      }

      // Notify once on failure (before completing, so queued requests
      // haven't reacted yet)
      await _notifyAuthFailure(null);
      const outcome = _RefreshAuthFailure(null);
      _refreshCompleter!.complete(outcome);
      return outcome;
    } catch (e) {
      final unavailable = _keepsSession(e);
      if (unavailable != null) {
        // Not a credential issue: onAuthFailure is not called.
        final outcome = _RefreshUnavailable(unavailable);
        _refreshCompleter!.complete(outcome);
        return outcome;
      }

      if (e is _SessionChanged) {
        const outcome = _RefreshAbandoned();
        _refreshCompleter!.complete(outcome);
        return outcome;
      }

      await _notifyAuthFailure(e);
      final outcome = _RefreshAuthFailure(e);
      _refreshCompleter!.complete(outcome);
      return outcome;
    } finally {
      _refreshCompleter = null;
    }
  }

  /// What to hand the callers when [error] says nothing about the session, or
  /// `null` when it ends it.
  ///
  /// A refresh that got no answer, or an answer about the server rather than
  /// about the token, leaves the session as it was: signing the user out
  /// because the backend is being deployed makes an outage permanent.
  ///
  /// The session is kept on a connection failure or a timeout, on `408`, `429`
  /// and `5xx`, and on a `400` whose body is not the OAuth `invalid_grant`.
  /// Everything else ends it: `401`, `403`, `400 invalid_grant`, any other
  /// status, and any other error that carries none.
  ///
  /// A TLS negotiation that fails is a connection failure, whether it dropped
  /// or the device refused the certificate: nothing was sent.
  ApiException? _keepsSession(Object error) {
    final ApiException failure;
    if (error is DioException) {
      failure = ErrorMapperInterceptor.mapDioException(error);
    } else if (error is ApiException) {
      failure = error;
    } else {
      return null;
    }

    if (failure is HttpException) {
      final status = failure.statusCode ?? 0;
      final isAboutTheServer =
          status == 408 || status == 429 || (status >= 500 && status < 600);
      return isAboutTheServer ||
              (status == 400 && !_isInvalidGrant(failure.responseBody))
          ? failure
          : null;
    }

    // dio's `validateCertificate` runs once the answer is in: the refresh token
    // has reached the server it refuses, so the session ends.
    if (error is DioException &&
        error.type == DioExceptionType.badCertificate) {
      return null;
    }
    return isTransportFailure(failure) ? failure : null;
  }

  /// Whether [body] is the error by which an OAuth 2 server says the refresh
  /// token itself is no longer good (RFC 6749 §5.2).
  ///
  /// Read from text and from bytes too: a server that labels its JSON
  /// `text/plain` still says so, whatever `responseType` it is received in, and
  /// missing it would keep a dead session for good. Bytes that are not UTF-8 are
  /// replaced rather than refused: an accent in the description must not hide
  /// the error next to it.
  static bool _isInvalidGrant(Object? body) {
    var value = body;
    if (value is List<int>) value = utf8.decode(value, allowMalformed: true);
    if (value is String) {
      try {
        value = jsonDecode(value);
      } on FormatException {
        return false;
      }
    }
    return value is Map && value['error'] == 'invalid_grant';
  }

  /// Performs the simplified refresh flow using [AuthConfig.refreshEndpoint].
  ///
  /// Makes a POST request to the refresh endpoint with the refresh token,
  /// then invokes [AuthConfig.onTokenRefreshed] with the response.
  /// Lets exceptions propagate to [_handleRefresh] for error reporting.
  /// Errors from the [TokenProvider] are re-thrown as
  /// [TokenProviderException] so callers can distinguish them from HTTP
  /// failures.
  Future<bool> _performSimplifiedRefresh() async {
    String? refreshToken;
    try {
      refreshToken = await config.tokenProvider.getRefreshToken();
    } catch (e, st) {
      throw TokenProviderException(
        operation: TokenProviderOperation.read,
        message: 'Refresh token retrieval failed: $e',
        originalError: e,
        stackTrace: st,
      );
    }
    if (refreshToken == null || refreshToken.isEmpty) {
      return false;
    }

    final Response<dynamic> response;
    try {
      response = await dio.post<dynamic>(
        config.refreshEndpoint!,
        data: {config.refreshTokenBodyKey: refreshToken},
        options: Options(
          headers: config.refreshHeaders,
          extra: {isRefreshRequestKey: true},
        ),
      );
    } catch (e) {
      // Refused, but someone else has signed in since, and `onAuthFailure`
      // would sign them out. Only another token says so — a refused refresh
      // rotates nothing. An empty store does not: an interceptor of the app may
      // clear it on this very answer, and the app must still be told.
      if (_keepsSession(e) == null) {
        final stored = await _storedRefreshToken(orElse: refreshToken);
        if (stored != null && stored != refreshToken) {
          throw const _SessionChanged();
        }
      }
      rethrow;
    }

    // Signed out while the refresh was in flight: saving what it brought back
    // would reopen the session the user has just closed.
    //
    // Another token means another sign-in only when apix is the one to save.
    // Without `onTokenRefreshed` an interceptor of the app does, and has done
    // so by now: a server that rotates its refresh tokens would have every
    // successful refresh taken for a change of session.
    final stored = await _storedRefreshToken(orElse: refreshToken);
    final isReplaced = stored != refreshToken;
    if (stored == null || (isReplaced && config.onTokenRefreshed != null)) {
      throw const _SessionChanged();
    }

    if (config.onTokenRefreshed != null) {
      try {
        await config.onTokenRefreshed!(response);
      } catch (e, st) {
        throw TokenProviderException(
          operation: TokenProviderOperation.write,
          message: 'Token persistence failed in onTokenRefreshed: $e',
          originalError: e,
          stackTrace: st,
        );
      }
    }

    return true;
  }

  /// The refresh token now in store, `null` when it holds none.
  ///
  /// [orElse], the one the refresh was sent with, when the store cannot be
  /// read: nothing says the session changed, and what comes next is what
  /// reports a store that is failing.
  Future<String?> _storedRefreshToken({required String orElse}) async {
    try {
      final stored = await config.tokenProvider.getRefreshToken();
      return stored == null || stored.isEmpty ? null : stored;
    } catch (_) {
      return orElse;
    }
  }

  /// How long `_notifyAuthFailure` waits for the consumer's callback.
  ///
  /// Swallowing a *throwing* callback was never enough: one that simply never
  /// returns — an `await` on a navigation that needs a frame, a dialog waiting
  /// for a tap that never comes — blocks the notification, which runs *before*
  /// `_refreshCompleter.complete(...)`. Every queued request then waits on a
  /// completer nobody will ever complete. The queue does not fail; it stops,
  /// which is harder to notice and impossible to recover from.
  ///
  /// Five seconds is long enough for any reasonable cleanup and short enough
  /// that a hung one is a hiccup rather than a dead session.
  static const Duration _authFailureNotificationTimeout = Duration(seconds: 5);

  /// Notifies the consumer that the session is genuinely broken.
  ///
  /// Called exactly once per refresh attempt, even when multiple requests are
  /// queued behind the same refresh. [error] carries the failure reason, or
  /// `null` if the refresh returned `false` without throwing.
  ///
  /// Failures of the callback are swallowed, and that is load-bearing rather
  /// than lazy: this runs *before* `_refreshCompleter.complete(...)`, so a
  /// throwing `onAuthFailure` would leave every queued request waiting on a
  /// completer that is never completed — a deadlock, not a lost notification.
  /// [_authFailureNotificationTimeout] closes the same hole for a callback that
  /// hangs instead of throwing.
  ///
  /// Same contract as every other consumer callback (see `guardObserver`), and
  /// the same reason for not reporting the failure anywhere: there is no
  /// channel left that is known to work.
  Future<void> _notifyAuthFailure(Object? error) async {
    if (config.onAuthFailure != null) {
      try {
        await config.onAuthFailure!(config.tokenProvider, error)
            .timeout(_authFailureNotificationTimeout);
      } catch (_) {
        // Swallowing here keeps the refresh queue from deadlocking, and the
        // timeout keeps a callback that never returns from doing the same.
      }
    }
  }

  /// Retries a request with fresh token.
  ///
  /// Marks the request with [isAuthRetryKey] so that if it fails again
  /// with a refresh-triggering status code, no further refresh is attempted.
  /// The mark goes with the replay: `extra` outlives the call, and an app that
  /// sends the same [RequestOptions] again is due a refresh of its own.
  Future<Response<dynamic>> _retryRequest(RequestOptions requestOptions) async {
    String? token;
    try {
      token = await config.tokenProvider.getAccessToken();
    } catch (e, st) {
      // Same wrapping as `onRequest`, which had it and this path did not: a
      // caller catching `TokenProviderException` to detect a broken keychain
      // would have missed it here, on the one read that happens *after* a
      // successful refresh.
      throw TokenProviderException(
        operation: TokenProviderOperation.read,
        message: 'Token retrieval failed after refresh: $e',
        originalError: e,
        stackTrace: st,
      );
    }

    if (token != null && token.isNotEmpty) {
      requestOptions.headers[config.headerName] =
          config.formatHeaderValue(token);
    }

    requestOptions.extra[isAuthRetryKey] = true;
    try {
      return await dio.fetch<dynamic>(requestOptions);
    } finally {
      requestOptions.extra.remove(isAuthRetryKey);
    }
  }
}

/// Exception thrown when token refresh fails.
///
/// Extends [UnauthorizedException] so it can be caught with
/// `on UnauthorizedException catch` alongside normal 401 errors.
class AuthException extends UnauthorizedException {
  /// Creates an [AuthException] with the given [message].
  ///
  /// When the failure has an underlying cause (the exception that caused
  /// `_handleRefresh` to abort), pass it as [originalError] so callers can
  /// inspect it without losing the typed cause.
  const AuthException(
    String message, {
    super.originalError,
    super.stackTrace,
  }) : super(message: message);

  @override
  String toString() => 'AuthException: $message';
}

/// Outcome of a token refresh attempt — distinguishes success, an auth-class
/// failure, and a server that could not answer (where the user must NOT be
/// logged out).
sealed class _RefreshOutcome {
  const _RefreshOutcome();
}

class _RefreshSuccess extends _RefreshOutcome {
  const _RefreshSuccess();
}

class _RefreshAuthFailure extends _RefreshOutcome {
  final Object? error;
  const _RefreshAuthFailure(this.error);
}

/// The session changed hands while the refresh was in flight, so its result
/// belongs to nobody: not saved, and not reported as a failure.
class _RefreshAbandoned extends _RefreshOutcome {
  const _RefreshAbandoned();
}

/// Raised inside a refresh to end it as [_RefreshAbandoned].
class _SessionChanged implements Exception {
  const _SessionChanged();
}

/// The refresh failed for a reason that says nothing about the session — see
/// `AuthInterceptor._keepsSession`.
class _RefreshUnavailable extends _RefreshOutcome {
  final ApiException exception;
  const _RefreshUnavailable(this.exception);
}

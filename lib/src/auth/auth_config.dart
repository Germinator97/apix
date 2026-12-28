import 'package:dio/dio.dart';

import 'token_provider.dart';

/// Callback for refreshing tokens (legacy approach).
///
/// Should use the refresh token to obtain new access/refresh tokens,
/// then call [TokenProvider.saveTokens] with the new values.
///
/// Returns `true` if refresh was successful, `false` when the session is over.
///
/// **Let the `DioException` of a failed call out rather than returning
/// `false`.** `false` always ends the session; an exception is read the way the
/// refresh of `refreshEndpoint` is, so a server that is down does not sign the
/// user out — see [OnAuthFailureCallback].
///
/// Prefer a [Dio] of your own for the refresh call. Sent through the client
/// being refreshed it works, but carries the expired token, and a `401` it
/// receives is handed back to you as it is instead of starting a refresh.
///
/// The user may sign out while this runs, and only you can tell: apix checks it
/// for `refreshEndpoint` with `onTokenRefreshed`, but here you save the tokens
/// yourself. Save them only if [TokenProvider.getRefreshToken] still returns the
/// one you sent.
///
/// Consider using `refreshEndpoint` with `OnTokenRefreshedCallback` instead
/// for a simpler refresh flow.
typedef RefreshCallback = Future<bool> Function(TokenProvider tokenProvider);

/// Callback invoked after successful token refresh with raw response.
///
/// The developer is responsible for parsing the response and saving tokens.
///
/// Example:
/// ```dart
/// onTokenRefreshed: (response) async {
///   final data = response.data;
///   await tokenProvider.saveTokens(
///     data['access_token'],
///     data['refresh_token'],
///   );
/// },
/// ```
typedef OnTokenRefreshedCallback = Future<void> Function(
    Response<dynamic> response);

/// Callback invoked when a token refresh ends the session.
///
/// Called, for both the simplified and the legacy flow, when the refresh:
/// - is answered `401`, `403`, or `400` with the OAuth error `invalid_grant`
///   (`{"error": "invalid_grant"}`);
/// - is answered any other status not listed below — `404`, `409`, `410`,
///   `419`, `422`…;
/// - returned `false`, or had no refresh token to send;
/// - is refused by dio's `validateCertificate`: dio calls it once the exchange
///   is over, so the refresh token has reached that server. Except when your
///   `onRefresh` calls through an `ApiClient`: it throws a `NetworkException`,
///   and the session is kept;
/// - failed on the token storage, or with any other exception that carries no
///   status.
///
/// **Not called** when the server could not answer: no connection, a timeout,
/// `408`, `429`, `5xx`, or a `400` whose body is not `invalid_grant`. The tokens
/// are left alone and the waiting requests fail with the refresh's own
/// exception: `ServerException`, `TooManyRequestsException`,
/// `ConnectionException`…
///
/// A secure connection that dropped while being negotiated, or whose certificate
/// the device refused, is one of those cases: nothing was sent, so the server
/// has refused nothing. The caller receives an `ApiException` with the
/// `HandshakeException` in `originalError`.
///
/// A `400` that claims JSON and cannot be read keeps the session with
/// `refreshEndpoint`, and ends it when your `onRefresh` sent it with a plain
/// [Dio], which drops the status of a body it cannot decode.
///
/// The [error] parameter contains the reason for the failure, which can be:
/// - A [DioException] if the refresh HTTP call failed
/// - A `TokenProviderException` if the storage or the
///   [OnTokenRefreshedCallback] threw, with `refreshEndpoint`
/// - Whatever your `onRefresh` threw, as it is
/// - `null` if the refresh token was missing or the refresh returned `false`
///
/// Use this to clear stored tokens, redirect to login, or log the user out.
///
/// Example:
/// ```dart
/// onAuthFailure: (tokenProvider, error) async {
///   debugPrint('Auth failed: $error');
///   await tokenProvider.clearTokens();
///   router.go('/login');
/// },
/// ```
typedef OnAuthFailureCallback = Future<void> Function(
    TokenProvider tokenProvider, Object? error);

/// Configuration for authentication handling.
///
/// There are two approaches for token refresh:
///
/// **1. Simplified approach (recommended):** Use [refreshEndpoint] with [onTokenRefreshed]
/// ```dart
/// final authConfig = AuthConfig(
///   tokenProvider: SecureTokenProvider(),
///   refreshEndpoint: '/auth/refresh',
///   onTokenRefreshed: (response) async {
///     final data = response.data;
///     await tokenProvider.saveTokens(
///       data['access_token'],
///       data['refresh_token'],
///     );
///   },
///   onAuthFailure: (tokenProvider, error) async {
///     await tokenProvider.clearTokens();
///     // Navigate to login, show dialog, etc.
///   },
/// );
/// ```
///
/// **2. Legacy approach:** Use [onRefresh] callback for full control
/// ```dart
/// // A Dio of its own: the client being refreshed is waiting for this call.
/// final refreshDio = Dio(BaseOptions(baseUrl: 'https://api.example.com'));
///
/// final authConfig = AuthConfig(
///   tokenProvider: MyTokenProvider(),
///   onRefresh: (provider) async {
///     final refreshToken = await provider.getRefreshToken();
///     if (refreshToken == null) return false;
///
///     final response = await refreshDio.post('/auth/refresh', data: {
///       'refresh_token': refreshToken,
///     });
///
///     await provider.saveTokens(
///       response.data['access_token'],
///       response.data['refresh_token'],
///     );
///     return true;
///   },
/// );
/// ```
class AuthConfig {
  /// The token provider for managing authentication tokens.
  final TokenProvider tokenProvider;

  /// Callback to refresh tokens when a refresh-triggering status code is received.
  ///
  /// This is the legacy approach. Consider using [refreshEndpoint] with
  /// [onTokenRefreshed] for a simpler flow.
  ///
  /// If both [onRefresh] and [refreshEndpoint] are null, no automatic refresh
  /// will be attempted. If both are provided, [refreshEndpoint] takes priority.
  final RefreshCallback? onRefresh;

  /// Endpoint for token refresh, relative to the base URL.
  ///
  /// When provided, ApiX automatically handles the refresh HTTP call.
  /// The refresh token is sent in the request body using [refreshTokenBodyKey].
  ///
  /// Example: '/auth/refresh' or '/api/v1/token/refresh'
  final String? refreshEndpoint;

  /// Optional headers to include in the refresh request.
  ///
  /// These headers are added to the refresh request in addition to any
  /// default headers configured on the client.
  final Map<String, String>? refreshHeaders;

  /// Callback invoked with the raw [Response] after a successful refresh.
  ///
  /// The developer is responsible for parsing the response and calling
  /// [TokenProvider.saveTokens] with the new tokens.
  ///
  /// Not called when [TokenProvider.getRefreshToken] no longer returns the
  /// token the refresh was sent with — the user signed out, or someone else
  /// signed in, while it was in flight. The waiting requests then fail with an
  /// `AuthException`, and [onAuthFailure] is not called either.
  ///
  /// Only used when [refreshEndpoint] is provided — and needed there unless
  /// something else stores the new tokens, a cookie jar or an interceptor of
  /// your own. When nothing does, the refresh succeeds and changes nothing: the
  /// request is replayed with the old token, its `401` reaches the caller, and
  /// [onAuthFailure] is not called.
  ///
  /// **Store the tokens in one place: here, or in that interceptor, never
  /// both.** The interceptor runs first, so a refresh token it has just
  /// replaced looks like someone else signing in: this callback is not called
  /// and the waiting requests fail with an `AuthException`, at every refresh.
  /// Without this callback a replaced token is taken as the refresh's own: only a
  /// sign-out that left the store empty is recognised, and an interceptor that
  /// stores the new tokens has filled it again by then. Have it check first that
  /// [TokenProvider.getRefreshToken] still returns the token that was sent.
  final OnTokenRefreshedCallback? onTokenRefreshed;

  /// Callback invoked when a token refresh ends the session.
  ///
  /// Not called when the server could not answer; [OnAuthFailureCallback] has
  /// the exact list.
  ///
  /// With [refreshEndpoint], a refusal is also kept from it when the store holds
  /// **another** refresh token than the one sent: a refused refresh replaces
  /// nothing, so someone else has signed in meanwhile, and clearing the tokens
  /// would sign them out. It is called when the token is still there, and when
  /// none is left — an interceptor of yours may have cleared it on that answer.
  ///
  /// Use this to clear stored tokens and redirect the user to login.
  /// Called once per refresh attempt, even if multiple requests were queued.
  final OnAuthFailureCallback? onAuthFailure;

  /// Key name for the refresh token in the request body.
  ///
  /// Defaults to 'refresh_token'.
  final String refreshTokenBodyKey;

  /// The header name for the authorization token.
  ///
  /// Defaults to 'Authorization'.
  final String headerName;

  /// The prefix for the token value in the header.
  ///
  /// Defaults to 'Bearer'. Set to empty string for no prefix.
  final String headerPrefix;

  /// HTTP status codes that trigger a token refresh.
  ///
  /// Defaults to `[401]`.
  final List<int> refreshStatusCodes;

  /// Hosts, besides the one of `baseUrl`, that may receive the token.
  ///
  /// `null`, the default, sends it **everywhere**: a request whose path is a
  /// whole URL (`get('https://files.example.com/…')`) ignores `baseUrl`, and
  /// carries the token to that server. Its `401` even starts a refresh.
  ///
  /// Any list, an empty one included, restricts it: the token is attached, and
  /// a refresh started, only for the origin of `baseUrl` — same scheme, host
  /// and port — and for the hosts listed. An entry is a host
  /// (`files.example.com`, on any port) or a host and a port
  /// (`files.example.com:8443`); subdomains are not implied. When `baseUrl` is
  /// `https`, a listed host reached over `http` does not get the token.
  ///
  /// A header you set on the request yourself is sent wherever you send the
  /// request.
  ///
  /// **A redirect is another matter**: the server chose that address, not you.
  /// [headerName], the [refreshHeaders], `Authorization`, `X-Api-Key`, `Cookie`
  /// and `Proxy-Authorization` do not follow one to another scheme, host or
  /// port, whoever set them, and a `401` from there starts no refresh. All but
  /// the last two still follow to a host of this list, but never from `https`
  /// to `http`. Whatever the list says, they follow from `http` to `https` on
  /// one and the same host (default ports). A header dropped on the way does not
  /// come back, even if the chain returns to the first server.
  ///
  /// A secret sent under any other name follows every redirect. Set
  /// `followRedirects: false` in the `Options` of a request to follow none: the
  /// `3xx` is then an error.
  ///
  /// None of this applies on the web, where the browser follows the redirects
  /// itself, and it is not tested with native adapters (Cronet, Cupertino).
  final List<String>? trustedHosts;

  /// Creates an [AuthConfig].
  const AuthConfig({
    required this.tokenProvider,
    this.onRefresh,
    this.refreshEndpoint,
    this.refreshHeaders,
    this.onTokenRefreshed,
    this.onAuthFailure,
    this.refreshTokenBodyKey = 'refresh_token',
    this.headerName = 'Authorization',
    this.headerPrefix = 'Bearer',
    this.refreshStatusCodes = const [401],
    this.trustedHosts,
  });

  /// Whether a request to [uri] may carry the token, for a client on [baseUrl].
  ///
  /// See [trustedHosts].
  bool trusts(Uri uri, {required String baseUrl}) {
    final trusted = trustedHosts;
    if (trusted == null) return true;

    final base = Uri.tryParse(baseUrl);
    if (base != null &&
        uri.scheme == base.scheme &&
        uri.host == base.host &&
        uri.port == base.port) {
      return true;
    }
    if (base?.scheme == 'https' && uri.scheme != 'https') return false;
    return trusted.any((entry) {
      final host = entry.toLowerCase();
      return host == uri.host || host == '${uri.host}:${uri.port}';
    });
  }

  /// Formats the authorization header value.
  String formatHeaderValue(String token) {
    if (headerPrefix.isEmpty) {
      return token;
    }
    return '$headerPrefix $token';
  }

  /// Returns true if the given status code should trigger a token refresh.
  bool shouldRefresh(int statusCode) {
    return refreshStatusCodes.contains(statusCode);
  }

  /// Returns true if simplified refresh flow is configured.
  bool get hasSimplifiedRefresh => refreshEndpoint != null;

  /// Creates a copy of this config with the given fields replaced.
  ///
  /// **A `null` argument means "keep the current value", never "clear it".**
  /// Passing `null` explicitly cannot remove a callback or an optional field —
  /// build a fresh config for that. The usual Dart limitation, stated because
  /// the alternative is discovering it from a callback that kept firing after
  /// you thought you had removed it.
  AuthConfig copyWith({
    TokenProvider? tokenProvider,
    RefreshCallback? onRefresh,
    String? refreshEndpoint,
    Map<String, String>? refreshHeaders,
    OnTokenRefreshedCallback? onTokenRefreshed,
    OnAuthFailureCallback? onAuthFailure,
    String? refreshTokenBodyKey,
    String? headerName,
    String? headerPrefix,
    List<int>? refreshStatusCodes,
    List<String>? trustedHosts,
  }) {
    return AuthConfig(
      tokenProvider: tokenProvider ?? this.tokenProvider,
      onRefresh: onRefresh ?? this.onRefresh,
      refreshEndpoint: refreshEndpoint ?? this.refreshEndpoint,
      refreshHeaders: refreshHeaders ?? this.refreshHeaders,
      onTokenRefreshed: onTokenRefreshed ?? this.onTokenRefreshed,
      onAuthFailure: onAuthFailure ?? this.onAuthFailure,
      refreshTokenBodyKey: refreshTokenBodyKey ?? this.refreshTokenBodyKey,
      headerName: headerName ?? this.headerName,
      headerPrefix: headerPrefix ?? this.headerPrefix,
      refreshStatusCodes: refreshStatusCodes ?? this.refreshStatusCodes,
      trustedHosts: trustedHosts ?? this.trustedHosts,
    );
  }
}

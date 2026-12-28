import 'dart:async';
import 'dart:io' show RedirectException, RedirectInfo;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import '../auth/auth_config.dart';
import '../auth/redirect_credentials.dart';

/// What sends one request and answers with its response:
/// [HttpClientAdapter.fetch].
typedef AdapterFetch = Future<ResponseBody> Function(
  RequestOptions options,
  Stream<Uint8List>? requestStream,
  Future<void>? cancelFuture,
);

/// Follows redirects in place of the HTTP client, to leave the credentials
/// behind when the server changes.
///
/// dart:io only drops `Authorization` and `Cookie`: an API key or a session
/// header goes to whatever server the redirect names, and there is no hook to
/// stop it. Native clients have the same kind of list.
///
/// Placed under every interceptor, so that one call is still one request to all
/// of them. Which redirects are followed, with which method and how many times
/// is dart:io's own rule, written again here.
///
/// A request that carries no credential, or that is not to be followed, is
/// passed on untouched.
class RedirectFollower {
  /// Creates a [RedirectFollower] watching over [credentialHeaders].
  ///
  /// [baseUrl] is read at each redirect: an app may change it on a live client.
  RedirectFollower({
    required Iterable<String> credentialHeaders,
    required String Function() baseUrl,
    AuthConfig? auth,
  })  : _credentials = {
          for (final header in credentialHeaders) header.toLowerCase(),
          ...singleServerCredentials,
        },
        _baseUrl = baseUrl,
        _auth = auth;

  final Set<String> _credentials;
  final String Function() _baseUrl;
  final AuthConfig? _auth;

  /// Headers a redirected request never takes from the one before.
  ///
  /// The first two describe a body that is no longer sent. dart:io writes the
  /// others itself on every request, and does not replace them on a redirect.
  static const Set<String> _perRequestHeaders = {
    'content-length',
    'transfer-encoding',
    'host',
    'user-agent',
    'accept-encoding',
  };

  /// Sends [options] with [send], and follows where the answer leads.
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture, {
    required AdapterFetch send,
  }) {
    final hasCredential = options.headers.entries.any((header) =>
        header.value != null &&
        _credentials.contains(header.key.toLowerCase()));
    return options.followRedirects && hasCredential
        ? _follow(options, requestStream, cancelFuture, send)
        : send(options, requestStream, cancelFuture);
  }

  Future<ResponseBody> _follow(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
    AdapterFetch send,
  ) async {
    try {
      final budget = _ReceiveBudget(options);
      final redirects = <RedirectInfo>[];
      // A copy, here and at each redirect: the interceptors read and replay the
      // original. Its `extra` is shared, as adapters may leave notes in it.
      var request =
          options.copyWith(followRedirects: false, extra: options.extra);
      var body = await send(
          request, budget.startedBySending(requestStream), cancelFuture);

      while (_isRedirect(request.method, body.statusCode)) {
        await _discard(body, budget, cancelFuture);
        if (options.cancelToken?.isCancelled ?? false) {
          throw _cancelled(options);
        }
        if (redirects.length >= options.maxRedirects) {
          throw RedirectException('Redirect limit exceeded', redirects);
        }

        final next = _nextRequest(request, body, redirects);
        final location = next.uri;
        if (redirects.any((redirect) => redirect.location == location)) {
          throw RedirectException('Redirect loop detected', redirects);
        }
        redirects.add(_Redirect(body.statusCode, next.method, location));
        request = next;

        final abort = Completer<void>();
        void stop() {
          if (!abort.isCompleted) abort.complete();
        }

        unawaited(cancelFuture?.whenComplete(stop));
        body = await budget.within(
          // Cancelled, the adapter of dio 5.4 never answers: the wait has to end
          // by itself, or its timer outlives the call.
          () => Future.any([
            send(next, null, abort.future),
            abort.future.then((_) => throw _cancelled(options)),
          ]),
          onExceeded: stop,
        );
      }

      body.stream = body.stream.handleError(
        (Object error, StackTrace stackTrace) => Error.throwWithStackTrace(
          _about(options, error as DioException),
          stackTrace,
        ),
        test: (error) => error is DioException,
      );
      return redirects.isEmpty ? body : _FollowedBody(body, redirects);
    } on DioException catch (e, stackTrace) {
      Error.throwWithStackTrace(_about(options, e), stackTrace);
    }
  }

  /// dart:io's rule: a `POST` only goes on after a `303`, and other methods
  /// that write never do.
  static bool _isRedirect(String method, int status) => switch (method) {
        'GET' || 'HEAD' => const {301, 302, 303, 307, 308}.contains(status),
        'POST' => status == 303,
        _ => false,
      };

  /// The request [body] redirects [previous] to.
  ///
  /// Throws what dart:io throws for an answer that leads nowhere, so that a
  /// token refresh caught in a loop still keeps the session.
  RequestOptions _nextRequest(
    RequestOptions previous,
    ResponseBody body,
    List<RedirectInfo> redirects,
  ) {
    final locations = Headers.fromMap(body.headers)['location'] ?? const [];
    if (locations.length != 1) {
      throw RedirectException(
        locations.isEmpty
            ? 'Server response has no Location header for redirect'
            : 'Server response has more than one Location header',
        redirects,
      );
    }

    final from = previous.uri;
    final to = from.resolveUri(Uri.parse(locations.single));
    if (!to.isScheme('http') && !to.isScheme('https')) {
      throw ArgumentError("Unsupported scheme '${to.scheme}' in a redirect");
    }

    // `uri` appends `queryParameters` to the path: left in place, those of the
    // first request would end up in the address the server named.
    final next = previous.copyWith(
      method: body.statusCode == 303 && previous.method == 'POST'
          ? 'GET'
          : previous.method,
      path: to.toString(),
      queryParameters: {},
      extra: previous.extra,
    )..data = null;
    // Taken off the copy of the previous request, not of the first one: what
    // was left behind once does not come back, wherever the chain goes.
    next.headers.removeWhere((name, _) {
      final header = name.toLowerCase();
      return _perRequestHeaders.contains(header) ||
          (_credentials.contains(header) &&
              !credentialFollows(header,
                  from: from, to: to, baseUrl: _baseUrl(), auth: _auth));
    });
    return next;
  }

  /// Reads [body] to its end, which gives its connection back for the next
  /// request; or drops both when time runs out or the call is cancelled.
  static Future<void> _discard(
    ResponseBody body,
    _ReceiveBudget budget,
    Future<void>? cancelFuture,
  ) {
    final done = Completer<void>();
    final subscription = body.stream.listen(
      null,
      onError: (Object error, StackTrace stackTrace) {
        if (!done.isCompleted) done.completeError(error, stackTrace);
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    void drop() {
      if (done.isCompleted) return;
      done.complete();
      unawaited(subscription.cancel());
      _close(body);
    }

    unawaited(cancelFuture?.whenComplete(drop));
    return budget.within(() => done.future, onExceeded: drop);
  }

  static DioException _cancelled(RequestOptions options) =>
      options.cancelToken?.cancelError ??
      DioException.requestCancelled(requestOptions: options, reason: null);

  /// [error] about [options], the request the interceptors know.
  ///
  /// The adapter reports the copy it was given. A retry reads the request from
  /// the error: it would start from the last redirect, without the token.
  static DioException _about(RequestOptions options, DioException error) {
    if (identical(error.requestOptions, options)) return error;
    error.response?.requestOptions = options;
    return error.copyWith(requestOptions: options);
  }
}

/// The time dio's `receiveTimeout` gives to a whole chain of redirects.
///
/// Followed by dart:io, the chain counted as one wait. Following it here starts
/// a wait per request, and would let a chain last as many times longer.
class _ReceiveBudget {
  _ReceiveBudget(this._options);

  final RequestOptions _options;
  final Stopwatch _clock = Stopwatch();

  /// Starts the clock once [body] is sent, or now when there is none.
  Stream<Uint8List>? startedBySending(Stream<Uint8List>? body) {
    if (body == null) {
      _clock.start();
      return null;
    }
    return body.transform(StreamTransformer<Uint8List, Uint8List>.fromHandlers(
      handleDone: (sink) {
        _clock.start();
        sink.close();
      },
    ));
  }

  /// Runs [work] in the time left, or calls [onExceeded] and throws the
  /// timeout dio would have thrown.
  Future<T> within<T>(
    Future<T> Function() work, {
    required void Function() onExceeded,
  }) {
    final limit = _options.receiveTimeout ?? Duration.zero;
    if (limit <= Duration.zero) return work();

    Never exceeded() {
      onExceeded();
      throw DioException.receiveTimeout(
        timeout: limit,
        requestOptions: _options,
      );
    }

    final left = limit - _clock.elapsed;
    if (left <= Duration.zero) exceeded();
    return work().timeout(left, onTimeout: exceeded);
  }
}

/// The last answer of a chain, telling the redirects that led to it.
class _FollowedBody extends ResponseBody {
  _FollowedBody(this._last, List<RedirectInfo> redirects)
      : super(
          _last.stream,
          _last.statusCode,
          statusMessage: _last.statusMessage,
          isRedirect: true,
          redirects: [
            for (final redirect in redirects)
              RedirectRecord(
                  redirect.statusCode, redirect.method, redirect.location),
          ],
          headers: _last.headers,
        ) {
    extra = _last.extra;
  }

  final ResponseBody _last;

  /// Overrides `ResponseBody.close`, by which dio lets go of what the adapter
  /// holds. dio 5.4 has no such method, hence no `@override`.
  // ignore: annotate_overrides
  void close() => _close(_last);
}

/// Calls `ResponseBody.close` on [body], where dio has one: see
/// [_FollowedBody.close].
void _close(ResponseBody body) {
  try {
    // ignore: avoid_dynamic_calls
    (body as dynamic).close();
  } on NoSuchMethodError {
    // dio 5.4: cancelling the stream is all there is to do.
  }
}

class _Redirect implements RedirectInfo {
  const _Redirect(this.statusCode, this.method, this.location);

  @override
  final int statusCode;

  @override
  final String method;

  @override
  final Uri location;
}

/// An adapter given by the app, with a [RedirectFollower] in front of it.
class RedirectAdapter implements HttpClientAdapter {
  /// Creates a [RedirectAdapter] around [_inner].
  RedirectAdapter(this._inner, this._follower);

  final HttpClientAdapter _inner;
  final RedirectFollower _follower;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      _follower.fetch(options, requestStream, cancelFuture, send: _inner.fetch);

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

/// dio's own default adapter, with a [RedirectFollower] in front of it.
///
/// A subclass rather than a [RedirectAdapter]: apps reach the default adapter
/// with `client.dio.httpClientAdapter as IOHttpClientAdapter` to configure it.
class RedirectIOAdapter extends IOHttpClientAdapter {
  /// Creates a [RedirectIOAdapter].
  RedirectIOAdapter(this._follower);

  final RedirectFollower _follower;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      _follower.fetch(options, requestStream, cancelFuture, send: super.fetch);
}

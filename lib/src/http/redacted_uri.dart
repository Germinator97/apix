/// What replaces a value apix withholds.
const String redactedValue = '[REDACTED]';

/// Renders [uri] with its query **values** replaced, keeping the names.
///
/// `https://api.test/reset?token=abc&lang=fr` becomes
/// `https://api.test/reset?token=[REDACTED]&lang=[REDACTED]`.
///
/// A `user:password@` in front of the host is replaced too.
///
/// ## Why the names stay
///
/// Removing the query outright would be the safe-looking choice and a worse
/// one: knowing *which* parameters a failing request carried is most of the
/// value of having the URL at all, and a report that cannot distinguish
/// `?page=` from `?token=` sends the reader back to the code. Names are
/// written by the API, values by the caller — it is the values that carry the
/// session token, an email address, the search term someone typed.
///
/// ## Why the path is left alone
///
/// A path can identify too (`/users/1234/orders`), and redacting it would
/// collapse every endpoint into one unreadable string — destroying the
/// grouping that makes a tracker useful. Where a path segment is sensitive,
/// that is a decision about your API's shape, not something this function can
/// take back. `EncryptedCacheStorage` documents the same boundary for the same
/// reason.
/// The result is assembled as text rather than through `Uri.replace`, which
/// percent-encodes the placeholder into `%5BREDACTED%5D` — correct as a URI and
/// unreadable as a report, which is the only thing this string is ever used as.
String redactQueryValues(Uri uri, {String placeholder = redactedValue}) {
  if (uri.query.isEmpty && uri.userInfo.isEmpty) return uri.toString();

  final names = _queryNames(uri.query).toList()..sort();
  final redacted = names.map((name) => '$name=$placeholder').join('&');

  final buffer = StringBuffer();
  if (uri.hasScheme) buffer.write('${uri.scheme}://');
  if (uri.userInfo.isNotEmpty) buffer.write('$placeholder@');
  buffer
    ..write(uri.authority.substring(uri.authority.lastIndexOf('@') + 1))
    ..write(uri.path);
  if (names.isNotEmpty) buffer.write('?$redacted');
  if (uri.hasFragment) buffer.write('#${uri.fragment}');

  return buffer.toString();
}

/// The parameter names of [query], decoded where they can be.
///
/// Not `Uri.queryParameters`, which decodes the values too and throws on one
/// that is not UTF-8 (`?q=%E9`, a Latin-1 "é"): the value being withheld was
/// what made the whole report disappear.
Set<String> _queryNames(String query) => {
      for (final parameter in query.split('&'))
        if (parameter.isNotEmpty) _decoded(parameter.split('=').first),
    };

String _decoded(String name) {
  try {
    return Uri.decodeQueryComponent(name);
  } catch (_) {
    return name;
  }
}

/// [redactQueryValues] for a request path as the caller wrote it.
///
/// `RequestOptions.path` is what was passed to `get(...)`: `/users`, but also
/// `/reset?token=abc`, or a whole URL. One with nothing to withhold comes back
/// as it was; one that is not a URI loses everything after its `?`.
String redactPath(String path) {
  final uri = Uri.tryParse(path);
  if (uri != null) {
    return uri.query.isEmpty && uri.userInfo.isEmpty
        ? path
        : redactQueryValues(uri);
  }
  final query = path.indexOf('?');
  return query < 0 ? path : '${path.substring(0, query)}?$redactedValue';
}

/// [text] with every `http(s)` URL in it rendered by [redactQueryValues].
///
/// For error messages: dart:io ends the text of an `HttpException` with
/// `uri = <the whole address>`, query included.
String redactUrlsIn(String text) => text.replaceAllMapped(
      _urlInText,
      (match) => redactPath(match[0]!),
    );

final RegExp _urlInText = RegExp(r'https?://\S+', caseSensitive: false);

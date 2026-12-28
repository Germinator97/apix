import 'package:dio/dio.dart';

import 'auth_config.dart';

/// Credentials that belong to the one server they were sent to, in lower case.
///
/// None of them survives a change of server, not even towards a host the app
/// trusts: a cookie is that server's own, and `Proxy-Authorization` is for the
/// proxy on the way to it. The list is dart:io's, `Set-Cookie` added.
///
/// `authorization` is left out on purpose, and this is the only place that says
/// so: it follows to a host of `trustedHosts`, and from `http` to `https` on
/// the same host, like any other header carrying the token. dart:io drops it in
/// both cases, unless the listed host is a subdomain of the first, on the same
/// scheme and port. Adding it here is all it takes to drop it as well.
const Set<String> singleServerCredentials = {
  'cookie',
  'cookie2',
  'set-cookie',
  'www-authenticate',
  'proxy-authenticate',
  'proxy-authorization',
};

/// Whether the credential in [header] may go along with a redirect.
///
/// The redirect leads from [from] to [to], both absolute, for a client on
/// [baseUrl] configured with [auth].
///
/// The one rule for whoever has to know: the adapter that follows the redirect,
/// and the interceptor that later asks whether a `401` is about the token.
///
/// [AuthConfig.trusts] is not asked when there is no list: it then says yes to
/// every server, which is about an address the app chose. This one was chosen
/// by a server. Nor is it asked for a host that moves to `https`: see
/// [_isUpgrade].
bool credentialFollows(
  String header, {
  required Uri from,
  required Uri to,
  required String baseUrl,
  AuthConfig? auth,
}) {
  if (_isSameServer(from, to)) return true;
  if (singleServerCredentials.contains(header.toLowerCase())) return false;
  if (_isUpgrade(from, to)) return true;
  if (from.isScheme('https') && !to.isScheme('https')) return false;
  if (auth == null || auth.trustedHosts == null) return false;
  return auth.trusts(to, baseUrl: baseUrl);
}

/// Whether the server that answered was entitled to the credential in [header].
///
/// The request went to [start] and was led through [redirects]. The location of
/// each is resolved against the one before: dart:io reports them as the servers
/// wrote them, and a relative one would otherwise pass for another server.
bool credentialReachedAnswer(
  String header, {
  required Uri start,
  required List<RedirectRecord> redirects,
  required String baseUrl,
  AuthConfig? auth,
}) {
  var from = start;
  for (final redirect in redirects) {
    final to = from.resolveUri(redirect.location);
    if (!credentialFollows(header,
        from: from, to: to, baseUrl: baseUrl, auth: auth)) {
      return false;
    }
    from = to;
  }
  return true;
}

bool _isSameServer(Uri a, Uri b) =>
    a.isScheme(b.scheme) && a.host == b.host && a.port == b.port;

/// The same host, from plain `http` to `https`, both on their default port.
///
/// The credential has already travelled in clear by then, and dropping it would
/// break the clients whose `baseUrl` was left on `http`. `trustedHosts` has no
/// say: it is about other hosts than this one.
bool _isUpgrade(Uri from, Uri to) =>
    from.isScheme('http') &&
    from.port == 80 &&
    to.isScheme('https') &&
    to.port == 443 &&
    from.host == to.host;

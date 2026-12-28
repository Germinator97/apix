import 'dart:async';

/// Zone key under which a token refresh marks everything it runs.
///
/// Lives outside both `auth/` and `cache/`: the first sets the mark, both read
/// it, and neither should depend on the other.
const Object _refreshZoneKey = #apixRefresh;

/// Runs [body] marked as part of [refresh], which completes when it is over.
T runInsideRefresh<T>(Completer<Object?> refresh, T Function() body) =>
    runZoned(body, zoneValues: {_refreshZoneKey: refresh});

/// The refresh that started the current code, or `null` once it is over.
///
/// What a refresh sends must not wait for a request that is itself waiting for
/// the refresh: neither would ever end. The zone is what links the two —
/// nothing on the request itself says who sent it.
///
/// `null` once over, because what a callback leaves running (a timer, a
/// listener) keeps the zone long after, and must go back to normal.
Completer<Object?>? get enclosingRefresh {
  final refresh = Zone.current[_refreshZoneKey];
  return refresh is Completer<Object?> && !refresh.isCompleted ? refresh : null;
}

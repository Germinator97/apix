import 'package:sentry_flutter/sentry_flutter.dart';

/// The trace lifecycle `SentrySetup` last configured Sentry with.
///
/// Sentry does not say which lifecycle is live — the hub's options are
/// `@internal` — yet `TracingConfig.defaultSpanStarter` needs to know: in the
/// static lifecycle with no transaction bound there is nothing to trace, and
/// asking the streaming API anyway makes Sentry log a warning on every
/// request. apix knows the answer only when it configured Sentry itself, so
/// `SentrySetup` writes it here, after `configureOptions` has had its say.
///
/// Null when Sentry was initialised some other way: the starter then asks
/// both APIs, each answering only in its own lifecycle.
///
/// Not exported: an implementation detail between two apix files.
abstract final class TraceLifecycleRecord {
  /// The lifecycle `SentrySetup` configured, or null.
  static SentryTraceLifecycle? configured;
}

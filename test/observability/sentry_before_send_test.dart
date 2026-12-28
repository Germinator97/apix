import 'dart:async';

import 'package:apix/apix.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

/// Guards the function that decides what Sentry never sees.
///
/// `beforeSend` is a filter, and a filter is the one kind of component whose
/// bug is invisible by construction: it produces an absence, and an absence
/// reads as a quiet day. It sits inside the reporting channel itself, so a
/// mistake here also removes the instrument that would have denounced it.
///
/// `isNetworkNoiseError` had exactly that history — it discarded every server
/// error ApiX reported, for months, silently. These tests exercise what
/// **passes** at least as hard as what is dropped.
void main() {
  SentrySetupOptions optionsWith({
    bool filterNetworkNoise = true,
    String environment = 'production',
    FutureOr<SentryEvent?> Function(SentryEvent, Hint)? customBeforeSend,
  }) =>
      SentrySetupOptions(
        dsn: 'https://public@example.test/1',
        environment: environment,
        filterNetworkNoise: filterNetworkNoise,
        customBeforeSend: customBeforeSend,
      );

  SentryEvent eventFor(Object error) => SentryEvent(
        exceptions: [
          SentryException(
            type: error.runtimeType.toString(),
            value: error.toString(),
            throwable: error,
          ),
        ],
      );

  group('beforeSend — what must get through', () {
    test('a server error is sent', () {
      final result = SentrySetup.beforeSendForTesting(
        eventFor(const ServerException(message: 'boom', statusCode: 500)),
        Hint(),
        optionsWith(),
      );

      expect(result, isNotNull,
          reason: 'this is the category the filter used to swallow whole');
    });

    test('a business failure raised by a responseValidator is sent', () {
      final result = SentrySetup.beforeSendForTesting(
        eventFor(const ApiException(message: 'out of stock')),
        Hint(),
        optionsWith(),
      );

      expect(result, isNotNull);
    });

    test('an event with no exceptions at all is sent', () {
      final result = SentrySetup.beforeSendForTesting(
        SentryEvent(message: SentryMessage('a plain log')),
        Hint(),
        optionsWith(),
      );

      expect(result, isNotNull,
          reason: 'nothing here is network noise, so nothing may be dropped');
    });
  });

  group('beforeSend — what is dropped', () {
    test('an apix NetworkException is transport noise', () {
      final result = SentrySetup.beforeSendForTesting(
        eventFor(const ConnectionException(message: 'offline')),
        Hint(),
        optionsWith(),
      );

      expect(result, isNull);
    });

    test('filterNetworkNoise: false lets even that through', () {
      final result = SentrySetup.beforeSendForTesting(
        eventFor(const ConnectionException(message: 'offline')),
        Hint(),
        optionsWith(filterNetworkNoise: false),
      );

      expect(result, isNotNull,
          reason: 'the switch has to actually switch — a filter that ignores '
              'its own opt-out is the same defect one level up');
    });
  });

  group('beforeSend — the consumer callback', () {
    test('is consulted, and its refusal is honoured', () {
      var called = false;
      final result = SentrySetup.beforeSendForTesting(
        eventFor(const ServerException(message: 'boom', statusCode: 500)),
        Hint(),
        optionsWith(customBeforeSend: (event, hint) {
          called = true;
          return null;
        }),
      );

      expect(called, isTrue);
      expect(result, isNull);
    });

    test('never sees an event the noise filter already dropped', () {
      var called = false;
      SentrySetup.beforeSendForTesting(
        eventFor(const ConnectionException(message: 'offline')),
        Hint(),
        optionsWith(customBeforeSend: (event, hint) {
          called = true;
          return event;
        }),
      );

      expect(called, isFalse,
          reason: 'apix filters first; a consumer wanting the noise turns '
              'filterNetworkNoise off');
    });

    test('receives the real hint, not a fresh one', () {
      Hint? seen;
      final hint = Hint();
      hint.set('attachment-marker', 'present');

      SentrySetup.beforeSendForTesting(
        eventFor(const ServerException(message: 'boom', statusCode: 500)),
        hint,
        optionsWith(customBeforeSend: (event, h) {
          seen = h;
          return event;
        }),
      );

      expect(seen?.get('attachment-marker'), 'present');
    });
  });

  group('what apix hands Sentry', () {
    SentryFlutterOptions configured(SentrySetupOptions options) {
      final sentryOptions = SentryFlutterOptions();
      SentrySetup.configureForTesting(sentryOptions, options);
      return sentryOptions;
    }

    test('captureFailedRequests also reaches the native SDKs', () {
      // sentry_flutter 9 forwarded captureFailedRequests to the native
      // layer; 10 reads a separate captureNativeFailedRequests, off by
      // default. Not setting it silently stopped native failed-request
      // capture for every app on the apix default.
      expect(
        configured(optionsWith()).captureNativeFailedRequests,
        isTrue,
      );
    });

    test('and turning it off turns both off', () {
      final sentryOptions = configured(const SentrySetupOptions(
        dsn: 'https://public@example.test/1',
        environment: 'production',
        captureFailedRequests: false,
      ));

      expect(sentryOptions.captureFailedRequests, isFalse);
      expect(sentryOptions.captureNativeFailedRequests, isFalse,
          reason: 'the option is copied, not forced on');
    });

    test('turning it off in configureOptions leaves the native capture on', () {
      // What the README warns about: the two are separate options there.
      final sentryOptions = configured(SentrySetupOptions(
        dsn: 'https://public@example.test/1',
        environment: 'production',
        configureOptions: (o) => o.captureFailedRequests = false,
      ));

      expect(sentryOptions.captureFailedRequests, isFalse);
      expect(sentryOptions.captureNativeFailedRequests, isTrue);
    });

    test('no transaction filter is installed', () {
      // It would never run in the default stream lifecycle, and in the
      // static one it is the consumer's to set (see configureOptions).
      expect(configured(optionsWith()).beforeSendTransaction, isNull);
    });
  });

  group('SentrySetupOptions — the factories set what they claim', () {
    test('production wires tracing and replay', () {
      final options =
          SentrySetupOptions.production(dsn: 'https://public@example.test/1');

      expect(options.tracesSampleRate, 0.5);
      expect(options.replayOnErrorSampleRate, 1.0);
      expect(options.replaySessionSampleRate, 0.1);
      expect(options.environment, 'production');
    });

    test('development turns all of it off', () {
      final options =
          SentrySetupOptions.development(dsn: 'https://public@example.test/1');

      expect(options.tracesSampleRate, 0.0);
      expect(options.replayOnErrorSampleRate, 0.0);
      expect(options.replaySessionSampleRate, 0.0);
    });

    test('sendDefaultPii is off unless asked for', () {
      expect(
        SentrySetupOptions.production(dsn: 'https://public@example.test/1')
            .sendDefaultPii,
        isFalse,
        reason: 'every app wiring SentrySetup used to ship headers, cookies '
            'and IP addresses without choosing to',
      );
    });
  });
}

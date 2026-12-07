// Thin error-reporting facade so the app captures crashes/exceptions in
// production without coupling every screen to the Sentry SDK directly.
//
// DESIGN
// - In release builds with `--dart-define=SENTRY_DSN=...`, init() wires up
//   the Sentry Flutter SDK: it captures uncaught framework errors, native
//   crashes, and any reportException()/reportError() calls. The DSN stays
//   out of the binary when not defined (dev, CI), so the SDK initialises in
//   a disabled state and there is no network traffic.
// - When the DSN is absent, init() records the disabled state and every
//   reportException()/reportError() is a no-op. This keeps unit tests
//   (which run without a DSN) silent and lets local dev work without a
//   Sentry account.
// - sentry_flutter is a normal pub dependency (see flutter/pubspec.yaml).
//   In tests, the SDK initialises but with no DSN it does nothing; the
//   existing top-level helper tests in schedule_screen_test.dart never
//   call into this file, so there's no network dependency.
//
// To enable in a release build:
//   flutter build apk --release --dart-define=SENTRY_DSN=https://...@sentry.io/123

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

const _kSentryDsn = String.fromEnvironment('SENTRY_DSN', defaultValue: '');

bool _initialized = false;
bool _enabled = false;

/// Initialise crash reporting. Call once from main() before runApp(). Safe
/// to call multiple times — subsequent calls are no-ops. When the DSN is
/// not compiled in, this records the disabled state and returns fast.
Future<void> initErrorReporting() async {
  if (_initialized) return;
  _initialized = true;
  final dsn = _kSentryDsn.trim();
  if (dsn.isEmpty) {
    _enabled = false;
    return;
  }
  await SentryFlutter.init(
    (options) {
      options.dsn = dsn;
      // 10% transaction sampling: enough for perf insight, low cost on the
      // free Sentry tier.
      options.tracesSampleRate = 0.1;
    },
  );
  _enabled = true;
}

/// Capture an exception with optional stack trace. No-op when reporting is
/// disabled (no DSN), so callers can sprinkle these in catch blocks without
/// guarding. The hints map is forwarded as Sentry hint extras when enabled.
Future<void> reportException(
  Object exception, {
  StackTrace? stackTrace,
  Map<String, dynamic>? hints,
}) async {
  if (!_enabled) return;
  try {
    await Sentry.captureException(
      exception,
      stackTrace: stackTrace,
      hint: hints != null ? Hint.withMap(hints) : null,
    );
  } catch (error, reportingStackTrace) {
    debugPrint(
      'Sentry failed to capture exception: $error\n$reportingStackTrace',
    );
  }
}

/// Capture an error message (string, not an exception). Use for "soft"
/// failures where there is no throwable but we still want a breadcrumb in
/// production (e.g. a non-fatal parse skip).
Future<void> reportError(String message, {Map<String, dynamic>? hints}) async {
  if (!_enabled) return;
  try {
    await Sentry.captureMessage(
      message,
      hint: hints != null ? Hint.withMap(hints) : null,
    );
  } catch (error, stackTrace) {
    debugPrint('Sentry failed to capture message: $error\n$stackTrace');
  }
}

/// Hook Flutter's own error sink so framework-level widget build failures
/// are reported too. Call once after initErrorReporting(). Preserves the
/// previous handler (FlutterError.presentError) so the red error screen
/// still shows in debug.
void bindFlutterErrorSink() {
  final original = FlutterError.onError;
  FlutterError.onError = (details) {
    if (original != null) {
      original(details);
    } else {
      FlutterError.presentError(details);
    }
    unawaited(_reportFlutterError(details));
  };
}

Future<void> _reportFlutterError(FlutterErrorDetails details) async {
  try {
    await reportException(details.exception, stackTrace: details.stack);
  } catch (error, stackTrace) {
    debugPrint('Failed to report Flutter error: $error\n$stackTrace');
  }
}

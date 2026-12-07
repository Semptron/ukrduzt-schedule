/// Runtime wiring of the ukrduzt:// deep link to the running app.
///
/// This file imports `app_links` (a platform plugin) and therefore must NOT
/// be initialised from widget initState that also runs under the smoke test
/// — `app_links` reaches the host platform via a MethodChannel which has no
/// handler in `flutter_test` and would throw. Instead the [_MainShell] calls
/// [DeepLinkService.instance.init] from `main()` only; the smoke test never
/// calls `main()`, so the plugin is never poked in tests.
///
/// The pure parser lives in `deep_link.dart` (no plugin dependency) so its
/// unit tests run without a binding. This service only owns the stream
/// subscription and exposes a [ValueNotifier] the shell listens to.
library deep_link_service;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:app_links/app_links.dart';

import 'deep_link.dart';
import 'error_reporter.dart';

/// Owns the app_links subscription and exposes the latest parsed group id
/// via [pendingGroup], a ValueNotifier the schedule screen listens to.
///
/// A singleton so the one subscription survives hot restarts and so any code
/// path can poke a synthetic link (the `--dart-define=INITIAL_GROUP` path)
/// through the same notifier. Initialise once from `main()`; calling init
/// again is a no-op.
class DeepLinkService {
  DeepLinkService._();
  static final DeepLinkService instance = DeepLinkService._();

  /// The group id a deep link most recently asked us to open, or null when no
  /// link has been seen yet. ScheduleScreen listens and switches its group.
  final ValueNotifier<String?> pendingGroup = ValueNotifier<String?>(null);

  StreamSubscription<String?>? _linkSub;
  bool _initialised = false;

  /// Subscribe to app_links (cold-start initial link + warm taps). Safe to
  /// call more than once. Errors from the platform channel (no handler, e.g.
  /// desktop or a stripped test env) are reported without blocking startup.
  Future<void> init() async {
    if (_initialised) return;
    _initialised = true;
    try {
      // Cold-start link: the link that *launched* the app. app_links returns
      // null when the app was opened normally (launcher icon).
      final appLinks = AppLinks();
      final initial = await appLinks.getInitialLinkString();
      _handle(initial);
      // Warm taps: a link tapped while the app was already running.
      _linkSub = appLinks.stringLinkStream.listen(
        _handle,
        onError: (Object error, StackTrace stackTrace) {
          debugPrint('Deep-link stream failed: $error');
          unawaited(
            reportException(
              error,
              stackTrace: stackTrace,
              hints: {'where': 'deepLinkStream'},
            ),
          );
        },
      );
    } catch (error, stackTrace) {
      debugPrint('Deep-link initialization failed: $error');
      await reportException(
        error,
        stackTrace: stackTrace,
        hints: {'where': 'deepLinkInit'},
      );
    }
  }

  void _handle(String? raw) {
    final parsed = raw == null ? null : parseDeepLink(raw);
    if (parsed != null && parsed.target == DeepLinkTarget.group) {
      if (pendingGroup.value == parsed.value) {
        pendingGroup.value = null;
      }
      pendingGroup.value = parsed.value;
    }
  }

  /// Stop the subscription. Mainly for tests that want a clean teardown.
  void dispose() {
    _linkSub?.cancel();
    _linkSub = null;
    _initialised = false;
    pendingGroup.value = null;
  }
}

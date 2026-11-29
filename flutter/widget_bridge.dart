/// Flutter ↔ native bridge for the home-screen "next lesson" widget.
///
/// When the user picks a group in the app, we tell the Android side (via a
/// MethodChannel) so the AppWidgetProvider can fetch that group's widget
/// payload and redraw. The channel is a no-op on platforms without a handler
/// (iOS, desktop, tests): `PlatformException` is swallowed and the app keeps
/// running — the widget simply won't update until the next periodic cycle.
///
/// Kept in its own file so the smoke test (which never calls `main()`) can
/// import the parser without dragging the channel into the test graph.
library widget_bridge;

import 'package:flutter/services.dart';

const MethodChannel _channel = MethodChannel('ua.edu.kart.schedule/widget');

/// Push the selected group (and the API base the widget should poll) to the
/// native widget. Safe to call on every platform; failures are ignored.
///
/// The native side writes these into the AppWidgetProvider's own
/// SharedPreferences (NOT Flutter's) and calls refreshAll so the widget
/// redraws immediately with the new group.
Future<void> publishGroupToWidget(String group, {String? apiBaseUrl}) async {
  try {
    await _channel.invokeMethod('setWidgetGroup', {
      'group': group,
      if (apiBaseUrl != null) 'api_base': apiBaseUrl,
    });
  } on PlatformException {
    // No native handler (iOS/desktop/test). Not fatal — the widget just
    // won't see this update until the next periodic fetch, or the platform
    // simply doesn't have a widget at all.
  } on MissingPluginException {
    // Same situation: channel has no handler.
  }
}

/// Ask the native side to redraw all installed widgets right now. The widget
/// reads its cached payload; pair this with [publishGroupToWidget] after a
/// fresh fetch so the new payload shows without waiting for the next cycle.
Future<void> refreshWidget() async {
  try {
    await _channel.invokeMethod('refreshWidget');
  } on PlatformException {
    // No-op on platforms without the widget.
  } on MissingPluginException {
    // No-op on platforms without the widget.
  }
}

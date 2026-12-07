library deep_link_service;

import 'dart:async';

import 'package:app_links/app_links.dart';

import 'deep_link.dart';

class DeepLinkService {
  DeepLinkService._();
  static final DeepLinkService instance = DeepLinkService._();

  final ValueNotifier<String?> pendingGroup = ValueNotifier<String?>(null);

  StreamSubscription<String?>? _linkSub;
  bool _initialised = false;

  Future<void> init() async {
    if (_initialised) return;
    _initialised = true;
    try {
      final appLinks = AppLinks();
      final initial = await appLinks.getInitialLinkString();
      _handle(initial);
      _linkSub = appLinks.stringLinkStream.listen(_handle);
    } catch (_) {
      // Безпечно ігноруємо помилки плагіна під час старту або в тестах.
    }
  }

  void _handle(String? raw) {
    final parsed = raw == null ? null : parseDeepLink(raw);
    if (parsed != null && parsed.target == DeepLinkTarget.group) {
      pendingGroup.value = parsed.value;
    }
  }

  void dispose() {
    _linkSub?.cancel();
    _linkSub = null;
    _initialised = false;
    pendingGroup.value = null;
  }
}

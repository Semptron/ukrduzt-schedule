import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'api_config.dart' show kApiBaseUrl, kInitialGroup;
import 'deep_link_service.dart';
import 'error_reporter.dart';
import 'home_screen.dart';
import 'manual_upload_screen.dart';
import 'schedule_screen.dart';
import 'teacher_search_screen.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Catch UNCAUGHT async errors that escape `FlutterError.onError` (which only
  // sees framework build/layout errors). In a release build these otherwise
  // kill the process instantly — the "ukrduzt_app keeps stopping" dialog —
  // with no red screen and no trace, because there is no ErrorWidget for them.
  // Returning true keeps the app alive; the error + stack are printed so they
  // show up in `adb logcat -s flutter` (and in CI's debug build) for diagnosis.
  PlatformDispatcher.instance.onError = (error, stack) {
    debugPrint('UNCAUGHT async error: $error\n$stack');
    // Fire-and-forget so a failure to report never re-throws into the zone.
    reportException(error, stackTrace: stack, hints: {'where': 'uncaught'});
    return true;
  };

  try {
    await initErrorReporting();
  } catch (e, st) {
    debugPrint('Error reporting init failed: $e\n$st');
  }

  try {
    bindFlutterErrorSink();
  } catch (e, st) {
    debugPrint('Flutter error sink bind failed: $e\n$st');
  }

  try {
    await DeepLinkService.instance.init();
  } catch (e, st) {
    debugPrint('DeepLinkService init failed: $e\n$st');
  }

  runApp(const UkrduztCorrespondenceApp());
}

class UkrduztCorrespondenceApp extends StatelessWidget {
  const UkrduztCorrespondenceApp({super.key});

  @override
  Widget build(BuildContext context) {
    const goldAccent = Color(0xFFD4AF37);
    const darkBg = Color(0xFF0E121D);
    const darkCard = Color(0xFF171D2D);

    return MaterialApp(
      title: 'УкрДУЗТ \u2022 Заочний розклад',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF1565C0),
          brightness: Brightness.light,
        ),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: darkBg,
        colorScheme: const ColorScheme.dark(
          primary: goldAccent,
          onPrimary: Color(0xFF1A1400),
          primaryContainer: Color(0xFF282318),
          onPrimaryContainer: Color(0xFFF7E7B4),
          secondary: Color(0xFF90CAF9),
          surface: darkBg,
          surfaceContainerHighest: darkCard,
          onSurface: Color(0xFFF1F4F9),
          onSurfaceVariant: Color(0xFFA6B0C3),
          outline: Color(0xFF394256),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: darkBg,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
        ),
        // ThemeData.cardTheme expects CardThemeData since Flutter 3.27
        // (the old CardTheme InheritedWidget is no longer assignable to it).
        cardTheme: const CardThemeData(
          color: darkCard,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(16)),
            side: BorderSide(color: Color(0xFF2B3448), width: 1),
          ),
        ),
        useMaterial3: true,
      ),
      themeMode: ThemeMode.dark,
      home: const _MainShell(apiBaseUrl: kApiBaseUrl),
    );
  }
}

class _MainShell extends StatefulWidget {
  final String apiBaseUrl;

  const _MainShell({required this.apiBaseUrl});

  @override
  State<_MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<_MainShell> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    final pages = [
      HomeScreen(
        apiBaseUrl: widget.apiBaseUrl,
        onOpenSchedule: () => setState(() => _index = 1),
      ),
      ScheduleScreen(
        apiBaseUrl: widget.apiBaseUrl,
        initialGroup: kInitialGroup,
        deepLinkGroup: DeepLinkService.instance.pendingGroup,
      ),
      TeacherSearchScreen(
        apiBaseUrl: widget.apiBaseUrl,
        isActive: _index == 2,
      ),
      ManualUploadScreen(apiBaseUrl: widget.apiBaseUrl),
    ];

    return Scaffold(
      body: IndexedStack(index: _index, children: pages),
      bottomNavigationBar: NavigationBar(
        backgroundColor: const Color(0xFF131826),
        indicatorColor: const Color(0xFF2E2818),
        selectedIndex: _index,
        onDestinationSelected: (idx) => setState(() => _index = idx),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home, color: Color(0xFFD4AF37)),
            label: 'Головна',
          ),
          NavigationDestination(
            icon: Icon(Icons.calendar_today_outlined),
            selectedIcon: Icon(Icons.calendar_today, color: Color(0xFFD4AF37)),
            label: 'Розклад',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_search_outlined),
            selectedIcon: Icon(Icons.person_search, color: Color(0xFFD4AF37)),
            label: 'Викладачі',
          ),
          NavigationDestination(
            icon: Icon(Icons.upload_file_outlined),
            selectedIcon: Icon(Icons.upload_file, color: Color(0xFFD4AF37)),
            label: 'Додати файл',
          ),
        ],
      ),
    );
  }
}

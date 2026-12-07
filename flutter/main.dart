import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'api_config.dart' show kApiBaseUrl, kInitialGroup;
import 'deep_link_service.dart';
import 'error_reporter.dart';
import 'home_screen.dart';
import 'manual_upload_screen.dart';
import 'schedule_screen.dart';
import 'teacher_search_screen.dart';

void main() {
  runZonedGuarded<void>(() {
    WidgetsFlutterBinding.ensureInitialized();
    PlatformDispatcher.instance.onError = (error, stackTrace) {
      _handleUncaughtError(error, stackTrace);
      return true;
    };

    bindFlutterErrorSink();
    runApp(const UkrduztCorrespondenceApp());
    unawaited(_initializeErrorReporting());
    unawaited(_initializeDeepLinks());
  }, _handleUncaughtError);
}

Future<void> _initializeErrorReporting() async {
  try {
    await initErrorReporting();
  } catch (error, stackTrace) {
    _handleUncaughtError(error, stackTrace);
  }
}

Future<void> _initializeDeepLinks() async {
  try {
    await DeepLinkService.instance.init();
  } catch (error, stackTrace) {
    _handleUncaughtError(error, stackTrace);
  }
}

void _handleUncaughtError(Object error, StackTrace stackTrace) {
  debugPrint('Uncaught application error: $error\n$stackTrace');
  unawaited(_reportUncaughtError(error, stackTrace));
}

Future<void> _reportUncaughtError(Object error, StackTrace stackTrace) async {
  try {
    await reportException(error, stackTrace: stackTrace);
  } catch (reportingError, reportingStackTrace) {
    debugPrint(
      'Failed to report application error: $reportingError\n'
      '$reportingStackTrace',
    );
  }
}

class UkrduztCorrespondenceApp extends StatelessWidget {
  const UkrduztCorrespondenceApp({super.key});

  @override
  Widget build(BuildContext context) {
    const goldAccent = Color(0xFFD4AF37);
    const darkBg = Color(0xFF0E121D);
    const darkCard = Color(0xFF171D2D);

    return MaterialApp(
      title: 'УкрДУЗТ Розклад',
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
        cardTheme: CardThemeData(
          color: darkCard,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: Color(0xFF2B3448), width: 1),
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
  final Set<int> _visitedTabs = {0};

  @override
  void initState() {
    super.initState();
    final pendingGroup = DeepLinkService.instance.pendingGroup.value;
    if (pendingGroup != null && pendingGroup.trim().isNotEmpty) {
      _index = 1;
      _visitedTabs.add(1);
    }
    DeepLinkService.instance.pendingGroup.addListener(_handleDeepLink);
  }

  void _handleDeepLink() {
    final group = DeepLinkService.instance.pendingGroup.value?.trim();
    if (!mounted || group == null || group.isEmpty) return;
    setState(() {
      _index = 1;
      _visitedTabs.add(1);
    });
  }

  void _selectTab(int index) {
    setState(() {
      _index = index;
      _visitedTabs.add(index);
    });
  }

  @override
  void dispose() {
    DeepLinkService.instance.pendingGroup.removeListener(_handleDeepLink);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pages = <Widget>[
      if (_visitedTabs.contains(0))
        HomeScreen(
          apiBaseUrl: widget.apiBaseUrl,
          onOpenSchedule: () => _selectTab(1),
        )
      else
        const SizedBox.shrink(),
      if (_visitedTabs.contains(1))
        ScheduleScreen(
          apiBaseUrl: widget.apiBaseUrl,
          initialGroup: kInitialGroup,
          deepLinkGroup: DeepLinkService.instance.pendingGroup,
        )
      else
        const SizedBox.shrink(),
      if (_visitedTabs.contains(2))
        TeacherSearchScreen(
          apiBaseUrl: widget.apiBaseUrl,
          isActive: _index == 2,
        )
      else
        const SizedBox.shrink(),
      if (_visitedTabs.contains(3))
        ManualUploadScreen(apiBaseUrl: widget.apiBaseUrl)
      else
        const SizedBox.shrink(),
    ];

    return Scaffold(
      body: IndexedStack(index: _index, children: pages),
      bottomNavigationBar: NavigationBar(
        backgroundColor: const Color(0xFF131826),
        indicatorColor: const Color(0xFF2E2818),
        selectedIndex: _index,
        onDestinationSelected: _selectTab,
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
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                Icon(Icons.upload_file_outlined),
                Positioned(
                  right: -6,
                  top: -6,
                  child: Icon(
                    Icons.workspace_premium,
                    size: 14,
                    color: Color(0xFFD4AF37),
                  ),
                ),
              ],
            ),
            selectedIcon: Icon(Icons.upload_file, color: Color(0xFFD4AF37)),
            label: 'Додати файл',
          ),
        ],
      ),
    );
  }
}

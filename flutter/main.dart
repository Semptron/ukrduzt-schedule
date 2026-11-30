import 'package:flutter/material.dart';
import 'api_config.dart' show kApiBaseUrl, kInitialGroup;
import 'deep_link_service.dart';
import 'error_reporter.dart';
import 'manual_upload_screen.dart';
import 'schedule_screen.dart';
import 'teacher_search_screen.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Wire up crash reporting before runApp so startup errors are captured.
  // When SENTRY_DSN is not compiled in this is a fast no-op; the SDK never
  // touches the network in dev or tests.
  await initErrorReporting();
  bindFlutterErrorSink();
  // Subscribe to ukrduzt:// deep links (app_links). Cold-start links set
  // pendingGroup before the first frame so the schedule opens on the right
  // group; warm taps update it while the app runs. Safe no-op on desktop and
  // in tests where the platform channel has no handler.
  await DeepLinkService.instance.init();
  runApp(const UkrduztCorrespondenceApp());
}

class UkrduztCorrespondenceApp extends StatelessWidget {
  const UkrduztCorrespondenceApp({super.key});

  @override
  Widget build(BuildContext context) {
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
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF64B5F6),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      themeMode: ThemeMode.system,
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
    // IndexedStack keeps each tab's state alive across switches, so a student
    // picking a group on "Розклад" doesn't lose it when they peek at
    // "Викладачі" and come back.
    final pages = [
      ScheduleScreen(
        apiBaseUrl: widget.apiBaseUrl,
        // Порожній INITIAL_GROUP (дефолт) = онбординг: перший запуск
        // показує вибір групи з пошуком замість чужого розкладу. Збережена
        // група (SharedPreferences) перемагає і далі відкривається сама.
        initialGroup: kInitialGroup,
        deepLinkGroup: DeepLinkService.instance.pendingGroup,
      ),
      TeacherSearchScreen(
        apiBaseUrl: widget.apiBaseUrl,
        isActive: _index == 1,
      ),
      ManualUploadScreen(apiBaseUrl: widget.apiBaseUrl),
    ];

    return Scaffold(
      body: IndexedStack(index: _index, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: (idx) => setState(() => _index = idx),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.calendar_today_outlined),
            selectedIcon: Icon(Icons.calendar_today),
            label: 'Розклад',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_search_outlined),
            selectedIcon: Icon(Icons.person_search),
            label: 'Викладачі',
          ),
          NavigationDestination(
            icon: Icon(Icons.upload_file_outlined),
            selectedIcon: Icon(Icons.upload_file),
            label: 'Додати файл',
          ),
        ],
      ),
    );
  }
}

import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'error_reporter.dart';
import 'reminder_service.dart';
import 'widget_bridge.dart';
import 'api_config.dart'
    show
        kApiBaseUrl,
        kHttpHeaders,
        kMetadataTimeout,
        kScheduleTimeout,
        ScheduleSource,
        sourceQueryValue;

const String kMoodleUrl = 'https://do.kart.edu.ua/';
const String kZoomAppUrl = 'https://zoom.us/join';
const String kMeetingsPrefsKey = 'ukrduzt_zoom_configs_v1';
const String kNotesPrefsKey = 'ukrduzt_lesson_notes_v1';
const String kSelectedGroupPrefsKey = 'ukrduzt_selected_group_v1';
const String kGroupsCachePrefsKey = 'ukrduzt_groups_cache_v2';

/// Persisted schedule source so the user keeps "Розділ 2 — офлайн" after a
/// restart. Stored as the ScheduleSource name (portal/manual/all).
const String kScheduleSourcePrefsKey = 'ukrduzt_schedule_source_v1';

/// Reminder lead minutes: how many minutes before a lesson the local
/// notification fires. 0 = reminders disabled. Stored as a string so it
/// survives a SharedPreferences round-trip on every platform.
const String kReminderLeadMinutesPrefsKey = 'ukrduzt_reminder_lead_min_v1';

/// Persisted last selected date so the app reopens on the day the user was
/// looking at, not always "today". Stored as dd.MM.yyyy.
const String kSelectedDatePrefsKey = 'ukrduzt_selected_date_v1';

/// Cached bell schedule from GET /api/v1/bells ({"lesson":n,"start","end"}).
/// Shown by the "Розклад дзвінків" bottom sheet; kBells below is the offline
/// fallback when the endpoint has never been reachable.
const String kBellsCachePrefsKey = 'ukrduzt_bells_cache_v1';

/// "Today" is the portal's today (Europe/Kyiv), not the device's today.
/// A student abroad on a phone set to local time would otherwise see the
/// wrong day selected on first launch.
DateTime kyivToday() {
  final utcNow = DateTime.now().toUtc();
  // Floor to a whole day so a 23:30 Kyiv moment still counts as "today".
  final kyiv = utcNow.add(const Duration(hours: 2));
  return DateTime(kyiv.year, kyiv.month, kyiv.day);
}

/// Same as kyivToday but keeps the time component — used for the "live"
/// lesson progress indicator, since lesson times (BELLS) are Kyiv time.
DateTime kyivNow() {
  return DateTime.now().toUtc().add(const Duration(hours: 2));
}

String _scheduleCacheKey(String group) => 'ukrduzt_schedule_cache_$group';

/// Пошук у списку груп: фільтр за підрядком без урахування регістру.
/// Порожній (або з одних пробілів) запит повертає список без змін.
/// Pure / top-level — юніт-тести + _GroupPickerSheet.
List<String> filterGroups(List<String> groups, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return groups;
  return groups.where((g) => g.toLowerCase().contains(q)).toList();
}

/// URI підписки на календар: схема webcal на ендпойнт /api/v1/schedule.ics
/// з точною назвою групи. Її розуміють календарі Android та iOS — підписка
/// оновлює пари автоматично після кожної синхронізації сервера з порталом.
/// Повертає null, якщо base не http(s) (наприклад, сміттєва адреса в тесті).
Uri? buildCalendarSubscribeUri(String apiBaseUrl, String group) {
  final base = Uri.tryParse(apiBaseUrl.trim());
  if (base == null || (base.scheme != 'http' && base.scheme != 'https')) {
    return null;
  }
  final basePath = base.path.endsWith('/')
      ? base.path.substring(0, base.path.length - 1)
      : base.path;
  return base.replace(
    scheme: 'webcal',
    path: '$basePath/api/v1/schedule.ics',
    queryParameters: {'group': group},
  );
}

/// Парсить відповідь GET /api/v1/bells
/// ({"bells":[{"lesson":n,"start":"HH:MM","end":"HH:MM"}]}) у список BellSlot,
/// відсортований за номером пари (завжди не більше 8 пар). Порожньо/сміття → []
/// (викличний код тоді падає на вбудовану таблицю kBells).
List<BellSlot> parseBellsJson(dynamic decoded) {
  if (decoded is! Map<String, dynamic>) return [];
  final list = decoded['bells'];
  if (list is! List) return [];
  final out = <BellSlot>[];
  for (final e in list) {
    if (e is! Map) continue;
    final num = e['lesson'] is int
        ? e['lesson'] as int
        : int.tryParse(e['lesson']?.toString() ?? '');
    final start = (e['start'] ?? '').toString().trim();
    final end = (e['end'] ?? '').toString().trim();
    if (num == null || num <= 0 || num > 8 || start.isEmpty || end.isEmpty) {
      continue;
    }
    out.add(BellSlot(number: num, start: start, end: end));
  }
  out.sort((a, b) => a.number.compareTo(b.number));
  return out.take(8).toList();
}

int? _hhmmToMinutes(String hhmm) {
  final parts = hhmm.split(':');
  if (parts.length != 2) return null;
  final h = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) return null;
  return h * 60 + m;
}

/// Індекс слота дзвінків, що триває зараз за київським часом, або null —
/// між парами / до першої / після останньої. [nowKyivWallclock] — момент
/// київського часу (підходить kyivNow(): поля hour/minute — це Київ).
/// Pure — юніт-тести + підсвітка в _BellsSheet.
int? currentBellIndex(List<BellSlot> bells, DateTime nowKyivWallclock) {
  final minutes = nowKyivWallclock.hour * 60 + nowKyivWallclock.minute;
  for (var i = 0; i < bells.length; i++) {
    final s = _hhmmToMinutes(bells[i].start);
    final e = _hhmmToMinutes(bells[i].end);
    if (s == null || e == null) continue;
    if (minutes >= s && minutes < e) return i;
  }
  return null;
}

/// Індекс наступного слота (ще не почався), або null, коли всі пари вже
/// почалися/минули. Pure — як і currentBellIndex.
int? nextBellIndex(List<BellSlot> bells, DateTime nowKyivWallclock) {
  final minutes = nowKyivWallclock.hour * 60 + nowKyivWallclock.minute;
  for (var i = 0; i < bells.length; i++) {
    final s = _hhmmToMinutes(bells[i].start);
    if (s != null && minutes < s) return i;
  }
  return null;
}

/// Мінімальна та максимальна дата серед пар розкладу; null, коли дат немає
/// або всі нечитабельні. Обмежує діапазон showDatePicker осмисленим періодом
/// (типово — семестр/сесія), а не абстрактними ±роками. Pure.
({DateTime first, DateTime last})? lessonDateRange(List<LessonModel> items) {
  DateTime? first;
  DateTime? last;
  for (final item in items) {
    final dt = _tryParseDdMmYyyy(item.date.trim());
    if (dt == null) continue;
    if (first == null || dt.isBefore(first)) first = dt;
    if (last == null || dt.isAfter(last)) last = dt;
  }
  if (first == null || last == null) return null;
  return (first: first, last: last);
}

bool _isValidGroupName(String raw) {
  final s = raw.trim();
  if (s.isEmpty || s.length > 32) return false;

  final lower = s.toLowerCase();
  const forbiddenFragments = [
    'курс',
    'факультет',
    'денна форма',
    'заочна форма',
    'навчальн',
    'розклад',
    'семестр',
    'упп',
    'економічний',
    'загальний потік',
    'потік',
  ];
  for (final frag in forbiddenFragments) {
    if (lower.contains(frag)) return false;
  }

  return RegExp(r'[0-9]').hasMatch(s) || s.contains('-');
}

List<String> _sanitizeGroups(Iterable<dynamic> rawList) {
  final seen = <String>{};
  final cleaned = <String>[];
  for (final item in rawList) {
    final g = item.toString().trim();
    if (_isValidGroupName(g) && seen.add(g)) {
      cleaned.add(g);
    }
  }
  return cleaned;
}

class BellSlot {
  final int number;
  final String start;
  final String end;

  const BellSlot({required this.number, required this.start, required this.end});
}

const List<BellSlot> kBells = [
  BellSlot(number: 1, start: '09:00', end: '10:20'),
  BellSlot(number: 2, start: '10:30', end: '11:50'),
  BellSlot(number: 3, start: '12:00', end: '13:20'),
  BellSlot(number: 4, start: '13:40', end: '15:00'),
  BellSlot(number: 5, start: '15:10', end: '16:30'),
  BellSlot(number: 6, start: '16:40', end: '18:00'),
  BellSlot(number: 7, start: '18:10', end: '19:30'),
  BellSlot(number: 8, start: '19:40', end: '21:00'),
];

class ZoomAccessConfig {
  final String mode;
  final String? url;
  final String? meetingCode;
  final String? password;

  const ZoomAccessConfig({
    required this.mode,
    this.url,
    this.meetingCode,
    this.password,
  });

  bool get hasAnyData {
    if (mode == 'credentials') {
      return (meetingCode ?? '').trim().isNotEmpty ||
          (password ?? '').trim().isNotEmpty;
    }
    return (url ?? '').trim().isNotEmpty;
  }

  Map<String, dynamic> toJson() => {
        'mode': mode,
        'url': url,
        'meeting_code': meetingCode,
        'password': password,
      };

  factory ZoomAccessConfig.fromJson(Map<String, dynamic> json) {
    return ZoomAccessConfig(
      mode: (json['mode'] as String?) ?? 'link',
      url: json['url'] as String?,
      meetingCode: json['meeting_code'] as String?,
      password: json['password'] as String?,
    );
  }
}

class LessonModel {
  final String date;
  final String group;
  final int lessonNumber;
  final String timeStart;
  final String timeEnd;
  final String subject;
  final String? lessonType;
  final String? teacher;
  final String? room;
  final String? serverMeetingUrl;
  final String? serverMeetingCode;
  final String? serverMeetingPassword;

  LessonModel({
    required this.date,
    required this.group,
    required this.lessonNumber,
    required this.timeStart,
    required this.timeEnd,
    required this.subject,
    this.lessonType,
    this.teacher,
    this.room,
    this.serverMeetingUrl,
    this.serverMeetingCode,
    this.serverMeetingPassword,
  });

  factory LessonModel.fromJson(Map<String, dynamic> json) {
    final rawNum = json['lesson_number'];
    final lessonNum = rawNum is int
        ? rawNum
        : int.tryParse(rawNum?.toString() ?? '') ?? 1;
    BellSlot? bell;
    for (final b in kBells) {
      if (b.number == lessonNum) {
        bell = b;
        break;
      }
    }

    return LessonModel(
      date: (json['date'] ?? '').toString().trim(),
      group: (json['group'] ?? '').toString().trim(),
      lessonNumber: lessonNum,
      timeStart: (json['time_start'] as String?) ?? bell?.start ?? '00:00',
      timeEnd: (json['time_end'] as String?) ?? bell?.end ?? '00:00',
      subject: (json['subject'] ?? 'Без назви').toString().trim(),
      lessonType: json['lesson_type'] as String?,
      teacher: json['teacher'] as String?,
      room: json['room'] as String?,
      serverMeetingUrl: json['meeting_url'] as String?,
      serverMeetingCode: json['meeting_code'] as String?,
      serverMeetingPassword: json['meeting_password'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
        'date': date,
        'group': group,
        'lesson_number': lessonNumber,
        'time_start': timeStart,
        'time_end': timeEnd,
        'subject': subject,
        'lesson_type': lessonType,
        'teacher': teacher,
        'room': room,
        'meeting_url': serverMeetingUrl,
        'meeting_code': serverMeetingCode,
        'meeting_password': serverMeetingPassword,
      };
}

String buildMeetingKey({required String subject, String? teacher}) {
  final normSubject = subject.trim().toLowerCase();
  final normTeacher = (teacher ?? '').trim().toLowerCase();
  return '$normSubject|$normTeacher';
}

String? displayTeacher(String? raw) {
  if (raw == null) return null;
  final t = raw.trim();
  if (t.length < 4 || t.length > 60) return null;
  if (RegExp(r'^\d+\.[\wА-Яа-яІіЇїЄєҐґ]+$').hasMatch(t)) return null;
  if (t.toLowerCase().contains('http') || t.toLowerCase().contains('zoom')) {
    return null;
  }
  if (!RegExp(r'[А-Яа-яІіЇїЄєҐґ]').hasMatch(t)) return null;
  if (!RegExp(r'^[А-ЯІЇЄҐ]').hasMatch(t)) return null;
  return t;
}

/// Return the http(s) meeting URL the UI should render as an inline link, or
/// null when the lesson has none. Strips whitespace and rejects anything that
/// isn't a valid http/https URL (so a raw meeting code like "123 456 7890"
/// does not become a broken link). Pure / top-level so the widget test can
/// exercise it without pumping.
String? visibleMeetingUrl(LessonModel lesson) {
  final raw = (lesson.serverMeetingUrl ?? '').trim();
  if (raw.isEmpty) return null;
  final uri = Uri.tryParse(raw);
  if (uri == null) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  return raw;
}

/// Truncate a long URL for display inside a lesson card so a long Zoom join
/// link with query params doesn't push the card to full width. Keeps the
/// scheme + host visible; the cut point leaves an ellipsis. Pure so it is
/// unit-tested directly.
String truncateMeetingUrl(String url, {int maxLen = 48}) {
  if (url.length <= maxLen) return url;
  return '${url.substring(0, maxLen - 1)}…';
}

String buildNoteKey(LessonModel lesson) {
  final normSubject = lesson.subject.trim().toLowerCase();
  final normTeacher = (lesson.teacher ?? '').trim().toLowerCase();
  return '${lesson.date}|$normSubject|$normTeacher|${lesson.lessonNumber}';
}

String _formatDateDdMmYyyy(DateTime dt) {
  final d = dt.day.toString().padLeft(2, '0');
  final m = dt.month.toString().padLeft(2, '0');
  final y = dt.year.toString();
  return '$d.$m.$y';
}

DateTime? _tryParseDdMmYyyy(String raw) {
  final parts = raw.trim().split('.');
  if (parts.length != 3) return null;
  final d = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  final y = int.tryParse(parts[2]);
  if (d == null || m == null || y == null) return null;
  if (m < 1 || m > 12 || d < 1 || d > 31) return null;
  return DateTime(y, m, d);
}

DateTime _dateOnly(DateTime dt) => DateTime(dt.year, dt.month, dt.day);

/// Minutes between two "HH:MM" times on the same "dd.MM.yyyy" day. Returns
/// null if either time is unparseable. Top-level so it is unit-testable
/// without pumping a widget.
int? gapMinutes(String dateDdMmYyyy, String prevEnd, String currStart) {
  final base = _tryParseDdMmYyyy(dateDdMmYyyy);
  if (base == null) return null;
  DateTime? at(String hhmm) {
    final parts = hhmm.split(':');
    if (parts.length != 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null) return null;
    return DateTime(base.year, base.month, base.day, h, m);
  }

  final e = at(prevEnd);
  final s = at(currStart);
  if (e == null || s == null) return null;
  return s.difference(e).inMinutes;
}

/// Format a naive Kyiv-local DateTime as an UTC iCalendar timestamp (Z),
/// subtracting the fixed +2h Kyiv offset (UA has no DST since 2014). Used by
/// the .ics export; top-level for unit tests.
String icsFormatUtc(DateTime kyivWallclock) {
  final utc = kyivWallclock.subtract(const Duration(hours: 2));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}${two(utc.month)}${two(utc.day)}T'
      '${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z';
}

class ScheduleScreen extends StatefulWidget {
  final String apiBaseUrl;
  final String initialGroup;

  /// Optional notifier that drives group selection from a ukrduzt:// deep
  /// link. When the link changes, the screen switches to that group (and
  /// persists it), so tapping a chat link while the app is open re-aims the
  /// schedule. Defaults to the global DeepLinkService notifier from main.dart.
  final ValueNotifier<String?>? deepLinkGroup;

  const ScheduleScreen({
    super.key,
    this.apiBaseUrl = kApiBaseUrl,
    // Порожній initialGroup (дефолт) = група не зашита в збірку: при першому
    // запуску студент сам обирає групу в онбордингу з пошуком. Build-time
    // пін через --dart-define=INITIAL_GROUP=... продовжує працювати.
    this.initialGroup = '',
    this.deepLinkGroup,
  });

  @override
  State<ScheduleScreen> createState() => _ScheduleScreenState();
}

class _ScheduleScreenState extends State<ScheduleScreen>
    with WidgetsBindingObserver {
  late String _selectedGroup;

  /// Чи група вже обрана користувачем (або зашита в збірку). false означає
  /// онбординг: розклад не завантажується, доки студент не обере групу.
  bool _groupChosen = false;
  String? _selectedDate;
  bool _showAllDates = false;
  List<String> _groups = [];
  List<LessonModel> _lessons = [];

  /// Which source the user is browsing: portal (Розділ 1), manual/offline
  /// (Розділ 2 — завантажений куратором файл), or all. Persisted in prefs.
  ScheduleSource _source = ScheduleSource.all;
  Map<String, ZoomAccessConfig> _zoomConfigs = {};
  Map<String, String> _lessonNotes = {};

  /// Reminder lead minutes (0 = off). Loaded from prefs in _initScreen and
  /// applied to all upcoming lessons via _rescheduleReminders().
  int _reminderLeadMin = 0;
  bool _loading = true;
  bool _offlineBanner = false;
  String? _error;
  Timer? _ticker;
  int _scheduleRequestId = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _selectedGroup = widget.initialGroup;
    _initScreen();
    // The ticker only fires while the app is in the foreground (see
    // didChangeAppLifecycleState). When backgrounded, it is cancelled so the
    // device can sleep instead of rebuilding the "live" indicator off-screen.
    _startTicker();
    // React to ukrduzt://group/<id> deep links. Default to the global
    // DeepLinkService notifier; tests can pass their own. A null/empty
    // value is ignored so clearing the notifier doesn't blank the screen.
    widget.deepLinkGroup?.addListener(_onDeepLinkGroupChanged);
  }

  void _onDeepLinkGroupChanged() {
    final notifier = widget.deepLinkGroup;
    if (notifier == null || !mounted) return;
    final group = notifier.value?.trim();
    if (group == null || group.isEmpty) return;
    // Only switch if it's a group we actually know about; if the list isn't
    // loaded yet, _onGroupChanged's isValid check still persists the choice
    // and it gets applied once groups arrive.
    _onGroupChanged(group);
  }

  void _startTicker() {
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!mounted) return;
      if (_showAllDates) return;
      setState(() {});
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _ticker?.cancel();
      _ticker = null;
    } else if (state == AppLifecycleState.resumed) {
      _startTicker();
      // Force a fresh "now" render immediately after returning from
      // background so the "live" badge isn't stale by minutes.
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    widget.deepLinkGroup?.removeListener(_onDeepLinkGroupChanged);
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _initScreen() async {
    final prefs = await SharedPreferences.getInstance();

    final savedGroup = prefs.getString(kSelectedGroupPrefsKey);
    if (savedGroup != null &&
        savedGroup.isNotEmpty &&
        _isValidGroupName(savedGroup)) {
      _selectedGroup = savedGroup.trim();
    }
    // Група вважається обраною, якщо вона збережена користувачем або зашита
    // в збірку через --dart-define=INITIAL_GROUP. Порожній _selectedGroup —
    // це перший запуск: далі, після завантаження списку груп, покажемо
    // онбординг-аркуш із пошуком (див. кінець цього методу).
    _groupChosen = _selectedGroup.trim().isNotEmpty;

    // Restore the schedule source toggle (Розділ 1 портал / Розділ 2 офлайн).
    final savedSource = prefs.getString(kScheduleSourcePrefsKey);
    if (savedSource != null) {
      for (final s in ScheduleSource.values) {
        if (s.name == savedSource) {
          _source = s;
          break;
        }
      }
    }

    // Restore the reminder lead-time setting (0 = off). Invalid / null falls
    // back to off.
    final savedLead = prefs.getString(kReminderLeadMinutesPrefsKey);
    final parsedLead = savedLead == null ? null : int.tryParse(savedLead);
    _reminderLeadMin = (parsedLead == null || parsedLead < 0) ? 0 : parsedLead;

    // Restore the last selected date so the app reopens on the day the user
    // was viewing, not always "today". Validated against the cached dates.
    final savedDate = prefs.getString(kSelectedDatePrefsKey);
    if (savedDate != null && _tryParseDdMmYyyy(savedDate) != null) {
      _selectedDate = savedDate;
    }

    final rawMeetings = prefs.getString(kMeetingsPrefsKey);
    if (rawMeetings != null && rawMeetings.isNotEmpty) {
      final decoded = jsonDecode(rawMeetings) as Map<String, dynamic>;
      _zoomConfigs = decoded.map(
        (k, v) => MapEntry(
          k,
          ZoomAccessConfig.fromJson(v as Map<String, dynamic>),
        ),
      );
    }

    final rawNotes = prefs.getString(kNotesPrefsKey);
    if (rawNotes != null && rawNotes.isNotEmpty) {
      final decoded = jsonDecode(rawNotes) as Map<String, dynamic>;
      _lessonNotes = decoded.map((k, v) => MapEntry(k, v.toString()));
    }

    final rawGroups = prefs.getString(kGroupsCachePrefsKey);
    if (rawGroups != null && rawGroups.isNotEmpty) {
      _groups = _sanitizeGroups(jsonDecode(rawGroups) as List<dynamic>);
    }
    // Поточну групу тримаємо в списку, щоб кнопка вибору не показувала
    // «усічений» перелік без неї. До онбордингу (порожня група) списку
    // нічого не додаємо — він приходить із /api/v1/groups нижче.
    if (_groupChosen &&
        _selectedGroup.isNotEmpty &&
        !_groups.contains(_selectedGroup)) {
      _groups = [_selectedGroup, ..._groups];
    }

    final cachedLessons = _readCachedLessons(prefs, _selectedGroup);
    if (cachedLessons.isNotEmpty && mounted) {
      setState(() {
        _lessons = cachedLessons;
        _selectedDate ??= _pickInitialDate(cachedLessons);
        _loading = false;
      });
    } else if (mounted) {
      setState(() {
        _selectedDate ??= _formatDateDdMmYyyy(kyivToday());
      });
    }

    await _fetchGroups(prefs);
    // Initialize the local-notification service up front so the first
    // _rescheduleReminders() (after fetch) is cheap and doesn't race the
    // user opening the reminder dialog.
    await ReminderService.instance.init();
    // Онбординг: група ще не обрана. Розклад не тягаємо (запит із порожнім
    // group безглуздий) — спершу модальний вибір групи з пошуком; вибір
    // автоматично запускає _onGroupChanged → _fetchSchedule.
    if (!_groupChosen) {
      if (!mounted) return;
      setState(() => _loading = false);
      await _showGroupPickerSheet(mandatory: true);
      return;
    }
    await _fetchSchedule(prefs, showSpinnerIfEmpty: cachedLessons.isEmpty);
  }

  String _pickInitialDate(List<LessonModel> items) {
    final today = _dateOnly(kyivToday());
    final todayStr = _formatDateDdMmYyyy(today);
    final hasTodayLessons = items.any((l) => l.date.trim() == todayStr);
    if (hasTodayLessons) return todayStr;

    final upcomingDates = _sortedDates(items, fromTodayOnly: true)
        .where((d) => items.any((l) => l.date.trim() == d))
        .toList();
    if (upcomingDates.isNotEmpty) return upcomingDates.first;

    final allDates = _sortedDates(items, fromTodayOnly: false);
    if (allDates.isNotEmpty) return allDates.first;
    return todayStr;
  }

  List<String> _sortedDates(
    List<LessonModel> items, {
    bool fromTodayOnly = false,
  }) {
    final seen = <String>{};
    final parsedEntries = <({String raw, DateTime dt})>[];

    for (final item in items) {
      final raw = item.date.trim();
      if (raw.isEmpty || !seen.add(raw)) continue;
      final dt = _tryParseDdMmYyyy(raw);
      if (dt != null) {
        parsedEntries.add((raw: raw, dt: _dateOnly(dt)));
      }
    }

    parsedEntries.sort((a, b) => a.dt.compareTo(b.dt));

    final today = _dateOnly(kyivToday());
    final filtered = fromTodayOnly
        ? parsedEntries.where((e) => !e.dt.isBefore(today)).toList()
        : parsedEntries;

    final result = filtered.map((e) => e.raw).toList();
    final todayStr = _formatDateDdMmYyyy(today);
    if (fromTodayOnly && !result.contains(todayStr)) {
      result.insert(0, todayStr);
    }
    return result;
  }

  List<LessonModel> _readCachedLessons(SharedPreferences prefs, String group) {
    final raw = prefs.getString(_scheduleCacheKey(group));
    if (raw == null || raw.isEmpty) return [];
    final list = jsonDecode(raw) as List<dynamic>;
    return list
        .map((e) => LessonModel.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  ZoomAccessConfig? _getZoomConfig(LessonModel lesson) {
    final key = buildMeetingKey(subject: lesson.subject, teacher: lesson.teacher);
    final localCfg = _zoomConfigs[key];
    if (localCfg != null && localCfg.hasAnyData) {
      return localCfg;
    }

    if ((lesson.serverMeetingUrl ?? '').trim().isNotEmpty) {
      return ZoomAccessConfig(
        mode: 'link',
        url: lesson.serverMeetingUrl!.trim(),
      );
    }
    if ((lesson.serverMeetingCode ?? '').trim().isNotEmpty ||
        (lesson.serverMeetingPassword ?? '').trim().isNotEmpty) {
      return ZoomAccessConfig(
        mode: 'credentials',
        meetingCode: lesson.serverMeetingCode?.trim(),
        password: lesson.serverMeetingPassword?.trim(),
      );
    }

    return null;
  }

  Future<void> _saveZoomConfig(LessonModel lesson, ZoomAccessConfig? cfg) async {
    final key = buildMeetingKey(subject: lesson.subject, teacher: lesson.teacher);
    if (mounted) {
      setState(() {
        if (cfg == null || !cfg.hasAnyData) {
          _zoomConfigs.remove(key);
        } else {
          _zoomConfigs[key] = cfg;
        }
      });
    }

    final prefs = await SharedPreferences.getInstance();
    final encoded = _zoomConfigs.map((k, v) => MapEntry(k, v.toJson()));
    await prefs.setString(kMeetingsPrefsKey, jsonEncode(encoded));
  }

  Future<void> _saveNote(LessonModel lesson, String? note) async {
    final key = buildNoteKey(lesson);
    final cleaned = (note ?? '').trim();

    if (mounted) {
      setState(() {
        if (cleaned.isEmpty) {
          _lessonNotes.remove(key);
        } else {
          _lessonNotes[key] = cleaned;
        }
      });
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kNotesPrefsKey, jsonEncode(_lessonNotes));
  }

  /// Re-schedules all local lesson reminders based on the current [_lessons]
  /// and [_reminderLeadMin]. Called after a fresh fetch, after a source switch,
  /// and after the user changes the lead-time setting. Cancels everything
  /// first so stale lessons from a previous group/source don't linger.
  ///
  /// Only lessons at-or-after "now" get a notification; past lessons are
  /// skipped (the service itself also refuses to schedule in the past, but
  /// skipping here avoids spawning hundreds of no-op tasks).
  Future<void> _rescheduleReminders() async {
    if (_reminderLeadMin <= 0) {
      await ReminderService.instance.cancelAll();
      return;
    }
    await ReminderService.instance.cancelAll();
    final now = kyivNow();
    int id = 1;
    for (final l in _lessons) {
      final start = _parseLessonDateTime(l.date, l.timeStart);
      final end = _parseLessonDateTime(l.date, l.timeEnd);
      if (start == null || end == null) continue;
      final fireAt = start.subtract(Duration(minutes: _reminderLeadMin));
      if (!fireAt.isAfter(now)) continue;
      await ReminderService.instance.scheduleOne(
        id: id,
        lessonStart: start,
        lessonEnd: end,
        subject: l.subject,
        lessonNumber: '${l.lessonNumber} пара',
        room: l.room,
        teacher: displayTeacher(l.teacher),
        leadMinutes: _reminderLeadMin,
      );
      id++;
      // Cap at ~500 notifications: Android allows many but keeping it bounded
      // protects against a runaway all-dates list.
      if (id > 500) break;
    }
  }

  /// Persists the currently selected date so the app reopens on it next time.
  /// No-op when the date is null (e.g. "all days" view, or before first load).
  Future<void> _persistSelectedDate() async {
    if (_selectedDate == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kSelectedDatePrefsKey, _selectedDate!);
  }

  /// Opens the reminder settings dialog. The user picks a lead time from
  /// [off, 5, 10, 15, 30] minutes. Persists to prefs and re-schedules.
  Future<void> _showReminderSettingsDialog() async {
    final chosen = await showDialog<int>(
      context: context,
      builder: (ctx) {
        final options = [0, 5, 10, 15, 30];
        int selected = _reminderLeadMin;
        return StatefulBuilder(
          builder: (ctx, setS) => SimpleDialog(
            title: const Text('Нагадувати про пару'),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                child: Text(
                  'Сповіщення за обрані хвилини до початку кожної пари.',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
              ),
              for (final opt in options)
                RadioListTile<int>(
                  value: opt,
                  groupValue: selected,
                  dense: true,
                  title: Text(opt == 0 ? 'Вимкнено' : 'За $opt хв до пари'),
                  onChanged: (v) {
                    if (v == null) return;
                    setS(() => selected = v);
                  },
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('Скасувати'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, selected),
                      child: const Text('Зберегти'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
    if (chosen == null) return;
    // Request permission the first time the user enables reminders. If they
    // decline, we still persist the setting so toggling it on later (after
    // granting permission via OS settings) just works.
    if (chosen > 0) {
      final granted = await ReminderService.instance.requestPermissions();
      if (!granted && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Дозвіл на сповіщення не надано. Увімкніть його в налаштуваннях системи.',
            ),
          ),
        );
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kReminderLeadMinutesPrefsKey, chosen.toString());
    if (!mounted) return;
    setState(() => _reminderLeadMin = chosen);
    await _rescheduleReminders();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          chosen == 0
              ? 'Нагадування вимкнено'
              : 'Нагадування за $chosen хв до пари',
        ),
      ),
    );
  }

  /// Завантажує список груп для поточного джерела. Повертає актуальний
  /// [_groups] — це використовує кнопка «Оновити список» в аркуші вибору
  /// групи, щоб показати свіжий перелік без закриття аркуша.
  Future<List<String>> _fetchGroups(SharedPreferences prefs) async {
    try {
      final uri = Uri.parse(
        '${widget.apiBaseUrl}/api/v1/groups?source=${sourceQueryValue(_source)}',
      );
      final resp = await http
          .get(uri, headers: kHttpHeaders)
          .timeout(kMetadataTimeout);
      if (resp.statusCode != 200 || !mounted) return _groups;

      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final rawList = (data['groups'] as List<dynamic>? ?? []);
      final list = _sanitizeGroups(rawList);

      if (list.isNotEmpty) {
        // Автопідстановка першої групи — лише коли група вже обрана і зникла
        // зі свіжого списку (наприклад, зникла з порталу). До онбордингу
        // вибір залишається за студентом: списку оновитися достатньо.
        final nextGroup = !_groupChosen
            ? _selectedGroup
            : (list.contains(_selectedGroup) ? _selectedGroup : list.first);
        final groupChanged = nextGroup != _selectedGroup;

        setState(() {
          _groups = list;
          if (groupChanged) {
            _selectedGroup = nextGroup;
            _lessons = [];
            _selectedDate = null;
            _loading = true;
            _error = null;
          }
        });
        await prefs.setString(kGroupsCachePrefsKey, jsonEncode(list));
        if (groupChanged) {
          await prefs.setString(kSelectedGroupPrefsKey, nextGroup);
        }
      }
    } catch (e, st) {
      // Swallow is intentional: groups list is best-effort and falls back to
      // the cache. Log in debug so a misconfigured API URL is visible, and
      // report so a misconfigured prod URL surfaces in Sentry without the
      // user seeing an error.
      debugPrint('_fetchGroups failed: $e');
      await reportException(e, stackTrace: st, hints: {'where': 'fetchGroups'});
    }
    return _groups;
  }

  /// Switch the schedule source (Розділ 1 портал / Розділ 2 офлайн / усі).
  /// Persisted in prefs so it survives a restart, and re-fetches both the
  /// group list and the current group's lessons — the manual source has a
  /// different set of groups/teachers than the portal, so the lists must be
  /// rebuilt or the dropdown would show groups that have no lessons here.
  Future<void> _changeSource(ScheduleSource next) async {
    if (next == _source) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kScheduleSourcePrefsKey, next.name);
    // Old source's lessons are no longer relevant — drop their reminders now
    // so they don't fire after the user has switched away.
    await ReminderService.instance.cancelAll();
    setState(() {
      _source = next;
      _loading = true;
      _error = null;
      _lessons = [];
      _selectedDate = null;
      // Drop the cached group list — it's source-specific.
      _groups = [];
    });
    await _fetchGroups(prefs);
    await _fetchSchedule(prefs, showSpinnerIfEmpty: true);
  }

  Future<void> _fetchSchedule(
    SharedPreferences? prefs, {
    bool showSpinnerIfEmpty = true,
  }) async {
    final reqId = ++_scheduleRequestId;
    final targetGroup = _selectedGroup;
    final sp = prefs ?? await SharedPreferences.getInstance();
    final cached = _readCachedLessons(sp, targetGroup);

    if (showSpinnerIfEmpty && cached.isEmpty && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    const retryDelays = [
      Duration.zero,
      Duration(seconds: 4),
      Duration(seconds: 8),
    ];

    for (var attempt = 0; attempt < retryDelays.length; attempt++) {
      if (retryDelays[attempt] > Duration.zero) {
        await Future.delayed(retryDelays[attempt]);
      }
      if (!mounted || reqId != _scheduleRequestId) return;

      try {
        final uri = Uri.parse(
          '${widget.apiBaseUrl}/api/v1/schedule?group=${Uri.encodeComponent(targetGroup)}'
          '&source=${sourceQueryValue(_source)}',
        );
        final resp = await http
            .get(uri, headers: kHttpHeaders)
            .timeout(kScheduleTimeout);

        if (!mounted || reqId != _scheduleRequestId) return;

        if (resp.statusCode == 503 && attempt < retryDelays.length - 1) {
          continue;
        }

        if (resp.statusCode == 404) {
          if (attempt < retryDelays.length - 1) {
            continue;
          }
          if (cached.isNotEmpty) {
            setState(() {
              _lessons = cached;
              _selectedDate ??= _pickInitialDate(cached);
              _loading = false;
              _offlineBanner = true;
              _error = null;
            });
          } else {
            setState(() {
              _lessons = [];
              _selectedDate = _formatDateDdMmYyyy(kyivToday());
              _loading = false;
              _offlineBanner = false;
              _error =
                  'Для групи "$targetGroup" розклад наразі відсутній на сервері (HTTP 404). Оберіть іншу групу — тапніть по її назві зверху.';
            });
          }
          return;
        }

        if (resp.statusCode != 200) {
          throw Exception('HTTP ${resp.statusCode}');
        }

        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final items = (data['items'] as List<dynamic>? ?? [])
            .map((e) => LessonModel.fromJson(e as Map<String, dynamic>))
            .toList();

        await sp.setString(
          _scheduleCacheKey(targetGroup),
          jsonEncode(items.map((e) => e.toJson()).toList()),
        );

        if (!mounted || reqId != _scheduleRequestId) return;
        final availableDates = _sortedDates(items, fromTodayOnly: false);
        setState(() {
          _lessons = items;
          _selectedDate = (_selectedDate != null &&
                  availableDates.contains(_selectedDate))
              ? _selectedDate
              : _pickInitialDate(items);
          _loading = false;
          _offlineBanner = false;
          _error = items.isEmpty
              ? 'Сервер повернув порожній розклад для групи "$targetGroup".'
              : null;
        });
        await _persistSelectedDate();
        await _rescheduleReminders();
        return;
      } catch (e, st) {
        if (!mounted || reqId != _scheduleRequestId) return;
        if (attempt < retryDelays.length - 1) {
          continue;
        }
        // Last attempt failed — report so a chronic parse/network failure
        // shows up in Sentry. The UI already degrades to cache/offline.
        await reportException(e, stackTrace: st, hints: {
          'where': 'fetchSchedule',
          'group': targetGroup,
          'source': _source.name,
        });
        if (cached.isNotEmpty) {
          setState(() {
            _lessons = cached;
            _selectedDate ??= _pickInitialDate(cached);
            _loading = false;
            _offlineBanner = true;
            _error = null;
          });
        } else {
          setState(() {
            _loading = false;
            _offlineBanner = true;
            _error = 'Немає зв’язку і кешу для групи $targetGroup: $e';
          });
        }
      }
    }
  }

  Future<void> _onGroupChanged(String? newGroup) async {
    if (newGroup == null || newGroup == _selectedGroup) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kSelectedGroupPrefsKey, newGroup);
    // Tell the home-screen widget the active group changed so it re-fetches
    // /api/v1/widget/<group> and redraws. No-op on platforms with no widget.
    await publishGroupToWidget(newGroup, apiBaseUrl: widget.apiBaseUrl);
    await refreshWidget();

    final cached = _readCachedLessons(prefs, newGroup);
    if (!mounted) return;
    setState(() {
      _groupChosen = true;
      _selectedGroup = newGroup;
      _lessons = cached;
      _selectedDate = _pickInitialDate(cached);
      _showAllDates = false;
      _error = null;
      _loading = cached.isEmpty;
    });
    await _persistSelectedDate();

    await _fetchSchedule(prefs, showSpinnerIfEmpty: cached.isEmpty);
  }

  Future<void> _retryFetch() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _error = null;
      _loading = _lessons.isEmpty;
    });
    await _fetchSchedule(prefs, showSpinnerIfEmpty: _lessons.isEmpty);
  }

  Future<void> _handleRefresh() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() => _error = null);
    await _fetchSchedule(prefs, showSpinnerIfEmpty: false);
  }

  /// Модальний вибір групи з пошуком. Два режими: онбординг при першому
  /// запуску (mandatory — аркуш не закривається тапом повз, група має бути
  /// обрана) і звичайний перемикач групи з AppBar. Повернуту групу передаємо
  /// в _onGroupChanged — вона зберігає її, оновлює віджет і тягне розклад.
  Future<void> _showGroupPickerSheet({bool mandatory = false}) async {
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      isDismissible: !mandatory,
      enableDrag: !mandatory,
      builder: (ctx) => _GroupPickerSheet(
        groups: _groups,
        currentGroup: _groupChosen ? _selectedGroup : null,
        mandatory: mandatory,
        onRefresh: () async =>
            _fetchGroups(await SharedPreferences.getInstance()),
      ),
    );
    if (picked == null || picked == _selectedGroup) return;
    await _onGroupChanged(picked);
  }

  /// Вибір довільної дати календарем. Діапазон обмежено датами, які реально
  /// є в завантаженому розкладі групи (семестр/сесія), — поза ним студенту
  /// вибирати нічого. Коли розклад порожній, падаємо на симетричний рік
  /// навколо сьогодні, щоб діалог усе одно відкривався.
  Future<void> _pickDate() async {
    final range = lessonDateRange(_lessons);
    final today = _dateOnly(kyivToday());
    final first = range?.first ?? today.add(const Duration(days: -365));
    final last = range?.last ?? today.add(const Duration(days: 365));
    DateTime initial = _tryParseDdMmYyyy(_selectedDate ?? '') ?? today;
    if (initial.isBefore(first)) initial = first;
    if (initial.isAfter(last)) initial = last;

    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
      helpText: 'Оберіть дату розкладу',
    );
    if (picked == null || !mounted) return;
    setState(() {
      _showAllDates = false;
      _selectedDate = _formatDateDdMmYyyy(picked);
    });
    await _persistSelectedDate();
  }

  /// Підписка на календар: відкриває webcal://…/api/v1/schedule.ics?group=…,
  /// щоб системний календар сам оновлював пари після кожної синхронізації
  /// сервера з порталом. HTTPS-варіант копіюється в буфер обміну як запасний
  /// шлях для прошивок, де webcal-схема не відкриває календар.
  Future<void> _showCalendarSubscribeDialog() async {
    final webcal = buildCalendarSubscribeUri(widget.apiBaseUrl, _selectedGroup);
    if (webcal == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Некоректна адреса сервера: ${widget.apiBaseUrl}'),
        ),
      );
      return;
    }
    final httpsUrl = webcal.replace(scheme: 'https').toString();

    final open = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Підписка на календар'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Додає розклад групи $_selectedGroup у календар телефону й '
              'оновлює його автоматично після кожної зміни на порталі.',
            ),
            const SizedBox(height: 8),
            Text(
              truncateMeetingUrl(httpsUrl),
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: httpsUrl));
              Navigator.pop(ctx, false);
            },
            child: const Text('Скопіювати посилання'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Додати в календар'),
          ),
        ],
      ),
    );

    if (open != true || !mounted) {
      if (open == false && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Посилання скопійовано: $httpsUrl')),
        );
      }
      return;
    }
    try {
      final ok = await launchUrl(webcal, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        await Clipboard.setData(ClipboardData(text: httpsUrl));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Календар не відкрив посилання — воно скопійовано: $httpsUrl',
            ),
          ),
        );
      }
    } catch (e, st) {
      await reportException(
        e,
        stackTrace: st,
        hints: {'where': 'calendarSubscribe'},
      );
      if (!mounted) return;
      await Clipboard.setData(ClipboardData(text: httpsUrl));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Не вдалося відкрити календар — посилання скопійовано: $httpsUrl',
          ),
        ),
      );
    }
  }

  /// Дзвінки: спершу кеш у SharedPreferences, потім GET /api/v1/bells, і
  /// лише при повній невдачі — вбудована таблиця kBells (завжди 8 пар).
  Future<List<BellSlot>> _loadBells() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kBellsCachePrefsKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final parsed = parseBellsJson(jsonDecode(raw));
        if (parsed.isNotEmpty) return parsed.take(8).toList();
      } catch (_) {
        // Пошкоджений кеш — просто перечитаємо з сервера нижче.
      }
    }
    try {
      final uri = Uri.parse('${widget.apiBaseUrl}/api/v1/bells');
      final resp =
          await http.get(uri, headers: kHttpHeaders).timeout(kMetadataTimeout);
      if (resp.statusCode == 200) {
        final parsed = parseBellsJson(jsonDecode(resp.body));
        if (parsed.isNotEmpty) {
          final capped = parsed.take(8).toList();
          await prefs.setString(
            kBellsCachePrefsKey,
            jsonEncode(
              capped
                  .map((b) => {
                        'lesson': b.number,
                        'start': b.start,
                        'end': b.end,
                      })
                  .toList(),
            ),
          );
          return capped;
        }
      }
    } catch (e, st) {
      debugPrint('_loadBells failed: $e');
      await reportException(e, stackTrace: st, hints: {'where': 'loadBells'});
    }
    return kBells.take(8).toList();
  }

  Future<void> _showBellsSheet() async {
    final bells = await _loadBells();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => _BellsSheet(bells: bells, nowKyiv: kyivNow()),
    );
  }

  /// Тіло екрана до вибору групи: замість чужого розкладу (старий хардкод
  /// «101-ЛЛГ-з26») студент бачить підказку й кнопку онбордингу. Тапом
  /// повз модальний аркуш онбордингу повернутися сюди можна завжди.
  Widget _buildGroupOnboardingBody() {
    return RefreshIndicator(
      onRefresh: () async =>
          _fetchGroups(await SharedPreferences.getInstance()),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.group_add, size: 48),
              const SizedBox(height: 12),
              const Text(
                'Оберіть свою групу, щоб побачити розклад',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: () => _showGroupPickerSheet(mandatory: true),
                icon: const Icon(Icons.search),
                label: const Text('Обрати групу'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openExternalUrl(String url) async {
    final normalized = url.startsWith('http://') || url.startsWith('https://')
        ? url
        : 'https://$url';
    final uri = Uri.parse(normalized);
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не вдалося відкрити: $normalized')),
      );
    }
  }

  Future<void> _launchZoom(ZoomAccessConfig cfg) async {
    if (cfg.mode == 'link' && (cfg.url ?? '').trim().isNotEmpty) {
      await _openExternalUrl(cfg.url!.trim());
      return;
    }
    final cleanCode = (cfg.meetingCode ?? '').replaceAll(RegExp(r'\s+'), '');
    if (cleanCode.isNotEmpty) {
      final pwd = (cfg.password ?? '').trim();
      final query = pwd.isNotEmpty ? '?pwd=${Uri.encodeComponent(pwd)}' : '';
      await _openExternalUrl('https://zoom.us/j/$cleanCode$query');
      return;
    }
    await _openExternalUrl(kZoomAppUrl);
  }

  Future<void> _copyText(String label, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('$label скопійовано: $value')),
    );
  }

  /// Inline clickable meeting link shown in the lesson card right under the
  /// subject line. Renders the URL itself (truncated) as a blue underlined
  /// tappable text with an "open in new" icon; a tap opens it in the external
  /// browser / Zoom app via _openExternalUrl (LaunchMode.externalApplication).
  /// Returns null when the lesson has no server-provided meeting URL, so the
  /// caller can omit it cleanly.
  Widget? _buildMeetingLinkWidget(LessonModel lesson) {
    final raw = visibleMeetingUrl(lesson);
    if (raw == null) return null;
    final display = truncateMeetingUrl(raw);
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: InkWell(
        onTap: () => _openExternalUrl(raw),
        borderRadius: BorderRadius.circular(4),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Icon(
                Icons.link,
                size: 13,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 3),
              Flexible(
                child: Text(
                  display,
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.primary,
                    decoration: TextDecoration.underline,
                    decorationColor: Theme.of(context).colorScheme.primary,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 3),
              Icon(
                Icons.open_in_new,
                size: 12,
                color: Theme.of(context).colorScheme.primary,
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatDayForTelegram(String dateStr, List<LessonModel> dayLessons) {
    final buffer = StringBuffer()
      ..writeln('📅 Розклад • $_selectedGroup • $dateStr')
      ..writeln();

    for (final item in dayLessons) {
      final typeSuffix =
          (item.lessonType != null && item.lessonType!.trim().isNotEmpty)
              ? ' (${item.lessonType!.trim()})'
              : '';
      buffer.writeln(
        '${item.lessonNumber} пара (${item.timeStart}–${item.timeEnd}) — ${item.subject}$typeSuffix',
      );

      final details = <String>[
        if (displayTeacher(item.teacher) != null)
          '👨‍🏫 ${displayTeacher(item.teacher)!}',
        if (item.room != null && item.room!.trim().isNotEmpty)
          '📍 ${item.room!.trim()}',
      ];
      if (details.isNotEmpty) {
        buffer.writeln(details.join(' • '));
      }

      final zoomCfg = _getZoomConfig(item);
      if (zoomCfg != null) {
        if (zoomCfg.mode == 'link' && (zoomCfg.url ?? '').trim().isNotEmpty) {
          final rawUrl = zoomCfg.url!.trim();
          final normalizedUrl =
              rawUrl.startsWith('http://') || rawUrl.startsWith('https://')
                  ? rawUrl
                  : 'https://$rawUrl';
          buffer.writeln('🔗 Zoom: $normalizedUrl');
        } else {
          final cleanCode =
              (zoomCfg.meetingCode ?? '').replaceAll(RegExp(r'\s+'), '');
          final pwd = (zoomCfg.password ?? '').trim();
          if (cleanCode.isNotEmpty) {
            final query =
                pwd.isNotEmpty ? '?pwd=${Uri.encodeComponent(pwd)}' : '';
            buffer.writeln('🔗 Zoom: https://zoom.us/j/$cleanCode$query');
          }
          final credParts = <String>[
            if ((zoomCfg.meetingCode ?? '').trim().isNotEmpty)
              'ID: ${zoomCfg.meetingCode!.trim()}',
            if (pwd.isNotEmpty) 'Пароль: $pwd',
          ];
          if (credParts.isNotEmpty) {
            buffer.writeln('🔑 ${credParts.join(' • ')}');
          }
        }
      }

      final note = _lessonNotes[buildNoteKey(item)];
      if (note != null && note.trim().isNotEmpty) {
        buffer.writeln('📝 ${note.trim()}');
      }

      buffer.writeln();
    }

    return buffer.toString().trim();
  }

  Future<void> _shareDaySchedule(
    String dateStr,
    List<LessonModel> dayLessons,
  ) async {
    if (dayLessons.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('На $dateStr пар немає')),
      );
      return;
    }

    final text = _formatDayForTelegram(dateStr, dayLessons);
    try {
      await Share.share(text);
    } catch (e, st) {
      await reportException(e, stackTrace: st, hints: {'where': 'shareTelegram'});
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не вдалося відкрити меню надсилання: $e')),
      );
    }
  }

  /// Builds an RFC 5545 iCalendar (.ics) for a set of lessons and shares it
  /// via the system share sheet. The calendar app on the phone picks it up
  /// and offers "Add to calendar" — one tap per event or the whole day.
  ///
  /// Times are emitted in UTC (the Z suffix), derived from Kyiv wallclock
  /// (UTC+2, no DST in UA since 2014) so they land correctly on a phone in
  /// any timezone. We deliberately do NOT use the device timezone: a student
  /// abroad with a local-Sim clock still wants the event at the Kyiv hour
  /// they actually have the lesson.
  ///
  /// No external icalendar dependency: .ics is plain text with CRLF line
  /// endings, escaped commas/semicolons, and a DTSTAMP. share_plus's
  /// Share.shareXFiles accepts XFile.fromData(bytes, filename) without
  /// writing to disk first.
  String _buildIcs(List<LessonModel> lessons) {
    String esc(String s) => s
        .replaceAll(r'\', r'\\')
        .replaceAll(';', r'\;')
        .replaceAll(',', r'\,')
        .replaceAll('\n', r'\n');
    String fmtUtc(DateTime dt) =>
        '${dt.year.toString().padLeft(4, '0')}${dt.month.toString().padLeft(2, '0')}${dt.day.toString().padLeft(2, '0')}T${dt.hour.toString().padLeft(2, '0')}${dt.minute.toString().padLeft(2, '0')}${dt.second.toString().padLeft(2, '0')}Z';
    final now = DateTime.timestamp().toUtc();
    final stamp = fmtUtc(now);

    final buf = StringBuffer()
      ..writeln('BEGIN:VCALENDAR')
      ..writeln('VERSION:2.0')
      ..writeln('PRODID:-//ukrduzt//schedule//UK')
      ..writeln('CALSCALE:GREGORIAN')
      ..writeln('METHOD:PUBLISH');

    for (final l in lessons) {
      // Build a naive Kyiv-local datetime from the date + hhmm so the
      // top-level icsFormatUtc (which subtracts the +2h offset) gets the
      // right wallclock to convert.
      final base = _tryParseDdMmYyyy(l.date);
      if (base == null) continue;
      DateTime? at(String hhmm) {
        final parts = hhmm.split(':');
        if (parts.length != 2) return null;
        final h = int.tryParse(parts[0]);
        final m = int.tryParse(parts[1]);
        if (h == null || m == null) return null;
        return DateTime(base.year, base.month, base.day, h, m);
      }

      final start = at(l.timeStart);
      final end = at(l.timeEnd);
      if (start == null || end == null) continue;
      final typeSuffix =
          (l.lessonType != null && l.lessonType!.trim().isNotEmpty)
              ? ' (${l.lessonType!.trim()})'
              : '';
      final loc = (l.room ?? '').trim();
      final teacher = displayTeacher(l.teacher) ?? '';
      final descParts = <String>[
        if (teacher.isNotEmpty) 'Викладач: $teacher',
        if (loc.isNotEmpty) 'Аудиторія: $loc',
        'Група: $_selectedGroup',
      ];
      buf
        ..writeln('BEGIN:VEVENT')
        ..writeln(
          'UID:ukrduzt-${l.date}-${l.lessonNumber}-$_selectedGroup@ukrduzt',
        )
        ..writeln('DTSTAMP:$stamp')
        ..writeln('DTSTART:${icsFormatUtc(start)}')
        ..writeln('DTEND:${icsFormatUtc(end)}')
        ..writeln('SUMMARY:${esc(l.subject)}$typeSuffix')
        ..writeln('LOCATION:${esc(loc)}')
        ..writeln('DESCRIPTION:${esc(descParts.join(' / '))}')
        ..writeln('END:VEVENT');
    }

    buf.writeln('END:VCALENDAR');
    // RFC 5545 mandates CRLF. StringBuffer.writeln uses LF, so replace.
    return buf.toString().replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
  }

  Future<void> _exportDayToCalendar(
    String dateStr,
    List<LessonModel> dayLessons,
  ) async {
    if (dayLessons.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('На $dateStr пар немає')),
      );
      return;
    }
    try {
      final ics = _buildIcs(dayLessons);
      final bytes = Uint8List.fromList(utf8.encode(ics));
      final file = XFile.fromData(
        bytes,
        mimeType: 'text/calendar',
        name: 'ukrduzt_$dateStr.ics',
      );
      await Share.shareXFiles([file], text: 'Розклад $_selectedGroup • $dateStr');
    } catch (e, st) {
      await reportException(e, stackTrace: st, hints: {'where': 'exportIcs'});
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не вдалося відкрити меню календаря: $e')),
      );
    }
  }

  Future<void> _showZoomDialog(LessonModel lesson) async {
    final current = _getZoomConfig(lesson);
    final hasManualOverride = _zoomConfigs.containsKey(
      buildMeetingKey(subject: lesson.subject, teacher: lesson.teacher),
    );

    String mode = current?.mode ?? 'link';
    final urlController = TextEditingController(text: current?.url ?? '');
    final codeController = TextEditingController(text: current?.meetingCode ?? '');
    final passController = TextEditingController(text: current?.password ?? '');

    final result = await showDialog<ZoomAccessConfig?>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Налаштування Zoom'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  lesson.subject,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (lesson.teacher != null) ...[
                  const SizedBox(height: 2),
                  Text(lesson.teacher!, style: Theme.of(ctx).textTheme.bodySmall),
                ],
                if (!hasManualOverride && current != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    'Підставлено автоматично з розкладу — можна відредагувати',
                    style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                          color: Theme.of(ctx).colorScheme.primary,
                        ),
                  ),
                ],
                const SizedBox(height: 12),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(
                      value: 'link',
                      label: Text('Посилання'),
                      icon: Icon(Icons.link, size: 18),
                    ),
                    ButtonSegment(
                      value: 'credentials',
                      label: Text('Код і пароль'),
                      icon: Icon(Icons.key, size: 18),
                    ),
                  ],
                  selected: {mode},
                  onSelectionChanged: (sel) {
                    setDialogState(() => mode = sel.first);
                  },
                ),
                const SizedBox(height: 12),
                if (mode == 'link')
                  TextField(
                    controller: urlController,
                    keyboardType: TextInputType.url,
                    decoration: const InputDecoration(
                      labelText: 'Посилання на Zoom',
                      hintText: 'https://zoom.us/j/...',
                      border: OutlineInputBorder(),
                    ),
                  )
                else ...[
                  TextField(
                    controller: codeController,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Код конференції (ID)',
                      hintText: '123 456 7890',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: passController,
                    decoration: const InputDecoration(
                      labelText: 'Пароль конференції',
                      hintText: 'Наприклад: 123456',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                TextButton.icon(
                  onPressed: () => _openExternalUrl(kMoodleUrl),
                  icon: const Icon(Icons.open_in_new, size: 18),
                  label: const Text('Відкрити Moodle (do.kart.edu.ua)'),
                ),
              ],
            ),
          ),
          actions: [
            if (hasManualOverride)
              TextButton(
                onPressed: () => Navigator.pop(
                  ctx,
                  const ZoomAccessConfig(mode: 'link', url: ''),
                ),
                child: const Text('Скинути ручні зміни'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, null),
              child: const Text('Скасувати'),
            ),
            FilledButton(
              onPressed: () {
                Navigator.pop(
                  ctx,
                  ZoomAccessConfig(
                    mode: mode,
                    url: urlController.text.trim(),
                    meetingCode: codeController.text.trim(),
                    password: passController.text.trim(),
                  ),
                );
              },
              child: const Text('Зберегти'),
            ),
          ],
        ),
      ),
    );

    urlController.dispose();
    codeController.dispose();
    passController.dispose();

    if (result != null && mounted) {
      await _saveZoomConfig(lesson, result);
    }
  }

  Future<void> _showNoteDialog(LessonModel lesson) async {
    final existing = _lessonNotes[buildNoteKey(lesson)] ?? '';
    final controller = TextEditingController(text: existing);

    final result = await showDialog<String?>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Нотатка до пари'),
        content: TextField(
          controller: controller,
          maxLines: 3,
          decoration: const InputDecoration(
            hintText: 'Контрольна, завдання в Moodle, курсова...',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, null),
            child: const Text('Скасувати'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('Зберегти'),
          ),
        ],
      ),
    );

    controller.dispose();

    if (result != null && mounted) await _saveNote(lesson, result);
  }

  /// Parses a lesson's wallclock time as a Kyiv-local moment, returned with
  /// an *UTC* tag so it lines up with [kyivNow] (which is also "Kyiv
  /// wallclock tagged UTC").
  DateTime? _parseLessonDateTime(String dateDdMmYyyy, String hhmm) {
    final baseDate = _tryParseDdMmYyyy(dateDdMmYyyy);
    if (baseDate == null) return null;
    final parts = hhmm.split(':');
    return DateTime.utc(
      baseDate.year,
      baseDate.month,
      baseDate.day,
      int.tryParse(parts.isNotEmpty ? parts[0] : '0') ?? 0,
      int.tryParse(parts.length > 1 ? parts[1] : '0') ?? 0,
    );
  }

  double _lessonProgress(LessonModel lesson) {
    final now = kyivNow();
    final start = _parseLessonDateTime(lesson.date, lesson.timeStart);
    final end = _parseLessonDateTime(lesson.date, lesson.timeEnd);
    if (start == null || end == null) return 0;
    final total = end.difference(start).inSeconds;
    if (total <= 0) return 0;
    final elapsed = now.difference(start).inSeconds;
    return (elapsed / total).clamp(0.0, 1.0);
  }

  String _formatDurationHoursMinutes(int totalMinutes) {
    if (totalMinutes < 60) return '$totalMinutes хв';
    final hours = totalMinutes ~/ 60;
    final minutes = totalMinutes % 60;
    if (minutes == 0) return '$hours год';
    return '$hours год $minutes хв';
  }

  String _liveStatusText(LessonModel lesson) {
    final now = kyivNow();
    final start = _parseLessonDateTime(lesson.date, lesson.timeStart);
    final end = _parseLessonDateTime(lesson.date, lesson.timeEnd);
    if (start == null || end == null) {
      return '${lesson.timeStart}\u2013${lesson.timeEnd}';
    }

    if (now.isAfter(start) && now.isBefore(end)) {
      final minsLeft = end.difference(now).inMinutes + 1;
      return 'Йде зараз \u2022 до кінця ${_formatDurationHoursMinutes(minsLeft)}';
    }
    if (now.isBefore(start)) {
      final diff = start.difference(now);
      if (diff.inHours >= 24) {
        final days = diff.inDays;
        return 'Заплановано (${lesson.date}, через $days дн.)';
      }
      final minsToStart = diff.inMinutes + 1;
      return 'Початок через ${_formatDurationHoursMinutes(minsToStart)}';
    }
    return 'Завершено';
  }

  Widget? _buildGapWidget(List<LessonModel> visibleLessons, int index) {
    if (_showAllDates || index == 0) return null;
    final prev = visibleLessons[index - 1];
    final curr = visibleLessons[index];
    if (prev.date.trim() != curr.date.trim()) return null;
    final gap = gapMinutes(curr.date, prev.timeEnd, curr.timeStart);
    if (gap == null || gap < 30) return null;
    final h = gap ~/ 60;
    final m = gap % 60;
    final label = h > 0
        ? '🪟 вікно $h год ${m.toString().padLeft(2, '0')} хв'
        : '🪟 вікно $m хв';
    return Semantics(
      label: 'Вікно між парами: $h год ${m.toString().padLeft(2, '0')} хвилин'
          .replaceAll('0 год ', ''),
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 6, 4, 4),
        child: Row(
          children: [
            const Expanded(child: Divider(height: 1, thickness: 1)),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontStyle: FontStyle.italic,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const Expanded(child: Divider(height: 1, thickness: 1)),
          ],
        ),
      ),
    );
  }

  LessonModel? _findActiveOrNextLesson(List<LessonModel> allLessons) {
    final todayStr = _formatDateDdMmYyyy(kyivToday());
    final todayItems = allLessons.where((l) => l.date.trim() == todayStr).toList()
      ..sort((a, b) => a.lessonNumber.compareTo(b.lessonNumber));
    if (todayItems.isEmpty) return null;

    final now = kyivNow();
    for (final l in todayItems) {
      final start = _parseLessonDateTime(l.date, l.timeStart);
      final end = _parseLessonDateTime(l.date, l.timeEnd);
      if (start != null &&
          end != null &&
          now.isAfter(start) &&
          now.isBefore(end)) {
        return l;
      }
    }
    for (final l in todayItems) {
      final start = _parseLessonDateTime(l.date, l.timeStart);
      if (start != null && now.isBefore(start)) return l;
    }
    return null;
  }

  List<LessonModel> _buildVisibleLessons(String activeDate) {
    if (_showAllDates) {
      final copy = [..._lessons];
      copy.sort((a, b) {
        final dtA = _tryParseDdMmYyyy(a.date) ?? DateTime(1970);
        final dtB = _tryParseDdMmYyyy(b.date) ?? DateTime(1970);
        final cmp = dtA.compareTo(dtB);
        if (cmp != 0) return cmp;
        return a.lessonNumber.compareTo(b.lessonNumber);
      });
      return copy;
    }

    final dayItems =
        _lessons.where((l) => l.date.trim() == activeDate.trim()).toList()
          ..sort((a, b) => a.lessonNumber.compareTo(b.lessonNumber));
    return dayItems;
  }

  @override
  Widget build(BuildContext context) {
    final dates = _sortedDates(_lessons, fromTodayOnly: true);
    final todayStr = _formatDateDdMmYyyy(kyivToday());
    final activeDate = _selectedDate ?? todayStr;
    final visibleLessons = _buildVisibleLessons(activeDate);
    final featuredLesson = _findActiveOrNextLesson(_lessons);
    final selectedDayLessons = _lessons
        .where((l) => l.date.trim() == activeDate.trim())
        .toList()
      ..sort((a, b) => a.lessonNumber.compareTo(b.lessonNumber));

    return SafeArea(
      top: false,
      bottom: false,
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: 48,
          title: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: _showGroupPickerSheet,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      _groupChosen ? _selectedGroup : 'Оберіть групу',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w600,
                        color: _groupChosen
                            ? null
                            : Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    Icons.keyboard_arrow_down,
                    size: 20,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          actions: [
            IconButton(
              tooltip: _reminderLeadMin == 0
                  ? 'Увімкнути нагадування'
                  : 'Нагадування: $_reminderLeadMin хв',
              onPressed: _showReminderSettingsDialog,
              icon: Icon(
                _reminderLeadMin == 0
                    ? Icons.notifications_outlined
                    : Icons.notifications_active_outlined,
              ),
            ),
            IconButton(
              tooltip: 'Відкрити Moodle',
              onPressed: () => _openExternalUrl(kMoodleUrl),
              icon: const Icon(Icons.school_outlined),
            ),
            if (_groupChosen) ...[
              IconButton(
                tooltip: 'Оновити розклад',
                onPressed: () => _fetchSchedule(null),
                icon: const Icon(Icons.refresh),
              ),
              PopupMenuButton<String>(
                tooltip: 'Ще',
                onSelected: (v) {
                  if (v == 'bells') _showBellsSheet();
                  if (v == 'calendar') _showCalendarSubscribeDialog();
                },
                itemBuilder: (ctx) => const [
                  PopupMenuItem(
                    value: 'bells',
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.access_time, size: 20),
                        SizedBox(width: 12),
                        Text('Розклад дзвінків'),
                      ],
                    ),
                  ),
                  PopupMenuItem(
                    value: 'calendar',
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.event_repeat, size: 20),
                        SizedBox(width: 12),
                        Text('Підписка на календар'),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
        body: !_groupChosen
            ? _buildGroupOnboardingBody()
            : Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
                    child: SegmentedButton<ScheduleSource>(
                      style: SegmentedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 0,
                        ),
                        textStyle: const TextStyle(fontSize: 12.5),
                      ),
                      segments: const [
                        ButtonSegment(
                          value: ScheduleSource.portal,
                          label: Text('Розділ 1'),
                          icon: Icon(Icons.public, size: 16),
                        ),
                        ButtonSegment(
                          value: ScheduleSource.manual,
                          label: Text('Розділ 2'),
                          icon: Icon(Icons.offline_share_outlined, size: 16),
                        ),
                        ButtonSegment(
                          value: ScheduleSource.all,
                          label: Text('Усі'),
                          icon: Icon(Icons.layers_outlined, size: 16),
                        ),
                      ],
                      selected: {_source},
                      onSelectionChanged: (sel) {
                        if (sel.isNotEmpty) _changeSource(sel.first);
                      },
                      showSelectedIcon: false,
                    ),
                  ),
                  if (_source == ScheduleSource.manual)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          'Офлайн: лише завантажені куратором файли. Групи та '
                          'викладачі беруться з них, а не з порталу.',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                    ),
                  if (_offlineBanner)
                    Container(
                      width: double.infinity,
                      color: Theme.of(context).colorScheme.secondaryContainer,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      child: const Text(
                        'Офлайн-режим: показано збережений розклад',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  if (featuredLesson != null)
                    Card(
                      margin: const EdgeInsets.fromLTRB(10, 8, 10, 4),
                      color: Theme.of(context).colorScheme.primaryContainer,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _liveStatusText(featuredLesson).toUpperCase(),
                              style: const TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '${featuredLesson.lessonNumber} пара (${featuredLesson.timeStart}\u2013${featuredLesson.timeEnd}) \u2022 ${featuredLesson.subject}',
                              style: const TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            LinearProgressIndicator(
                              value: _lessonProgress(featuredLesson),
                            ),
                            if (_buildMeetingLinkWidget(featuredLesson)
                                case final Widget linkWidget)
                              linkWidget,
                            if (_getZoomConfig(featuredLesson) != null) ...[
                              const SizedBox(height: 6),
                              FilledButton.icon(
                                onPressed: () =>
                                    _launchZoom(_getZoomConfig(featuredLesson)!),
                                icon: const Icon(Icons.videocam, size: 16),
                                label: const Text('Zoom'),
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 0,
                                  ),
                                  textStyle: const TextStyle(fontSize: 13),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 6, 10, 0),
                    child: Row(
                      children: [
                        ActionChip(
                          label: const Text('Сьогодні'),
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 0,
                          ),
                          labelStyle: const TextStyle(fontSize: 12),
                          onPressed: () {
                            setState(() {
                              _showAllDates = false;
                              _selectedDate = todayStr;
                            });
                            _persistSelectedDate();
                          },
                        ),
                        const SizedBox(width: 6),
                        FilterChip(
                          label: const Text('Усі дні'),
                          selected: _showAllDates,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 0,
                          ),
                          labelStyle: const TextStyle(fontSize: 12),
                          onSelected: (val) =>
                              setState(() => _showAllDates = val),
                        ),
                        const SizedBox(width: 4),
                        IconButton(
                          tooltip: 'Обрати дату',
                          visualDensity: VisualDensity.compact,
                          constraints: const BoxConstraints(
                            minWidth: 34,
                            minHeight: 34,
                          ),
                          padding: EdgeInsets.zero,
                          onPressed: _pickDate,
                          icon: const Icon(Icons.calendar_month, size: 20),
                        ),
                      ],
                    ),
                  ),
                  if (!_showAllDates && selectedDayLessons.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
                      child: Row(
                        children: [
                          ActionChip(
                            avatar: const Icon(
                              Icons.calendar_month_outlined,
                              size: 15,
                            ),
                            label: const Text('У календар'),
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 0,
                            ),
                            labelStyle: const TextStyle(fontSize: 12),
                            onPressed: () => _exportDayToCalendar(
                              activeDate,
                              selectedDayLessons,
                            ),
                          ),
                          const SizedBox(width: 6),
                          ActionChip(
                            avatar: const Icon(
                              Icons.send_outlined,
                              size: 15,
                            ),
                            label: const Text('Telegram'),
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 0,
                            ),
                            labelStyle: const TextStyle(fontSize: 12),
                            onPressed: () => _shareDaySchedule(
                              activeDate,
                              selectedDayLessons,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (!_showAllDates && dates.isNotEmpty)
                    SizedBox(
                      height: 40,
                      child: ListView.separated(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        scrollDirection: Axis.horizontal,
                        itemCount: dates.length,
                        separatorBuilder: (_, __) => const SizedBox(width: 6),
                        itemBuilder: (context, idx) {
                          final d = dates[idx];
                          final selected = d == activeDate;
                          return ChoiceChip(
                            label: Text(d == todayStr ? '$d (сьогодні)' : d),
                            selected: selected,
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 0,
                            ),
                            labelStyle: const TextStyle(fontSize: 12.5),
                            onSelected: (_) {
                              setState(() {
                                _showAllDates = false;
                                _selectedDate = d;
                              });
                              _persistSelectedDate();
                            },
                          );
                        },
                      ),
                    ),
                  Expanded(
                    child: RefreshIndicator(
                      onRefresh: _handleRefresh,
                      child: _loading
                          ? const Center(child: CircularProgressIndicator())
                          : _error != null
                              ? Center(
                                  child: Padding(
                                    padding: const EdgeInsets.all(16),
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const Icon(
                                          Icons.cloud_off,
                                          size: 48,
                                          color: Colors.grey,
                                        ),
                                        const SizedBox(height: 12),
                                        Text(
                                          _error!,
                                          textAlign: TextAlign.center,
                                        ),
                                        const SizedBox(height: 16),
                                        FilledButton.icon(
                                          onPressed: _retryFetch,
                                          icon: const Icon(Icons.refresh),
                                          label: const Text('Спробувати знову'),
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              : visibleLessons.isEmpty
                                  ? Center(
                                      child: Padding(
                                        padding: const EdgeInsets.all(24),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const Icon(
                                              Icons.event_available,
                                              size: 48,
                                            ),
                                            const SizedBox(height: 12),
                                            Text(
                                              'Цього дня ($activeDate) ви вільні',
                                              style: const TextStyle(
                                                fontSize: 16,
                                                fontWeight: FontWeight.w600,
                                              ),
                                              textAlign: TextAlign.center,
                                            ),
                                            const SizedBox(height: 12),
                                            OutlinedButton(
                                              onPressed: () => setState(
                                                () => _showAllDates = true,
                                              ),
                                              child: const Text(
                                                'Показати всі дні',
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    )
                                  : ListView.builder(
                                      padding: const EdgeInsets.fromLTRB(
                                        10,
                                        4,
                                        10,
                                        12,
                                      ),
                                      itemCount: visibleLessons.length,
                                      itemBuilder: (context, index) {
                                        final item = visibleLessons[index];
                                        final zoomCfg = _getZoomConfig(item);
                                        final note =
                                            _lessonNotes[buildNoteKey(item)];
                                        final metaParts = <String>[
                                          '${item.lessonNumber} пара (${item.timeStart}–${item.timeEnd})',
                                          if (item.lessonType != null &&
                                              item.lessonType!
                                                  .trim()
                                                  .isNotEmpty)
                                            item.lessonType!.trim(),
                                          if (item.room != null &&
                                              item.room!.trim().isNotEmpty)
                                            item.room!.trim(),
                                          if (displayTeacher(item.teacher) !=
                                              null)
                                            displayTeacher(item.teacher)!,
                                        ];

                                        final gapWidget = _buildGapWidget(
                                          visibleLessons,
                                          index,
                                        );

                                        return Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            if (gapWidget != null) gapWidget,
                                            Card(
                                              margin: const EdgeInsets.only(
                                                bottom: 6,
                                              ),
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.fromLTRB(
                                                  10,
                                                  8,
                                                  10,
                                                  8,
                                                ),
                                                child: Column(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      item.subject,
                                                      style: const TextStyle(
                                                        fontSize: 15,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                      ),
                                                    ),
                                                    const SizedBox(height: 3),
                                                    Text(
                                                      '${item.date} \u2022 ${metaParts.join(' \u2022 ')}',
                                                      style: const TextStyle(
                                                        fontSize: 12.5,
                                                      ),
                                                    ),
                                                    if (_buildMeetingLinkWidget(
                                                          item,
                                                        )
                                                        case final Widget
                                                            linkWidget)
                                                      linkWidget,
                                                    const SizedBox(height: 2),
                                                    Text(
                                                      _liveStatusText(item),
                                                      style: const TextStyle(
                                                        fontSize: 12,
                                                      ),
                                                    ),
                                                    if (zoomCfg != null &&
                                                        zoomCfg.mode ==
                                                            'credentials') ...[
                                                      const SizedBox(height: 6),
                                                      Wrap(
                                                        spacing: 6,
                                                        runSpacing: 4,
                                                        children: [
                                                          if ((zoomCfg
                                                                      .meetingCode ??
                                                                  '')
                                                              .isNotEmpty)
                                                            ActionChip(
                                                              visualDensity:
                                                                  VisualDensity
                                                                      .compact,
                                                              avatar: const Icon(
                                                                Icons.copy,
                                                                size: 14,
                                                              ),
                                                              label: Text(
                                                                'Код: ${zoomCfg.meetingCode}',
                                                              ),
                                                              onPressed: () =>
                                                                  _copyText(
                                                                'Код конференції',
                                                                zoomCfg
                                                                    .meetingCode!,
                                                              ),
                                                            ),
                                                          if ((zoomCfg
                                                                      .password ??
                                                                  '')
                                                              .isNotEmpty)
                                                            ActionChip(
                                                              visualDensity:
                                                                  VisualDensity
                                                                      .compact,
                                                              avatar: const Icon(
                                                                Icons.copy,
                                                                size: 14,
                                                              ),
                                                              label: Text(
                                                                'Пароль: ${zoomCfg.password}',
                                                              ),
                                                              onPressed: () =>
                                                                  _copyText(
                                                                'Пароль конференції',
                                                                zoomCfg.password!,
                                                              ),
                                                            ),
                                                        ],
                                                      ),
                                                    ],
                                                    if (note != null &&
                                                        note.isNotEmpty) ...[
                                                      const SizedBox(height: 4),
                                                      Container(
                                                        width: double.infinity,
                                                        padding:
                                                            const EdgeInsets
                                                                .symmetric(
                                                          horizontal: 8,
                                                          vertical: 6,
                                                        ),
                                                        decoration:
                                                            BoxDecoration(
                                                          color: Theme.of(
                                                                  context)
                                                              .colorScheme
                                                              .surfaceContainerHighest,
                                                          borderRadius:
                                                              BorderRadius
                                                                  .circular(6),
                                                        ),
                                                        child: Text(
                                                          'Нотатка: $note',
                                                          style:
                                                              const TextStyle(
                                                            fontSize: 12.5,
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                    const SizedBox(height: 8),
                                                    Wrap(
                                                      spacing: 6,
                                                      runSpacing: 6,
                                                      children: [
                                                        if (zoomCfg != null)
                                                          FilledButton.icon(
                                                            onPressed: () =>
                                                                _launchZoom(
                                                              zoomCfg,
                                                            ),
                                                            icon: const Icon(
                                                              Icons.videocam,
                                                              size: 16,
                                                            ),
                                                            label: const Text(
                                                              'Zoom',
                                                            ),
                                                            style:
                                                                FilledButton
                                                                    .styleFrom(
                                                              visualDensity:
                                                                  VisualDensity
                                                                      .compact,
                                                              padding:
                                                                  const EdgeInsets
                                                                      .symmetric(
                                                                horizontal: 10,
                                                                vertical: 0,
                                                              ),
                                                              textStyle:
                                                                  const TextStyle(
                                                                fontSize: 13,
                                                              ),
                                                            ),
                                                          ),
                                                        OutlinedButton.icon(
                                                          onPressed: () =>
                                                              _showZoomDialog(
                                                            item,
                                                          ),
                                                          icon: Icon(
                                                            zoomCfg == null
                                                                ? Icons.add_link
                                                                : Icons.edit,
                                                            size: 16,
                                                          ),
                                                          label: Text(
                                                            zoomCfg == null
                                                                ? 'Додати Zoom'
                                                                : 'Змінити Zoom',
                                                          ),
                                                          style: OutlinedButton
                                                              .styleFrom(
                                                            visualDensity:
                                                                VisualDensity
                                                                    .compact,
                                                            padding:
                                                                const EdgeInsets
                                                                    .symmetric(
                                                              horizontal: 10,
                                                              vertical: 0,
                                                            ),
                                                            textStyle:
                                                                const TextStyle(
                                                              fontSize: 13,
                                                            ),
                                                          ),
                                                        ),
                                                        OutlinedButton.icon(
                                                          onPressed: () =>
                                                              _showNoteDialog(
                                                            item,
                                                          ),
                                                          icon: const Icon(
                                                            Icons
                                                                .note_add_outlined,
                                                            size: 16,
                                                          ),
                                                          label: Text(
                                                            note == null ||
                                                                    note.isEmpty
                                                                ? 'Нотатка'
                                                                : 'Змінити',
                                                          ),
                                                          style: OutlinedButton
                                                              .styleFrom(
                                                            visualDensity:
                                                                VisualDensity
                                                                    .compact,
                                                            padding:
                                                                const EdgeInsets
                                                                    .symmetric(
                                                              horizontal: 10,
                                                              vertical: 0,
                                                            ),
                                                            textStyle:
                                                                const TextStyle(
                                                              fontSize: 13,
                                                            ),
                                                          ),
                                                        ),
                                                        if (zoomCfg == null)
                                                          TextButton.icon(
                                                            onPressed: () =>
                                                                _openExternalUrl(
                                                              kMoodleUrl,
                                                            ),
                                                            icon: const Icon(
                                                              Icons.open_in_new,
                                                              size: 16,
                                                            ),
                                                            label: const Text(
                                                              'Moodle',
                                                            ),
                                                            style:
                                                                TextButton
                                                                    .styleFrom(
                                                              visualDensity:
                                                                  VisualDensity
                                                                      .compact,
                                                              padding:
                                                                  const EdgeInsets
                                                                      .symmetric(
                                                                horizontal: 8,
                                                                vertical: 0,
                                                              ),
                                                              textStyle:
                                                                  const TextStyle(
                                                                fontSize: 13,
                                                              ),
                                                            ),
                                                          ),
                                                      ],
                                                    ),
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ],
                                        );
                                      },
                                    ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

/// Модальний аркуш вибору групи з пошуком: TextField фільтрує список на
/// льоту (filterGroups, без мережі), тап по групі повертає її через
/// Navigator.pop. «Оновити список» перечитує /api/v1/groups без закриття
/// аркуша. Mandatory-режим (онбординг) сам аркуш не закриває — це керує
/// showModalBottomSheet у _showGroupPickerSheet (isDismissible/enableDrag).
class _GroupPickerSheet extends StatefulWidget {
  final List<String> groups;
  final String? currentGroup;
  final bool mandatory;
  final Future<List<String>> Function() onRefresh;

  const _GroupPickerSheet({
    required this.groups,
    required this.onRefresh,
    this.currentGroup,
    this.mandatory = false,
  });

  @override
  State<_GroupPickerSheet> createState() => _GroupPickerSheetState();
}

class _GroupPickerSheetState extends State<_GroupPickerSheet> {
  String _query = '';
  bool _refreshing = false;

  /// Локальна копія списку: setState екрана не перебудовує аркуш (це окремий
  /// маршрут), тому «Оновити список» підмінює список тут, локально.
  late List<String> _groups = widget.groups;

  @override
  Widget build(BuildContext context) {
    final visible = filterGroups(_groups, _query);
    return SafeArea(
      child: Padding(
        // Клавіатура не перекриває поле пошуку: аркуш піднімається на її
        // висоту (isScrollControlled: true у викликача).
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.75,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(
                  widget.mandatory ? 'Оберіть свою групу' : 'Вибір групи',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  autofocus: true,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    hintText: 'Пошук: 101, ЛЛГ, ет-з26…',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ),
              if (visible.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    children: [
                      const Icon(Icons.search_off, size: 40, color: Colors.grey),
                      const SizedBox(height: 8),
                      Text(
                        _groups.isEmpty
                            ? 'Список груп ще не завантажено — перевірте інтернет'
                            : 'Нічого не знайдено за «$_query»',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: _refreshing ? null : _refresh,
                        icon: _refreshing
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh, size: 18),
                        label: const Text('Оновити список'),
                      ),
                    ],
                  ),
                )
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: visible.length,
                    itemBuilder: (context, i) {
                      final g = visible[i];
                      final selected = g == widget.currentGroup;
                      return ListTile(
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        leading: Icon(
                          selected ? Icons.check_circle : Icons.circle_outlined,
                          size: 20,
                          color: selected
                              ? Theme.of(context).colorScheme.primary
                              : null,
                        ),
                        title: Text(g),
                        onTap: () => Navigator.pop(context, g),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _refresh() async {
    setState(() => _refreshing = true);
    try {
      final fresh = await widget.onRefresh();
      if (mounted) setState(() => _groups = fresh);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }
}

/// Розклад дзвінків з підсвіткою: слот, що триває, виділяється кольором і
/// міткою «зараз», найближчий — міткою «наступна». [nowKyiv] — київський
/// момент (kyivNow(): поля hour/minute — це Київ навіть з іншим поясом).
class _BellsSheet extends StatelessWidget {
  final List<BellSlot> bells;
  final DateTime nowKyiv;

  const _BellsSheet({required this.bells, required this.nowKyiv});

  @override
  Widget build(BuildContext context) {
    final currentIdx = currentBellIndex(bells, nowKyiv);
    final nextIdx = nextBellIndex(bells, nowKyiv);
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.7,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(
                'Розклад дзвінків',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                children: [
                  for (var i = 0; i < bells.length; i++)
                    ListTile(
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      leading: Text(
                        '${bells[i].number}',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                      title: Text('${bells[i].start} – ${bells[i].end}'),
                      tileColor: i == currentIdx
                          ? Theme.of(context).colorScheme.primaryContainer
                          : null,
                      trailing: i == currentIdx
                          ? const Text(
                              'зараз',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            )
                          : (i == nextIdx
                              ? Text(
                                  'наступна',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant,
                                  ),
                                )
                              : null),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

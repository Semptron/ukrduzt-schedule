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
int? _gapMinutes(String dateDdMmYyyy, String prevEnd, String currStart) {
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
String _icsFormatUtc(DateTime kyivWallclock) {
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
    this.initialGroup = '101-ЛЛГ-з26',
    this.deepLinkGroup,
  });

  @override
  State<ScheduleScreen> createState() => _ScheduleScreenState();
}

class _ScheduleScreenState extends State<ScheduleScreen>
    with WidgetsBindingObserver {
  late String _selectedGroup;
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
    if (!_groups.contains(_selectedGroup)) {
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

  Future<void> _fetchGroups(SharedPreferences prefs) async {
    try {
      final uri = Uri.parse(
        '${widget.apiBaseUrl}/api/v1/groups?source=${sourceQueryValue(_source)}',
      );
      final resp =
          await http.get(uri, headers: kHttpHeaders).timeout(kMetadataTimeout);
      if (resp.statusCode != 200 || !mounted) return;

      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final rawList = (data['groups'] as List<dynamic>? ?? []);
      final list = _sanitizeGroups(rawList);

      if (list.isNotEmpty) {
        final nextGroup =
            list.contains(_selectedGroup) ? _selectedGroup : list.first;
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
        final resp =
            await http.get(uri, headers: kHttpHeaders).timeout(kScheduleTimeout);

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
                  'Для групи "$targetGroup" розклад наразі відсутній на сервері (HTTP 404). Оберіть іншу групу у верхньому списку.';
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
          _selectedDate =
              (_selectedDate != null && availableDates.contains(_selectedDate))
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
      String dateStr, List<LessonModel> dayLessons) async {
    if (dayLessons.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('На $dateStr пар немає')),
      );
      return;
    }

    final text = _formatDayForTelegram(

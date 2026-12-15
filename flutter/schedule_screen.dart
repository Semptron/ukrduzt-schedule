import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'error_reporter.dart';
import 'lesson_ui_helpers.dart';
import 'reminder_service.dart';
import 'widget_bridge.dart';
import 'kyiv_time.dart';
import 'api_config.dart'
    show
        kApiBaseUrl,
        kHttpHeaders,
        kMetadataTimeout,
        kScheduleTimeout,
        kLocalImportedGroupsPrefsKey,
        kLocalPdfScheduleCachePrefix,
        ScheduleSource,
        sourceQueryValue;

const String kMoodleUrl = 'https://do.kart.edu.ua/';
const String kZoomAppUrl = 'https://zoom.us/join';
const String kMeetingsPrefsKey = 'ukrduzt_zoom_configs_v1';
const String kNotesPrefsKey = 'ukrduzt_lesson_notes_v1';
const String kHomeworkPrefsKey = 'ukrduzt_lesson_homework_v1';
const String kMaterialsPrefsKey = 'ukrduzt_subject_materials_v1';
const String kSelectedGroupPrefsKey = 'ukrduzt_selected_group_v1';
const String kGroupsCachePrefsKey = 'ukrduzt_groups_cache_v2';
const String kScheduleSourcePrefsKey = 'ukrduzt_schedule_source_v1';
const String kReminderLeadMinutesPrefsKey = 'ukrduzt_reminder_lead_min_v1';
const String kSelectedDatePrefsKey = 'ukrduzt_selected_date_v1';
const String kBellsCachePrefsKey = 'ukrduzt_bells_cache_v1';

const Color _kGoldLight = Color(0xFFE6C875);
const Color _kGoldDark = Color(0xFFB5892E);
const Color _kGoldText = Color(0xFFF3D98B);
const Color _kCardBg = Color(0xFF171D2D);
const Color _kChipBg = Color(0xFF1C2336);
const Color _kBorderColor = Color(0xFF2F3952);

DateTime kyivToday() {
  final utcNow = DateTime.now().toUtc();
  final kyiv = utcNow.add(Duration(minutes: kyivOffsetMinutes(utcNow)));
  return DateTime(kyiv.year, kyiv.month, kyiv.day);
}

DateTime kyivNow() {
  final utcNow = DateTime.now().toUtc();
  return utcNow.add(Duration(minutes: kyivOffsetMinutes(utcNow)));
}

String _scheduleCacheKey(String group) => 'ukrduzt_schedule_cache_$group';

List<String> filterGroups(List<String> groups, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return groups;
  return groups.where((g) => g.toLowerCase().contains(q)).toList();
}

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
    if (num == null || num <= 0 || start.isEmpty || end.isEmpty) continue;
    out.add(BellSlot(number: num, start: start, end: end));
  }
  out.sort((a, b) => a.number.compareTo(b.number));
  return out;
}

int? _hhmmToMinutes(String hhmm) {
  final parts = hhmm.split(':');
  if (parts.length != 2) return null;
  final h = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) return null;
  return h * 60 + m;
}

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

int? nextBellIndex(List<BellSlot> bells, DateTime nowKyivWallclock) {
  final minutes = nowKyivWallclock.hour * 60 + nowKyivWallclock.minute;
  for (var i = 0; i < bells.length; i++) {
    final s = _hhmmToMinutes(bells[i].start);
    if (s != null && minutes < s) return i;
  }
  return null;
}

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

List<String> _readLocalImportedGroups(SharedPreferences prefs) {
  final raw = prefs.getString(kLocalImportedGroupsPrefsKey);
  if (raw == null || raw.isEmpty) return const [];
  final decoded = jsonDecode(raw);
  if (decoded is! List) {
    throw const FormatException('Local imported groups cache is not a list');
  }
  return _sanitizeGroups(decoded);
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

class StudyMaterialItem {
  final String title;
  final String urlOrNote;
  final String addedAt;

  const StudyMaterialItem({
    required this.title,
    required this.urlOrNote,
    required this.addedAt,
  });

  Map<String, dynamic> toJson() => {
        'title': title,
        'url_or_note': urlOrNote,
        'added_at': addedAt,
      };

  factory StudyMaterialItem.fromJson(Map<String, dynamic> json) {
    return StudyMaterialItem(
      title: (json['title'] as String?) ?? 'Матеріал',
      urlOrNote: (json['url_or_note'] as String?) ?? '',
      addedAt: (json['added_at'] as String?) ?? '',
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
  // Which source this lesson came from. portal = scraped site, manual =
  // curator's uploaded file. In "Усі" mode the backend dedups manual-over-
  // portal, so the row here is the authoritative version.
  final ScheduleSource source;
  // True when this manual row replaced a portal row for the same
  // (date, group, pair) — drives the "📄🌐 replaced" conflict badge and the
  // "show the site version" affordance in "Усі" mode.
  final bool overridden;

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
    this.source = ScheduleSource.portal,
    this.overridden = false,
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

    // Map the backend's per-row source_type ("portal"/"manual") onto the
    // ScheduleSource enum the UI uses. Defaults to portal when the field is
    // absent (older caches / responses that predate the badge feature).
    final sourceRaw = (json['source_type'] ?? 'portal').toString();
    final ScheduleSource source = sourceRaw == 'manual'
        ? ScheduleSource.manual
        : sourceRaw == 'all'
            ? ScheduleSource.all
            : ScheduleSource.portal;
    final overridden = (json['overridden'] as bool?) ?? false;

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
      source: source,
      overridden: overridden,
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
        'source_type': source.name,
        'overridden': overridden,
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

String? visibleMeetingUrl(LessonModel lesson) {
  final raw = (lesson.serverMeetingUrl ?? '').trim();
  if (raw.isEmpty) return null;
  final uri = Uri.tryParse(raw);
  if (uri == null) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  return raw;
}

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

String icsFormatUtc(DateTime kyivWallclock) {
  // Determine the DST offset that applies to this Kyiv wallclock date
  // (UTC+2 winter / UTC+3 summer), then shift back to UTC. Lesson times are
  // daytime, so a date-level probe is exact — never on a transition night.
  final probe = DateTime.utc(kyivWallclock.year, kyivWallclock.month,
      kyivWallclock.day, kyivWallclock.hour, kyivWallclock.minute);
  final utc = kyivWallclock.subtract(Duration(minutes: kyivOffsetMinutes(probe)));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}${two(utc.month)}${two(utc.day)}T'
      '${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z';
}

class ScheduleScreen extends StatefulWidget {
  final String apiBaseUrl;
  final String initialGroup;
  final ValueNotifier<String?>? deepLinkGroup;

  const ScheduleScreen({
    super.key,
    this.apiBaseUrl = kApiBaseUrl,
    this.initialGroup = '',
    this.deepLinkGroup,
  });

  @override
  State<ScheduleScreen> createState() => _ScheduleScreenState();
}

class _ScheduleScreenState extends State<ScheduleScreen>
    with WidgetsBindingObserver {
  late String _selectedGroup;
  bool _groupChosen = false;
  String? _selectedDate;
  bool _showAllDates = false;
  List<String> _groups = [];
  List<LessonModel> _lessons = [];
  ScheduleSource _source = ScheduleSource.all;
  // True when the current group has at least one curator-uploaded lesson.
  // Drives the dynamic "Куратор" chip: it is shown only when curator data
  // exists, so a group with no uploads isn't offered an empty filter.
  bool _hasManualData = false;
  Map<String, ZoomAccessConfig> _zoomConfigs = {};
  Map<String, String> _lessonNotes = {};
  Map<String, String> _lessonHomework = {};
  Map<String, List<StudyMaterialItem>> _subjectMaterials = {};
  int _reminderLeadMin = 0;
  bool _loading = true;
  bool _offlineBanner = false;
  String? _error;
  Timer? _ticker;
  Timer? _scheduleRetryTimer;
  Completer<void>? _scheduleRetryCompleter;
  int _scheduleRequestId = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _selectedGroup = widget.initialGroup;
    _initScreen();
    _startTicker();
    widget.deepLinkGroup?.addListener(_onDeepLinkGroupChanged);
  }

  void _onDeepLinkGroupChanged() {
    final notifier = widget.deepLinkGroup;
    if (notifier == null || !mounted) return;
    final group = notifier.value?.trim();
    if (group == null || group.isEmpty) return;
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

  Future<void> _waitForScheduleRetry(Duration delay) {
    final completer = Completer<void>();
    _scheduleRetryCompleter = completer;
    _scheduleRetryTimer = Timer(delay, () {
      _scheduleRetryTimer = null;
      _scheduleRetryCompleter = null;
      completer.complete();
    });
    return completer.future;
  }

  void _cancelScheduleRetry() {
    _scheduleRetryTimer?.cancel();
    _scheduleRetryTimer = null;
    final completer = _scheduleRetryCompleter;
    _scheduleRetryCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _ticker?.cancel();
      _ticker = null;
    } else if (state == AppLifecycleState.resumed) {
      _startTicker();
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    widget.deepLinkGroup?.removeListener(_onDeepLinkGroupChanged);
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.cancel();
    _cancelScheduleRetry();
    super.dispose();
  }

  Future<void> _initScreen() async {
    try {
      await _initializeScreen();
    } catch (e, st) {
      debugPrint('_initScreen failed: $e');
      await reportException(
        e,
        stackTrace: st,
        hints: {'where': 'initScreen'},
      );
      if (!mounted) return;
      setState(() {
        _loading = false;
        _offlineBanner = true;
        _error = 'Не вдалося завантажити локальні дані. Перезапустіть екран.';
      });
    }
  }

  Future<void> _initializeScreen() async {
    final prefs = await SharedPreferences.getInstance();

    final linkedGroup = widget.deepLinkGroup?.value?.trim();
    if (linkedGroup != null && _isValidGroupName(linkedGroup)) {
      _selectedGroup = linkedGroup;
      await prefs.setString(kSelectedGroupPrefsKey, linkedGroup);
    } else {
      final savedGroup = prefs.getString(kSelectedGroupPrefsKey);
      if (savedGroup != null &&
          savedGroup.isNotEmpty &&
          _isValidGroupName(savedGroup)) {
        _selectedGroup = savedGroup.trim();
      } else if (!_isValidGroupName(_selectedGroup)) {
        _selectedGroup = '';
      }
    }
    _groupChosen = _selectedGroup.trim().isNotEmpty;

    final savedSource = prefs.getString(kScheduleSourcePrefsKey);
    if (savedSource != null) {
      for (final s in ScheduleSource.values) {
        if (s.name == savedSource) {
          _source = s;
          break;
        }
      }
    }

    final savedLead = prefs.getString(kReminderLeadMinutesPrefsKey);
    final parsedLead = savedLead == null ? null : int.tryParse(savedLead);
    _reminderLeadMin = (parsedLead == null || parsedLead < 0) ? 0 : parsedLead;

    final savedDate = prefs.getString(kSelectedDatePrefsKey);
    if (savedDate != null && _tryParseDdMmYyyy(savedDate) != null) {
      _selectedDate = savedDate;
    }

    final rawMeetings = prefs.getString(kMeetingsPrefsKey);
    if (rawMeetings != null && rawMeetings.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawMeetings) as Map<String, dynamic>;
        _zoomConfigs = decoded.map(
          (k, v) => MapEntry(
            k,
            ZoomAccessConfig.fromJson(v as Map<String, dynamic>),
          ),
        );
      } catch (_) {}
    }

    final rawNotes = prefs.getString(kNotesPrefsKey);
    if (rawNotes != null && rawNotes.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawNotes) as Map<String, dynamic>;
        _lessonNotes = decoded.map((k, v) => MapEntry(k, v.toString()));
      } catch (_) {}
    }

    final rawHomework = prefs.getString(kHomeworkPrefsKey);
    if (rawHomework != null && rawHomework.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawHomework) as Map<String, dynamic>;
        _lessonHomework = decoded.map((k, v) => MapEntry(k, v.toString()));
      } catch (_) {}
    }

    final rawMaterials = prefs.getString(kMaterialsPrefsKey);
    if (rawMaterials != null && rawMaterials.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawMaterials) as Map<String, dynamic>;
        _subjectMaterials = decoded.map(
          (k, v) => MapEntry(
            k,
            (v as List<dynamic>)
                .map((e) => StudyMaterialItem.fromJson(e as Map<String, dynamic>))
                .toList(),
          ),
        );
      } catch (_) {}
    }

    final rawGroups = prefs.getString(kGroupsCachePrefsKey);
    if (rawGroups != null && rawGroups.isNotEmpty) {
      try {
        _groups = _sanitizeGroups(jsonDecode(rawGroups) as List<dynamic>);
      } catch (e, st) {
        debugPrint('Ignoring invalid cached groups: $e');
        await reportException(
          e,
          stackTrace: st,
          hints: {'where': 'readGroupsCache'},
        );
      }
    }
    try {
      _groups = _sanitizeGroups([
        ..._groups,
        ..._readLocalImportedGroups(prefs),
      ]);
    } catch (e, st) {
      debugPrint('Ignoring invalid local groups cache: $e');
      await reportException(
        e,
        stackTrace: st,
        hints: {'where': 'readLocalImportedGroups'},
      );
    }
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

    if (!_groupChosen) {
      if (!mounted) return;
      setState(() => _loading = false);
      await _showGroupPickerSheet(mandatory: true);
      return;
    }

    // Load cached content before waiting on the network. A slow or unavailable
    // backend must not keep an offline schedule hidden behind the spinner.
    await _refreshHasManual();
    if (savedSource == null) {
      _source =
          _hasManualData ? ScheduleSource.manual : ScheduleSource.portal;
    }

    await _fetchGroups(prefs);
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
    List<LessonModel> decode(String? raw, String cacheName) {
      if (raw == null || raw.isEmpty) return [];
      try {
        final list = jsonDecode(raw) as List<dynamic>;
        return list
            .map((e) => LessonModel.fromJson(e as Map<String, dynamic>))
            .toList();
      } catch (e, st) {
        debugPrint('Ignoring invalid $cacheName schedule for "$group": $e');
        unawaited(
          reportException(
            e,
            stackTrace: st,
            hints: {'where': cacheName, 'group': group},
          ),
        );
        return [];
      }
    }

    final itemsByIdentity = <String, LessonModel>{};
    for (final item in decode(
      prefs.getString(_scheduleCacheKey(group)),
      'readScheduleCache',
    )) {
      itemsByIdentity['${item.date}|${item.lessonNumber}'] = item;
    }
    for (final item in decode(
      prefs.getString('$kLocalPdfScheduleCachePrefix$group'),
      'readLocalPdfScheduleCache',
    )) {
      itemsByIdentity['${item.date}|${item.lessonNumber}'] = item;
    }
    return itemsByIdentity.values.where((item) {
      if (_source == ScheduleSource.all) return true;
      if (_source == ScheduleSource.manual) {
        return item.source == ScheduleSource.manual;
      }
      return item.source != ScheduleSource.manual;
    }).toList();
  }

  ZoomAccessConfig? _getZoomConfig(LessonModel lesson) =>
      getZoomConfig(lesson, _zoomConfigs);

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

  Future<void> _saveHomework(LessonModel lesson, String? homework) async {
    final key = buildNoteKey(lesson);
    final cleaned = (homework ?? '').trim();

    if (mounted) {
      setState(() {
        if (cleaned.isEmpty) {
          _lessonHomework.remove(key);
        } else {
          _lessonHomework[key] = cleaned;
        }
      });
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kHomeworkPrefsKey, jsonEncode(_lessonHomework));
  }

  String _materialSubjectKey(LessonModel lesson) =>
      lesson.subject.trim().toLowerCase();

  Future<void> _saveMaterials(
    LessonModel lesson,
    List<StudyMaterialItem> items,
  ) async {
    final key = _materialSubjectKey(lesson);
    if (mounted) {
      setState(() {
        if (items.isEmpty) {
          _subjectMaterials.remove(key);
        } else {
          _subjectMaterials[key] = items;
        }
      });
    }
    final prefs = await SharedPreferences.getInstance();
    final encoded = _subjectMaterials.map(
      (k, v) => MapEntry(k, v.map((e) => e.toJson()).toList()),
    );
    await prefs.setString(kMaterialsPrefsKey, jsonEncode(encoded));
  }

  Future<void> _rescheduleReminders() async {
    if (_reminderLeadMin <= 0) {
      return;
    }
    try {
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
        if (id > 500) break;
      }
    } catch (e, st) {
      debugPrint('_rescheduleReminders failed: $e');
      await reportException(
        e,
        stackTrace: st,
        hints: {'where': 'rescheduleReminders'},
      );
    }
  }

  Future<void> _cancelReminders() async {
    try {
      await ReminderService.instance.cancelAll();
    } catch (e, st) {
      debugPrint('_cancelReminders failed: $e');
      await reportException(
        e,
        stackTrace: st,
        hints: {'where': 'cancelReminders'},
      );
    }
  }

  Future<void> _persistSelectedDate() async {
    if (_selectedDate == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kSelectedDatePrefsKey, _selectedDate!);
  }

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
    if (chosen == 0) {
      await _cancelReminders();
    } else {
      await _rescheduleReminders();
    }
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

  Future<List<String>> _fetchGroups(SharedPreferences prefs) async {
    try {
      // Keep the group picker independent of the source filter for lessons.
      final uri = Uri.parse(
        '${widget.apiBaseUrl}/api/v1/groups?source=all',
      );
      final resp =
          await http.get(uri, headers: kHttpHeaders).timeout(kMetadataTimeout);
      if (resp.statusCode != 200 || !mounted) return _groups;

      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final rawList = (data['groups'] as List<dynamic>? ?? []);
      final list = _sanitizeGroups([
        ...rawList,
        ..._readLocalImportedGroups(prefs),
      ]);

      if (list.isNotEmpty) {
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
      debugPrint('_fetchGroups failed: $e');
      await reportException(e, stackTrace: st, hints: {'where': 'fetchGroups'});
    }
    return _groups;
  }

  /// Refresh [_hasManualData] from shared uploads and this phone's local
  /// imports. Drives the dynamic "Куратор" chip for the current group.
  Future<void> _refreshHasManual() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final currentGroup = _selectedGroup.trim();
      var next = currentGroup.isNotEmpty &&
          _readLocalImportedGroups(prefs).contains(currentGroup);
      final uri = Uri.parse(
        '${widget.apiBaseUrl}/api/v1/groups?source=manual',
      );
      final resp = await http
          .get(uri, headers: kHttpHeaders)
          .timeout(kScheduleTimeout);
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final groups = (data['groups'] as List<dynamic>? ?? [])
            .map((e) => e.toString().trim())
            .toList();
        next = next || groups.any((g) => g == currentGroup);
      }
      if (!mounted) return;
      setState(() => _hasManualData = next);
    } catch (e, st) {
      debugPrint('_refreshHasManual failed: $e');
      await reportException(e, stackTrace: st, hints: {'where': 'refreshHasManual'});
    }
  }

  Future<void> _changeSource(ScheduleSource next) async {
    if (next == _source) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kScheduleSourcePrefsKey, next.name);
    await ReminderService.instance.cancelAll();
    setState(() {
      _source = next;
      _loading = true;
      _error = null;
      _lessons = [];
      _selectedDate = null;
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
    _cancelScheduleRetry();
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
        await _waitForScheduleRetry(retryDelays[attempt]);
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
          // In "Усі" mode the response mixes both sources, so it tells us
          // whether curator data exists for this group. Keep the chip state
          // in sync without an extra round-trip.
          if (_source == ScheduleSource.all) {
            _hasManualData =
                items.any((l) => l.source == ScheduleSource.manual);
          }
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

    unawaited(_refreshHasManual());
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

  Future<void> _showGroupPickerSheet({bool mandatory = false}) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final localGroups = _readLocalImportedGroups(prefs);
      if (localGroups.isNotEmpty && mounted) {
        setState(() {
          _groups = _sanitizeGroups([..._groups, ...localGroups]);
        });
      }
    } catch (e, st) {
      debugPrint('Ignoring invalid local groups cache: $e');
      await reportException(
        e,
        stackTrace: st,
        hints: {'where': 'readLocalImportedGroups'},
      );
    }
    if (!mounted) return;
    final picked = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      isDismissible: !mandatory,
      enableDrag: !mandatory,
      builder: (ctx) => _GroupPickerSheet(
        groups: _groups,
        currentGroup: _groupChosen ? _selectedGroup : null,
        mandatory: mandatory,
        onRefresh: () => _fetchGroups(prefs),
      ),
    );
    if (picked == null || picked == _selectedGroup) return;
    await _onGroupChanged(picked);
  }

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

  Future<void> _showZoomProposalDialog() async {
    final dateController = TextEditingController(text: _selectedDate ?? _formatDateDdMmYyyy(kyivToday()));
    final lessonController = TextEditingController();
    final urlController = TextEditingController();
    final codeController = TextEditingController();
    final passwordController = TextEditingController();
    final formKey = GlobalKey<FormState>();
    bool sending = false;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Запропонувати Zoom'),
          content: SingleChildScrollView(
            child: Form(
              key: formKey,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Text('Група: $_selectedGroup'),
                TextFormField(controller: dateController, decoration: const InputDecoration(labelText: 'Дата (ДД.ММ.РРРР)'), validator: (v) => (v ?? '').trim().isEmpty ? 'Вкажи дату' : null),
                TextFormField(controller: lessonController, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Номер пари'), validator: (v) => (int.tryParse(v ?? '') ?? 0) < 1 ? 'Вкажи номер пари' : null),
                TextFormField(controller: urlController, decoration: const InputDecoration(labelText: 'Посилання Zoom'), validator: (v) => (Uri.tryParse(v ?? '')?.host == 'zoom.us' || (Uri.tryParse(v ?? '')?.host.endsWith('.zoom.us') == true)) ? null : 'Потрібне офіційне посилання Zoom'),
                TextFormField(controller: codeController, decoration: const InputDecoration(labelText: 'ID конференції (необов’язково)')),
                TextFormField(controller: passwordController, decoration: const InputDecoration(labelText: 'Код доступу (необов’язково)')),
                const SizedBox(height: 8),
                const Text('Посилання стане доступним групі після перевірки адміністратором.', style: TextStyle(fontSize: 12)),
              ]),
            ),
          ),
          actions: [
            TextButton(onPressed: sending ? null : () => Navigator.pop(dialogContext), child: const Text('Скасувати')),
            FilledButton(onPressed: sending ? null : () async {
              if (!formKey.currentState!.validate()) return;
              setDialogState(() => sending = true);
              try {
                final uri = Uri.parse('${widget.apiBaseUrl.replaceAll(RegExp(r'/+$'), '')}/api/v1/zoom/proposals');
                final response = await http.post(uri, headers: {...kHttpHeaders, 'Content-Type': 'application/json'}, body: jsonEncode({
                  'group': _selectedGroup, 'date': dateController.text.trim(),
                  'lesson_number': int.parse(lessonController.text.trim()),
                  'meeting_url': urlController.text.trim(), 'meeting_code': codeController.text.trim(),
                  'meeting_password': passwordController.text.trim(),
                })).timeout(kMetadataTimeout);
                final data = jsonDecode(response.body) as Map<String, dynamic>;
                if (response.statusCode < 200 || response.statusCode >= 300) throw Exception(data['detail'] ?? 'Не вдалося надіслати пропозицію');
                if (!mounted) return;
                Navigator.pop(dialogContext);
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Zoom надіслано адміністратору на перевірку.')));
              } catch (error) {
                setDialogState(() => sending = false);
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error.toString())));
              }
            }, child: sending ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Text('Надіслати')),
          ],
        ),
      ),
    );
    dateController.dispose(); lessonController.dispose(); urlController.dispose(); codeController.dispose(); passwordController.dispose();
  }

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
      await reportException(e,
          stackTrace: st, hints: {'where': 'calendarSubscribe'});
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

  Future<List<BellSlot>> _loadBells() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kBellsCachePrefsKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final parsed = parseBellsJson(jsonDecode(raw));
        if (parsed.isNotEmpty) return parsed;
      } catch (_) {}
    }
    try {
      final uri = Uri.parse('${widget.apiBaseUrl}/api/v1/bells');
      final resp =
          await http.get(uri, headers: kHttpHeaders).timeout(kMetadataTimeout);
      if (resp.statusCode == 200) {
        final parsed = parseBellsJson(jsonDecode(resp.body));
        if (parsed.isNotEmpty) {
          await prefs.setString(
            kBellsCachePrefsKey,
            jsonEncode(
              parsed
                  .map((b) => {
                        'lesson': b.number,
                        'start': b.start,
                        'end': b.end,
                      })
                  .toList(),
            ),
          );
          return parsed;
        }
      }
    } catch (e, st) {
      debugPrint('_loadBells failed: $e');
      await reportException(e, stackTrace: st, hints: {'where': 'loadBells'});
    }
    return kBells;
  }

  Future<void> _showBellsSheet() async {
    final bells = await _loadBells();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => _BellsSheet(bells: bells, nowKyiv: kyivNow()),
    );
  }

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
              const Icon(Icons.group_add, size: 48, color: _kGoldLight),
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

  Future<void> _openExternalUrl(String url) => openExternalUrl(context, url);

  Future<void> _launchZoom(ZoomAccessConfig cfg) => launchZoom(context, cfg);

  Future<void> _copyText(String label, String value) =>
      copyToClipboard(context, label, value);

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
              const Icon(Icons.link, size: 13, color: _kGoldLight),
              const SizedBox(width: 3),
              Flexible(
                child: Text(
                  display,
                  style: const TextStyle(
                    fontSize: 12,
                    color: _kGoldLight,
                    decoration: TextDecoration.underline,
                    decorationColor: _kGoldLight,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 3),
              const Icon(Icons.open_in_new, size: 12, color: _kGoldLight),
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

      final hw = _lessonHomework[buildNoteKey(item)];
      if (hw != null && hw.trim().isNotEmpty) {
        buffer.writeln('📌 Завдання: ${hw.trim()}');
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

    final text = _formatDayForTelegram(dateStr, dayLessons);
    try {
      await Share.share(text);
    } catch (e, st) {
      await reportException(e,
          stackTrace: st, hints: {'where': 'shareTelegram'});
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не вдалося відкрити меню надсилання: $e')),
      );
    }
  }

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
            'UID:ukrduzt-${l.date}-${l.lessonNumber}-$_selectedGroup@ukrduzt')
        ..writeln('DTSTAMP:$stamp')
        ..writeln('DTSTART:${icsFormatUtc(start)}')
        ..writeln('DTEND:${icsFormatUtc(end)}')
        ..writeln('SUMMARY:${esc(l.subject)}$typeSuffix')
        ..writeln('LOCATION:${esc(loc)}')
        ..writeln('DESCRIPTION:${esc(descParts.join(' / '))}')
        ..writeln('END:VEVENT');
    }

    buf.writeln('END:VCALENDAR');
    return buf.toString().replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');
  }

  Future<void> _exportDayToCalendar(
      String dateStr, List<LessonModel> dayLessons) async {
    if (dayLessons.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('На $dateStr пар немає')),
      );
      return;
    }
    try {
      final ics = _buildIcs(dayLessons);
      final bytes = Uint8List.fromList(utf8.encode(ics));
      final file = XFile.fromData(bytes,
          mimeType: 'text/calendar', name: 'ukrduzt_$dateStr.ics');
      await Share.shareXFiles([file],
          text: 'Розклад $_selectedGroup • $dateStr');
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
    final codeController =
        TextEditingController(text: current?.meetingCode ?? '');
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
                  Text(lesson.teacher!,
                      style: Theme.of(ctx).textTheme.bodySmall),
                ],
                if (!hasManualOverride && current != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    'Підставлено автоматично з розкладу — можна відредагувати',
                    style: Theme.of(ctx).textTheme.bodySmall?.copyWith(
                          color: _kGoldLight,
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

  Future<void> _showNoteAndHomeworkDialog(LessonModel lesson) async {
    final key = buildNoteKey(lesson);
    final hwController =
        TextEditingController(text: _lessonHomework[key] ?? '');
    final noteController = TextEditingController(text: _lessonNotes[key] ?? '');
    final shortDate =
        lesson.date.length >= 5 ? lesson.date.substring(0, 5) : lesson.date;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Завдання та нотатка'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: hwController,
                maxLines: 2,
                decoration: InputDecoration(
                  labelText: 'Завдання / дедлайн',
                  hintText: 'Напр.: Домашня робота №3 (до $shortDate)',
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: noteController,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Особиста нотатка',
                  hintText: 'Контрольна, тема семінару, вимоги викладача...',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Скасувати'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Зберегти'),
          ),
        ],
      ),
    );

    if (saved == true && mounted) {
      await _saveHomework(lesson, hwController.text);
      await _saveNote(lesson, noteController.text);
    }
    hwController.dispose();
    noteController.dispose();
  }

  Future<void> _showMaterialsSheet(LessonModel lesson) async {
    final key = _materialSubjectKey(lesson);
    final currentList = List<StudyMaterialItem>.from(
      _subjectMaterials[key] ?? const [],
    );
    final titleCtrl = TextEditingController();
    final linkCtrl = TextEditingController();

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: _kCardBg,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => SafeArea(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              16,
              16,
              16 + MediaQuery.of(ctx).viewInsets.bottom,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.folder_special, color: _kGoldLight),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Матеріали • ${lesson.subject}',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => _openExternalUrl(kMoodleUrl),
                      icon: const Icon(Icons.school_outlined, size: 18),
                      label: const Text('Moodle'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (currentList.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      'Поки немає збережених файлів чи посилань для цього предмета. Додайте посилання на конспект, Google Drive чи PDF-методичку нижче.',
                      style: TextStyle(fontSize: 13, color: Color(0xFFA6B0C3)),
                    ),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: currentList.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 6),
                      itemBuilder: (_, idx) {
                        final item = currentList[idx];
                        final isUrl = item.urlOrNote.startsWith('http://') ||
                            item.urlOrNote.startsWith('https://');
                        return Container(
                          decoration: BoxDecoration(
                            color: _kChipBg,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: _kBorderColor),
                          ),
                          child: ListTile(
                            dense: true,
                            leading: Icon(
                              isUrl ? Icons.link : Icons.description_outlined,
                              color: _kGoldLight,
                            ),
                            title: Text(
                              item.title,
                              style:
                                  const TextStyle(fontWeight: FontWeight.w600),
                            ),
                            subtitle: Text(
                              item.urlOrNote,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            onTap: isUrl
                                ? () => _openExternalUrl(item.urlOrNote)
                                : () => _copyText(item.title, item.urlOrNote),
                            trailing: IconButton(
                              icon: const Icon(Icons.delete_outline, size: 20),
                              onPressed: () async {
                                setSheetState(() {
                                  currentList.removeAt(idx);
                                });
                                await _saveMaterials(lesson, currentList);
                              },
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                const SizedBox(height: 12),
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Назва матеріалу',
                    hintText: 'Напр.: Методичка до практичної №3',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: linkCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Посилання або нотатка',
                          hintText: 'https://drive.google.com/... або стор. 42',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () async {
                        final t = titleCtrl.text.trim();
                        final u = linkCtrl.text.trim();
                        if (t.isEmpty && u.isEmpty) return;
                        setSheetState(() {
                          currentList.add(
                            StudyMaterialItem(
                              title: t.isEmpty ? 'Матеріал' : t,
                              urlOrNote: u.isEmpty ? t : u,
                              addedAt: _formatDateDdMmYyyy(kyivToday()),
                            ),
                          );
                          titleCtrl.clear();
                          linkCtrl.clear();
                        });
                        await _saveMaterials(lesson, currentList);
                      },
                      child: const Text('Додати'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );

    titleCtrl.dispose();
    linkCtrl.dispose();
  }

  Future<void> _showAiAssistantSheet(LessonModel lesson) async {
    final key = buildNoteKey(lesson);
    final hw = _lessonHomework[key] ?? '';
    final note = _lessonNotes[key] ?? '';
    final teacher = displayTeacher(lesson.teacher) ?? 'викладач не вказаний';
    final type = (lesson.lessonType ?? 'заняття').trim();

    String activeOutput = _buildAiPromptResponse(
      mode: 'plan',
      lesson: lesson,
      homework: hw,
      note: note,
    );

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: _kCardBg,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.auto_awesome, color: _kGoldLight),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'AI-Асистент • ${lesson.subject}',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Скопіювати відповідь',
                      icon: const Icon(Icons.copy, size: 20),
                      onPressed: () =>
                          _copyText('Підказку AI-Асистента', activeOutput),
                    ),
                  ],
                ),
                Text(
                  '${lesson.date} • ${lesson.lessonNumber} пара • $type • $teacher',
                  style:
                      const TextStyle(fontSize: 12, color: Color(0xFFA6B0C3)),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ActionChip(
                      avatar: const Icon(Icons.checklist, size: 16),
                      label: const Text('План підготовки'),
                      onPressed: () => setSheetState(() {
                        activeOutput = _buildAiPromptResponse(
                          mode: 'plan',
                          lesson: lesson,
                          homework: hw,
                          note: note,
                        );
                      }),
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.quiz_outlined, size: 16),
                      label: const Text('Питання до семінару'),
                      onPressed: () => setSheetState(() {
                        activeOutput = _buildAiPromptResponse(
                          mode: 'questions',
                          lesson: lesson,
                          homework: hw,
                          note: note,
                        );
                      }),
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.summarize_outlined, size: 16),
                      label: const Text('Шпаргалка-чеклист'),
                      onPressed: () => setSheetState(() {
                        activeOutput = _buildAiPromptResponse(
                          mode: 'checklist',
                          lesson: lesson,
                          homework: hw,
                          note: note,
                        );
                      }),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  constraints: const BoxConstraints(maxHeight: 280),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: _kChipBg,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: _kBorderColor),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      activeOutput,
                      style: const TextStyle(fontSize: 13.5, height: 1.45),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () async {
                          await _saveNote(lesson, activeOutput);
                          if (!ctx.mounted) return;
                          Navigator.pop(ctx);
                          if (!mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Збережено в нотатку до пари'),
                            ),
                          );
                        },
                        icon: const Icon(Icons.bookmark_add_outlined, size: 18),
                        label: const Text('Зберегти в нотатку'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () => _openExternalUrl(kMoodleUrl),
                        icon: const Icon(Icons.school_outlined, size: 18),
                        label: const Text('Відкрити курс'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _buildAiPromptResponse({
    required String mode,
    required LessonModel lesson,
    required String homework,
    required String note,
  }) {
    final subject = lesson.subject;
    final hwBlock = homework.isNotEmpty
        ? '\n• Враховано активне завдання: «$homework».'
        : '';
    final noteBlock =
        note.isNotEmpty ? '\n• Враховано вашу нотатку: «$note».' : '';

    if (mode == 'questions') {
      return 'Типові контрольні питання до пари «$subject»:\n'
          '1. Які базові означення та теореми лежать в основі поточної теми?\n'
          '2. Який алгоритм розв’язання типової задачі застосовується на практиці?\n'
          '3. Які граничні умови або типові помилки виникають під час обчислень?\n'
          '4. Як перевірити правильність отриманого результату?$hwBlock$noteBlock';
    }
    if (mode == 'checklist') {
      return 'Швидкий чеклист перед підключенням (${lesson.timeStart}):\n'
          '✓ Перевірити мікрофон, камеру та стабільність мережі.\n'
          '✓ Відкрити методичні вказівки та курс «$subject» у Moodle.\n'
          '✓ Підготувати чернетку або файл із виконаним завданням.$hwBlock$noteBlock';
    }
    return 'План експрес-підготовки до заняття «$subject» (${lesson.date} о ${lesson.timeStart}):\n'
        '1. Повторити ключові формули та терміни попередньої лекції (15 хв).\n'
        '2. Розібрати 2–3 приклади типових задач з методички (25 хв).\n'
        '3. Зафіксувати 1–2 уточнювальні запитання викладачу (${displayTeacher(lesson.teacher) ?? 'за розкладом'}).$hwBlock$noteBlock';
  }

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

  String _liveStatusText(LessonModel lesson) {
    final now = kyivNow();
    final start = _parseLessonDateTime(lesson.date, lesson.timeStart);
    final end = _parseLessonDateTime(lesson.date, lesson.timeEnd);
    if (start == null || end == null) {
      return '${lesson.timeStart}–${lesson.timeEnd}';
    }

    if (now.isAfter(start) && now.isBefore(end)) {
      final minsLeft = end.difference(now).inMinutes + 1;
      return 'Йде зараз • до кінця $minsLeft хв';
    }
    if (now.isBefore(start)) {
      final diff = start.difference(now);
      if (diff.inHours >= 24) {
        final days = diff.inDays;
        return 'Заплановано (через $days дн.)';
      }
      final hours = diff.inHours;
      final mins = diff.inMinutes % 60;
      if (hours > 0) {
        return 'Початок через $hours год $mins хв';
      }
      final minsToStart = diff.inMinutes + 1;
      return 'Початок через $minsToStart хв';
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
    return Padding(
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
    );
  }

  LessonModel? _findFeaturedLesson(List<LessonModel> allLessons) {
    final now = kyivNow();
    final sorted = [...allLessons]..sort((a, b) {
        final dtA = _parseLessonDateTime(a.date, a.timeStart) ??
            DateTime.utc(2099, 1, 1);
        final dtB = _parseLessonDateTime(b.date, b.timeStart) ??
            DateTime.utc(2099, 1, 1);
        return dtA.compareTo(dtB);
      });

    for (final l in sorted) {
      final start = _parseLessonDateTime(l.date, l.timeStart);
      final end = _parseLessonDateTime(l.date, l.timeEnd);
      if (start != null &&
          end != null &&
          now.isAfter(start) &&
          now.isBefore(end)) {
        return l;
      }
    }
    for (final l in sorted) {
      final start = _parseLessonDateTime(l.date, l.timeStart);
      if (start != null && now.isBefore(start)) {
        return l;
      }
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

    final dayItems = _lessons
        .where((l) => l.date.trim() == activeDate.trim())
        .toList()
      ..sort((a, b) => a.lessonNumber.compareTo(b.lessonNumber));
    return dayItems;
  }

  Widget _buildGoldGradientButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    double horizontalPadding = 14,
    double verticalPadding = 8,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(22),
        child: Ink(
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [_kGoldLight, _kGoldDark],
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
            ),
            borderRadius: BorderRadius.circular(22),
            boxShadow: [
              BoxShadow(
                color: _kGoldDark.withOpacity(0.35),
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: verticalPadding,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 17, color: const Color(0xFF1A1400)),
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(
                  color: Color(0xFF1A1400),
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDarkPillButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool goldIcon = true,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(22),
        child: Ink(
          decoration: BoxDecoration(
            color: _kChipBg,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: _kBorderColor, width: 1),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: goldIcon ? _kGoldLight : Colors.white70,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w500,
                  fontSize: 12.5,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSourceSwitcher() {
    Widget buildTab(ScheduleSource value, String label, {IconData? icon}) {
      final selected = _source == value;
      return Expanded(
        child: GestureDetector(
          onTap: () => _changeSource(value),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 8),
            decoration: BoxDecoration(
              gradient: selected
                  ? const LinearGradient(
                      colors: [_kGoldLight, _kGoldDark],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    )
                  : null,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (icon != null) ...[
                  Icon(
                    icon,
                    size: 15,
                    color: selected ? const Color(0xFF1A1400) : Colors.white70,
                  ),
                  const SizedBox(width: 5),
                ],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected ? const Color(0xFF1A1400) : Colors.white70,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 6),
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: _kChipBg,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: _kBorderColor),
      ),
      child: Row(
        children: [
          buildTab(
            ScheduleSource.portal,
            'Сайт',
            icon: Icons.language_outlined,
          ),
          // The "Куратор" tab appears only once curator data exists for this
          // group (see _hasManualData). Kept visible while the user is on it
          // even if a refresh momentarily clears the flag, so the selected
          // state never orphan. Hidden for groups with no uploads.
          if (_hasManualData || _source == ScheduleSource.manual)
            buildTab(
              ScheduleSource.manual,
              'Куратор',
              icon: Icons.description_outlined,
            ),
          buildTab(
            ScheduleSource.all,
            'Усі',
            icon: Icons.done_all_outlined,
          ),
        ],
      ),
    );
  }

  Widget _buildFeaturedCard(LessonModel lesson) {
    final zoomCfg = _getZoomConfig(lesson);
    final now = kyivNow();
    final start = _parseLessonDateTime(lesson.date, lesson.timeStart);
    final end = _parseLessonDateTime(lesson.date, lesson.timeEnd);
    final isLiveNow = start != null &&
        end != null &&
        now.isAfter(start) &&
        now.isBefore(end);

    final metaSub = [
      if (lesson.lessonType != null && lesson.lessonType!.trim().isNotEmpty)
        lesson.lessonType!.trim(),
      if (displayTeacher(lesson.teacher) != null)
        displayTeacher(lesson.teacher)!,
    ].join(' • ');

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 8),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFF232533), Color(0xFF171B29)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: _kGoldLight.withOpacity(0.65),
          width: 1.2,
        ),
        boxShadow: [
          BoxShadow(
            color: _kGoldDark.withOpacity(0.18),
            blurRadius: 16,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                isLiveNow ? 'ЗАРАЗ ІДЕ ПАРА' : 'НАСТУПНА ПАРА',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.6,
                  color: Color(0xFFD0D7E6),
                ),
              ),
              // In "Усі" mode the hero card is also badged with its source,
              // matching the list cards, so the live/next pair's origin is
              // never ambiguous on a mixed-source day.
              if (_source == ScheduleSource.all) ...[
                const SizedBox(width: 8),
                SourceBadge(
                  source: lesson.source,
                  overridden: lesson.overridden,
                ),
              ],
              const Spacer(),
              if (zoomCfg != null || isLiveNow)
                const Row(
                  children: [
                    Icon(Icons.videocam, size: 15, color: Color(0xFFA6B0C3)),
                    SizedBox(width: 4),
                    Text(
                      'Zoom Live',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: Color(0xFFA6B0C3),
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            '${lesson.lessonNumber} пара (${lesson.timeStart}–${lesson.timeEnd}) • ${lesson.subject}',
            style: const TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            _liveStatusText(lesson).toUpperCase(),
            style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: _kGoldText,
            ),
          ),
          if (isLiveNow) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: _lessonProgress(lesson),
                minHeight: 4,
                backgroundColor: Colors.white12,
                color: _kGoldLight,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              _buildGoldGradientButton(
                icon: Icons.videocam,
                label: 'Приєднатися до Zoom',
                onTap: () {
                  if (zoomCfg != null) {
                    _launchZoom(zoomCfg);
                  } else {
                    _showZoomDialog(lesson);
                  }
                },
              ),
              const SizedBox(width: 10),
              if (metaSub.isNotEmpty)
                Expanded(
                  child: Text(
                    metaSub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: const TextStyle(
                      fontSize: 12,
                      color: Color(0xFFB5BFCF),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dates = _sortedDates(_lessons, fromTodayOnly: true);
    final todayStr = _formatDateDdMmYyyy(kyivToday());
    final activeDate = _selectedDate ?? todayStr;
    final visibleLessons = _buildVisibleLessons(activeDate);
    final featuredLesson = _findFeaturedLesson(_lessons);
    final selectedDayLessons = _lessons
        .where((l) => l.date.trim() == activeDate.trim())
        .toList()
      ..sort((a, b) => a.lessonNumber.compareTo(b.lessonNumber));

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 52,
        title: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: _showGroupPickerSheet,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    _groupChosen ? _selectedGroup : 'Оберіть групу',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                const Icon(
                  Icons.keyboard_arrow_down,
                  size: 20,
                  color: _kGoldLight,
                ),
              ],
            ),
          ),
        ),
        actions: [
          Container(
            margin: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              color: const Color(0xFF282318),
              shape: BoxShape.circle,
              border: Border.all(
                color: _kGoldLight.withOpacity(0.45),
              ),
            ),
            child: IconButton(
              tooltip: _reminderLeadMin == 0
                  ? 'Увімкнути нагадування'
                  : 'Нагадування: $_reminderLeadMin хв',
              onPressed: _showReminderSettingsDialog,
              icon: Icon(
                _reminderLeadMin == 0
                    ? Icons.notifications_outlined
                    : Icons.notifications_active,
                color: _kGoldLight,
                size: 21,
              ),
            ),
          ),
          if (_groupChosen) ...[
            IconButton(
              tooltip: 'Оновити розклад',
              onPressed: () => _fetchSchedule(null),
              icon: const Icon(Icons.refresh, color: Colors.white70),
            ),
            PopupMenuButton<String>(
              tooltip: 'Ще',
              icon: const Icon(Icons.more_vert, color: Colors.white70),
              onSelected: (v) {
                if (v == 'bells') _showBellsSheet();
                if (v == 'calendar') _showCalendarSubscribeDialog();
                if (v == 'zoom') _showZoomProposalDialog();
                if (v == 'moodle') _openExternalUrl(kMoodleUrl);
                if (v == 'export_day' && !_showAllDates && selectedDayLessons.isNotEmpty)
                  _exportDayToCalendar(activeDate, selectedDayLessons);
                if (v == 'share_day' && !_showAllDates && selectedDayLessons.isNotEmpty)
                  _shareDaySchedule(activeDate, selectedDayLessons);
              },
              itemBuilder: (ctx) => [
                const PopupMenuItem(
                  value: 'moodle',
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.school_outlined, size: 20),
                      SizedBox(width: 12),
                      Text('Відкрити Moodle'),
                    ],
                  ),
                ),
                const PopupMenuItem(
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
                const PopupMenuItem(
                  value: 'zoom',
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.video_call_outlined, size: 20),
                      SizedBox(width: 12),
                      Text('Запропонувати Zoom'),
                    ],
                  ),
                ),
                const PopupMenuItem(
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
                PopupMenuItem(
                  value: 'export_day',
                  enabled: !_showAllDates && selectedDayLessons.isNotEmpty,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.event_available_outlined, size: 20),
                      SizedBox(width: 12),
                      Text('Додати день у календар'),
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'share_day',
                  enabled: !_showAllDates && selectedDayLessons.isNotEmpty,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.send_outlined, size: 20),
                      SizedBox(width: 12),
                      Text('Поділитися в Telegram'),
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
                _buildSourceSwitcher(),
                if (_source == ScheduleSource.manual || _offlineBanner)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 1, 14, 3),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.cloud_done_outlined,
                            size: 13, color: _kGoldText),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            _source == ScheduleSource.manual
                                ? 'Розклад куратора · доступний офлайн'
                                : 'Збережений розклад · доступний офлайн',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 10.5,
                              color: Color(0xFFA6B0C3),
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ],
                    ),
                  ),
                if (featuredLesson != null) _buildFeaturedCard(featuredLesson),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 2, 12, 4),
                  child: Row(
                    children: [
                      _buildDarkPillButton(
                        icon: Icons.today_outlined,
                        label: 'Сьогодні',
                        goldIcon: false,
                        onTap: () {
                          setState(() {
                            _showAllDates = false;
                            _selectedDate = todayStr;
                          });
                          _persistSelectedDate();
                        },
                      ),
                      const SizedBox(width: 8),
                      GestureDetector(
                        onTap: () =>
                            setState(() => _showAllDates = !_showAllDates),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: _showAllDates
                                ? const Color(0xFF2E2818)
                                : _kChipBg,
                            borderRadius: BorderRadius.circular(22),
                            border: Border.all(
                              color:
                                  _showAllDates ? _kGoldLight : _kBorderColor,
                            ),
                          ),
                          child: Text(
                            'Усі дні',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color:
                                  _showAllDates ? _kGoldText : Colors.white,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: _pickDate,
                        borderRadius: BorderRadius.circular(18),
                        child: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: _kChipBg,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: _kBorderColor),
                          ),
                          child: const Icon(
                            Icons.calendar_month,
                            size: 18,
                            color: _kGoldLight,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (!_showAllDates && dates.isNotEmpty)
                  SizedBox(
                    height: 44,
                    child: ListView.separated(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 4,
                      ),
                      scrollDirection: Axis.horizontal,
                      itemCount: dates.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (context, idx) {
                        final d = dates[idx];
                        final selected = d == activeDate;
                        return GestureDetector(
                          onTap: () {
                            setState(() {
                              _showAllDates = false;
                              _selectedDate = d;
                            });
                            _persistSelectedDate();
                          },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 160),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 7,
                            ),
                            decoration: BoxDecoration(
                              gradient: selected
                                  ? const LinearGradient(
                                      colors: [_kGoldLight, _kGoldDark],
                                      begin: Alignment.centerLeft,
                                      end: Alignment.centerRight,
                                    )
                                  : null,
                              color: selected ? null : _kChipBg,
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(
                                color: selected ? _kGoldLight : _kBorderColor,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (selected) ...[
                                  const Icon(
                                    Icons.check,
                                    size: 15,
                                    color: Color(0xFF1A1400),
                                  ),
                                  const SizedBox(width: 5),
                                ],
                                Text(
                                  d == todayStr ? '$d (сьогодні)' : d,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: selected
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: selected
                                        ? const Color(0xFF1A1400)
                                        : Colors.white,
                                  ),
                                ),
                              ],
                            ),
                          ),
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
                                          const Icon(Icons.event_available,
                                              size: 48),
                                          const SizedBox(height: 12),
                                          Text(
                                            _source == ScheduleSource.manual
                                                ? 'Цього дня ($activeDate) куратор не надавав пар.'
                                                : _source ==
                                                        ScheduleSource.portal
                                                    ? 'Цього дня ($activeDate) на сайті пар немає.'
                                                    : 'Цього дня ($activeDate) ви вільні.',
                                            style: const TextStyle(
                                              fontSize: 16,
                                              fontWeight: FontWeight.w600,
                                            ),
                                            textAlign: TextAlign.center,
                                          ),
                                          const SizedBox(height: 12),
                                          // When a single-source filter is
                                          // empty for this day, offer a quick
                                          // jump to "Усі" — the other source
                                          // may have the pair. In "Усі" the day
                                          // is genuinely free, so offer the
                                          // all-dates view instead.
                                          if (_source !=
                                              ScheduleSource.all)
                                            OutlinedButton(
                                              onPressed: () => _changeSource(
                                                  ScheduleSource.all),
                                              child: const Text(
                                                  'Подивитись у «Усі»'),
                                            )
                                          else
                                            OutlinedButton(
                                              onPressed: () => setState(
                                                  () => _showAllDates = true),
                                              child: const Text(
                                                  'Показати всі дні'),
                                            ),
                                        ],
                                      ),
                                    ),
                                  )
                                : ListView.builder(
                                    padding: const EdgeInsets.fromLTRB(
                                        12, 6, 12, 16),
                                    itemCount: visibleLessons.length,
                                    itemBuilder: (context, index) {
                                      final item = visibleLessons[index];
                                      final zoomCfg = _getZoomConfig(item);
                                      final lessonCompleted =
                                          _liveStatusText(item) == 'Завершено';
                                      final noteKey = buildNoteKey(item);
                                      final note = _lessonNotes[noteKey];
                                      final homework = _lessonHomework[noteKey];
                                      final materialsCount =
                                          (_subjectMaterials[
                                                      _materialSubjectKey(item)] ??
                                                  const [])
                                              .length;

                                      final metaParts = <String>[
                                        item.date,
                                        '${item.lessonNumber} пара (${item.timeStart}–${item.timeEnd})',
                                        if (item.lessonType != null &&
                                            item.lessonType!.trim().isNotEmpty)
                                          item.lessonType!.trim(),
                                        if (item.room != null &&
                                            item.room!.trim().isNotEmpty)
                                          item.room!.trim(),
                                        if (displayTeacher(item.teacher) != null)
                                          displayTeacher(item.teacher)!,
                                      ];

                                      final gapWidget =
                                          _buildGapWidget(visibleLessons, index);

                                      return Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          if (gapWidget != null) gapWidget,
                                          Container(
                                            margin: const EdgeInsets.only(
                                                bottom: 10),
                                            decoration: BoxDecoration(
                                              color: _kCardBg,
                                              borderRadius:
                                                  BorderRadius.circular(18),
                                              border: Border.all(
                                                  color: _kBorderColor),
                                            ),
                                            padding: const EdgeInsets.fromLTRB(
                                                14, 12, 14, 12),
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    Expanded(
                                                      child: Text(
                                                        item.subject,
                                                        style: const TextStyle(
                                                          fontSize: 17,
                                                          fontWeight:
                                                              FontWeight.w700,
                                                          color: Colors.white,
                                                        ),
                                                      ),
                                                    ),
                                                    // In "Усі" mode every card
                                                    // is badged with its source
                                                    // (Сайт / Куратор / замінено)
                                                    // so mixed-source days read
                                                    // clearly. Hidden in
                                                    // single-source modes.
                                                    if (_source ==
                                                        ScheduleSource.all) ...[
                                                      const SizedBox(width: 8),
                                                      SourceBadge(
                                                        source: item.source,
                                                        overridden:
                                                            item.overridden,
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                                const SizedBox(height: 4),
                                                Text(
                                                  metaParts.join(' • '),
                                                  style: const TextStyle(
                                                    fontSize: 12.5,
                                                    color: Color(0xFFB5BFCF),
                                                  ),
                                                ),
                                                if (_buildMeetingLinkWidget(item)
                                                    case final Widget
                                                        linkWidget)
                                                  linkWidget,
                                                const SizedBox(height: 6),
                                                Row(
                                                  children: [
                                                    const Icon(
                                                      Icons.bolt,
                                                      size: 16,
                                                      color: _kGoldLight,
                                                    ),
                                                    const SizedBox(width: 4),
                                                    Text(
                                                      _liveStatusText(item),
                                                      style: const TextStyle(
                                                        fontSize: 13,
                                                        fontWeight:
                                                            FontWeight.w600,
                                                        color: Colors.white,
                                                      ),
                                                    ),
                                                  ],
                                                ),
                                                const SizedBox(height: 8),
                                                InkWell(
                                                  onTap: () =>
                                                      _showNoteAndHomeworkDialog(
                                                          item),
                                                  borderRadius:
                                                      BorderRadius.circular(20),
                                                  child: Container(
                                                    width: double.infinity,
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                      horizontal: 12,
                                                      vertical: 7,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      gradient: LinearGradient(
                                                        colors: [
                                                          const Color(0xFF4F4222)
                                                              .withOpacity(0.75),
                                                          const Color(0xFF28241C),
                                                        ],
                                                      ),
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                              20),
                                                      border: Border.all(
                                                        color: _kGoldLight
                                                            .withOpacity(0.55),
                                                      ),
                                                    ),
                                                    child: Row(
                                                      children: [
                                                        const Icon(
                                                          Icons
                                                              .edit_note_rounded,
                                                          size: 17,
                                                          color: _kGoldLight,
                                                        ),
                                                        const SizedBox(width: 6),
                                                        Expanded(
                                                          child: Text(
                                                            homework != null &&
                                                                    homework
                                                                        .isNotEmpty
                                                                ? 'Завдання: $homework'
                                                                : 'Додати завдання / дедлайн...',
                                                            maxLines: 1,
                                                            overflow:
                                                                TextOverflow
                                                                    .ellipsis,
                                                            style: TextStyle(
                                                              fontSize: 12.5,
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w600,
                                                              color: homework !=
                                                                          null &&
                                                                      homework
                                                                          .isNotEmpty
                                                                  ? Colors.white
                                                                  : Colors
                                                                      .white70,
                                                            ),
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                ),
                                                if (zoomCfg != null &&
                                                    zoomCfg.mode ==
                                                        'credentials') ...[
                                                  const SizedBox(height: 8),
                                                  Wrap(
                                                    spacing: 6,
                                                    runSpacing: 4,
                                                    children: [
                                                      if ((zoomCfg.meetingCode ??
                                                              '')
                                                          .isNotEmpty)
                                                        ActionChip(
                                                          visualDensity:
                                                              VisualDensity
                                                                  .compact,
                                                          avatar: const Icon(
                                                              Icons.copy,
                                                              size: 14),
                                                          label: Text(
                                                              'Код: ${zoomCfg.meetingCode}'),
                                                          onPressed: () =>
                                                              _copyText(
                                                            'Код конференції',
                                                            zoomCfg
                                                                .meetingCode!,
                                                          ),
                                                        ),
                                                      if ((zoomCfg.password ??
                                                              '')
                                                          .isNotEmpty)
                                                        ActionChip(
                                                          visualDensity:
                                                              VisualDensity
                                                                  .compact,
                                                          avatar: const Icon(
                                                              Icons.copy,
                                                              size: 14),
                                                          label: Text(
                                                              'Пароль: ${zoomCfg.password}'),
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
                                                  const SizedBox(height: 8),
                                                  Container(
                                                    width: double.infinity,
                                                    padding: const EdgeInsets
                                                        .symmetric(
                                                      horizontal: 10,
                                                      vertical: 7,
                                                    ),
                                                    decoration: BoxDecoration(
                                                      color: _kChipBg,
                                                      borderRadius:
                                                          BorderRadius.circular(
                                                              10),
                                                      border: Border.all(
                                                          color: _kBorderColor),
                                                    ),
                                                    child: Text(
                                                      'Нотатка: $note',
                                                      style: const TextStyle(
                                                        fontSize: 12.5,
                                                        color: Colors.white70,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                                const SizedBox(height: 10),
                                                Row(
                                                  children: [
                                                    Expanded(
                                                      child: _buildGoldGradientButton(
                                                        icon: lessonCompleted
                                                            ? Icons.folder_outlined
                                                            : Icons.videocam,
                                                        label: lessonCompleted
                                                            ? 'Матеріали'
                                                            : 'Відкрити Zoom',
                                                        horizontalPadding: 12,
                                                        verticalPadding: 8,
                                                        onTap: () {
                                                          if (lessonCompleted) {
                                                            _showMaterialsSheet(item);
                                                          } else if (zoomCfg != null) {
                                                            _launchZoom(zoomCfg);
                                                          } else {
                                                            _showZoomDialog(item);
                                                          }
                                                        },
                                                      ),
                                                    ),
                                                    const SizedBox(width: 8),
                                                    PopupMenuButton<String>(
                                                      tooltip: 'Додаткові дії',
                                                      icon: const Icon(
                                                        Icons.more_horiz,
                                                        color: Colors.white70,
                                                      ),
                                                      onSelected: (value) {
                                                        if (value == 'zoom')
                                                          _showZoomDialog(item);
                                                        if (value == 'note')
                                                          _showNoteAndHomeworkDialog(item);
                                                        if (value == 'ai')
                                                          _showAiAssistantSheet(item);
                                                        if (value == 'materials')
                                                          _showMaterialsSheet(item);
                                                      },
                                                      itemBuilder: (context) => [
                                                        const PopupMenuItem(
                                                          value: 'zoom',
                                                          child: Text('Змінити посилання Zoom'),
                                                        ),
                                                        const PopupMenuItem(
                                                          value: 'note',
                                                          child: Text('Нотатка та завдання'),
                                                        ),
                                                        PopupMenuItem(
                                                          value: 'materials',
                                                          child: Text(materialsCount > 0
                                                              ? 'Матеріали ($materialsCount)'
                                                              : 'Матеріали'),
                                                        ),
                                                        const PopupMenuItem(
                                                          value: 'ai',
                                                          child: Text('AI-Асистент'),
                                                        ),
                                                      ],
                                                    ),
                                                  ],
                                                ),
                                              ],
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
    );
  }
}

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
  late List<String> _groups = widget.groups;

  @override
  Widget build(BuildContext context) {
    final visible = filterGroups(_groups, _query);
    return SafeArea(
      child: Padding(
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
                                child: CircularProgressIndicator(strokeWidth: 2),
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

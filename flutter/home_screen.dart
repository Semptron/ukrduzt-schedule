/// Спрощений головний екран — «Зараз / Далі» Hero-картка за моделлю застосунку.
///
/// Показує одну найактуальнішу подію: поточну пару (з прогрес-баром до кінця)
/// або найближчу наступну (зі зворотним відліком), або — коли сьогодні пар уже
/// немає — першу пару наступного навчального дня з кнопкою «Перейти до [дата]».
/// Під нею — стрічка сьогоднішніх пар з роздільниками «Вікно» між перервами
/// >45 хв і превʼю нотаток/ДЗ. Три дії: «Завантажити PDF», «Зайти на пару»,
/// «Поділитися сьогодні». Жорсткі дефолти доступності (мін. шрифт 18sp, мін.
/// тап-таргет 56dp) — без лабіринту налаштувань.
library home_screen;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'error_reporter.dart';
import 'lesson_ui_helpers.dart' show getZoomConfig, launchZoom;
import 'manual_upload_screen.dart' show ManualUploadScreen;
import 'schedule_screen.dart'
    show
        LessonModel,
        ZoomAccessConfig,
        buildNoteKey,
        displayTeacher,
        kHomeworkPrefsKey,
        kMeetingsPrefsKey,
        kNotesPrefsKey,
        kReminderLeadMinutesPrefsKey,
        kSelectedDatePrefsKey,
        kSelectedGroupPrefsKey,
        kyivNow,
        kyivToday;

// --- Жорсткі дефолти доступності (без налаштувань) -------------------------
const double kBodyText = 18;
const double kButtonText = 20;
const double kMinTapTarget = 56;
const Color _kGold = Color(0xFFD4AF37);

// Дзеркало schedule_screen._scheduleCacheKey — ключ, з якого екран розкладу
// читає кеш при старті та офлайн. **Тримати синхронно.**
const String _kScheduleCacheKeyPrefix = 'ukrduzt_schedule_cache_';

String _formatDdMmYyyy(DateTime dt) {
  final d = dt.day.toString().padLeft(2, '0');
  final m = dt.month.toString().padLeft(2, '0');
  return '$d.$m.${dt.year}';
}

DateTime? _parseDdMmYyyy(String raw) {
  final parts = raw.trim().split('.');
  if (parts.length != 3) return null;
  final d = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  final y = int.tryParse(parts[2]);
  if (d == null || m == null || y == null) return null;
  try {
    return DateTime(y, m, d);
  } catch (_) {
    return null;
  }
}

int _hhMmToMinutes(String s) {
  final parts = s.trim().split(':');
  if (parts.length != 2) return 0;
  final h = int.tryParse(parts[0]) ?? 0;
  final m = int.tryParse(parts[1]) ?? 0;
  return h * 60 + m;
}

String _weekdayUa(DateTime dt) {
  // DateTime.weekday: Monday=1 .. Sunday=7.
  const names = [
    '',
    'Понеділок',
    'Вівторок',
    'Середа',
    'Четвер',
    'П\'ятниця',
    'Субота',
    'Неділя',
  ];
  return names[dt.weekday];
}

String _pairWord(int n) {
  if (n % 10 == 1 && n != 11) return 'пара';
  if ([2, 3, 4].contains(n % 10) && !(n >= 12 && n <= 14)) return 'пари';
  return 'пар';
}

/// Тривалість людино-читабельно: «1 год 23 хв», «45 хв».
String _formatDuration(Duration d) {
  final total = d.inMinutes.clamp(0, 1 << 30);
  final h = total ~/ 60;
  final m = total % 60;
  if (h <= 0) return '$m хв';
  return '$h год $m хв';
}

class _NextDay {
  final DateTime date;
  final List<LessonModel> lessons;
  _NextDay(this.date, this.lessons);
}

/// Головний екран застосунку.
class HomeScreen extends StatefulWidget {
  final String apiBaseUrl;

  /// Перемкнути на вкладку «Розклад» (обрати групу / подивитись інший день).
  /// HomeScreen не керує навігацією сам — шелл передає цей колбек.
  final VoidCallback onOpenSchedule;

  const HomeScreen({
    super.key,
    required this.apiBaseUrl,
    required this.onOpenSchedule,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  String? _group;
  List<LessonModel> _lessons = [];
  Map<String, ZoomAccessConfig> _zoomConfigs = {};
  Map<String, String> _notes = {};
  Map<String, String> _homework = {};
  int _reminderMinutes = 5;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadAll();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Повернення з Telegram / розблокування телефону → перечитати кеш
    // (студент міг щойно завантажити PDF у «Додати файл»).
    if (state == AppLifecycleState.resumed) _loadAll();
  }

  Future<void> _loadAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final group = prefs.getString(kSelectedGroupPrefsKey);
      final zoomRaw = prefs.getString(kMeetingsPrefsKey);
      final notesRaw = prefs.getString(kNotesPrefsKey);
      final hwRaw = prefs.getString(kHomeworkPrefsKey);
      final reminderStr = prefs.getString(kReminderLeadMinutesPrefsKey);

      Map<String, ZoomAccessConfig> zoom = {};
      if (zoomRaw != null && zoomRaw.isNotEmpty) {
        try {
          final decoded = jsonDecode(zoomRaw) as Map<String, dynamic>;
          zoom = decoded.map(
            (k, v) => MapEntry(
              k,
              ZoomAccessConfig.fromJson(v as Map<String, dynamic>),
            ),
          );
        } catch (_) {}
      }

      Map<String, String> notes = {};
      if (notesRaw != null && notesRaw.isNotEmpty) {
        try {
          final decoded = jsonDecode(notesRaw) as Map<String, dynamic>;
          notes = decoded.map((k, v) => MapEntry(k, (v ?? '').toString()));
        } catch (_) {}
      }

      Map<String, String> hw = {};
      if (hwRaw != null && hwRaw.isNotEmpty) {
        try {
          final decoded = jsonDecode(hwRaw) as Map<String, dynamic>;
          hw = decoded.map((k, v) => MapEntry(k, (v ?? '').toString()));
        } catch (_) {}
      }

      List<LessonModel> lessons = [];
      final g = (group != null && group.isNotEmpty) ? group : null;
      if (g != null) {
        final raw = prefs.getString('$_kScheduleCacheKeyPrefix$g');
        if (raw != null && raw.isNotEmpty) {
          try {
            final list = jsonDecode(raw) as List<dynamic>;
            lessons = list
                .map((e) => LessonModel.fromJson(e as Map<String, dynamic>))
                .toList();
          } catch (_) {}
        }
      }

      if (!mounted) return;
      setState(() {
        _group = g;
        _lessons = lessons;
        _zoomConfigs = zoom;
        _notes = notes;
        _homework = hw;
        _reminderMinutes = int.tryParse(reminderStr ?? '') ?? 5;
        _loading = false;
      });
    } catch (e, st) {
      debugPrint('_loadAll failed: $e');
      await reportException(
        e,
        stackTrace: st,
        hints: {'where': 'loadHomeState'},
      );
      if (mounted) setState(() => _loading = false);
    }
  }

  // --- сьогодні / Hero-логіка ---------------------------------------------
  List<LessonModel> get _todayLessons {
    final today = _formatDdMmYyyy(kyivToday());
    final list = _lessons.where((l) => l.date == today).toList();
    list.sort((a, b) => a.lessonNumber.compareTo(b.lessonNumber));
    return list;
  }

  DateTime _lessonStartDt(LessonModel l) {
    final t = kyivToday();
    final min = _hhMmToMinutes(l.timeStart);
    return DateTime(t.year, t.month, t.day, min ~/ 60, min % 60);
  }

  DateTime _lessonEndDt(LessonModel l) {
    final t = kyivToday();
    final min = _hhMmToMinutes(l.timeEnd);
    return DateTime(t.year, t.month, t.day, min ~/ 60, min % 60);
  }

  /// Поточна (йдеться) або найближча наступна пара сьогодні. null, якщо усі
  /// сьогоднішні пари вже минули (або їх немає).
  LessonModel? _featuredToday(List<LessonModel> today) {
    final now = kyivNow();
    for (final l in today) {
      final s = _lessonStartDt(l);
      final e = _lessonEndDt(l);
      if (!s.isAfter(now) && !e.isBefore(now)) return l; // live
    }
    for (final l in today) {
      if (_lessonStartDt(l).isAfter(now)) return l; // next
    }
    return null;
  }

  bool _isLive(LessonModel l) {
    final now = kyivNow();
    final s = _lessonStartDt(l);
    final e = _lessonEndDt(l);
    return !s.isAfter(now) && !e.isBefore(now);
  }

  _NextDay? _nextTeachingDay() {
    final today = kyivToday();
    final byDate = <String, List<LessonModel>>{};
    for (final l in _lessons) {
      if (l.date.isEmpty) continue;
      final d = _parseDdMmYyyy(l.date);
      if (d == null || !d.isAfter(today)) continue;
      byDate.putIfAbsent(l.date, () => []).add(l);
    }
    if (byDate.isEmpty) return null;
    final keys = byDate.keys.toList()
      ..sort((a, b) {
        final da = _parseDdMmYyyy(a);
        final db = _parseDdMmYyyy(b);
        if (da == null || db == null) return a.compareTo(b);
        return da.compareTo(db);
      });
    final firstDate = keys.first;
    final day = byDate[firstDate]!
      ..sort((a, b) => a.lessonNumber.compareTo(b.lessonNumber));
    final d = _parseDdMmYyyy(firstDate);
    if (d == null) return null;
    return _NextDay(d, day);
  }

  String? _homeworkFor(LessonModel l) {
    final v = _homework[buildNoteKey(l)];
    return (v != null && v.trim().isNotEmpty) ? v.trim() : null;
  }

  String? _noteFor(LessonModel l) {
    final v = _notes[buildNoteKey(l)];
    return (v != null && v.trim().isNotEmpty) ? v.trim() : null;
  }

  /// Перерва між попередньою і наступною парою в хвилинах.
  int? _gapMinutes(LessonModel prev, LessonModel next) {
    final pEnd = _hhMmToMinutes(prev.timeEnd);
    final nStart = _hhMmToMinutes(next.timeStart);
    return nStart - pEnd;
  }

  String _formatTodayForShare(List<LessonModel> day) {
    final buf = StringBuffer()
      ..writeln('📅 Розклад • $_group • ${_formatDdMmYyyy(kyivToday())}')
      ..writeln();
    for (final item in day) {
      final typeSuffix =
          (item.lessonType != null && item.lessonType!.trim().isNotEmpty)
              ? ' (${item.lessonType!.trim()})'
              : '';
      buf.writeln(
        '${item.lessonNumber} пара (${item.timeStart}–${item.timeEnd}) — ${item.subject}$typeSuffix',
      );
      final details = <String>[
        if (displayTeacher(item.teacher) != null)
          '👨‍🏫 ${displayTeacher(item.teacher)!}',
        if (item.room != null && item.room!.trim().isNotEmpty)
          '📍 ${item.room!.trim()}',
      ];
      if (details.isNotEmpty) buf.writeln(details.join(' • '));

      final cfg = getZoomConfig(item, _zoomConfigs);
      if (cfg != null) {
        if (cfg.mode == 'link' && (cfg.url ?? '').trim().isNotEmpty) {
          final raw = cfg.url!.trim();
          final norm = raw.startsWith('http://') || raw.startsWith('https://')
              ? raw
              : 'https://$raw';
          buf.writeln('🔗 Zoom: $norm');
        } else {
          final code = (cfg.meetingCode ?? '').replaceAll(RegExp(r'\s+'), '');
          final pwd = (cfg.password ?? '').trim();
          if (code.isNotEmpty) {
            final q = pwd.isNotEmpty ? '?pwd=${Uri.encodeComponent(pwd)}' : '';
            buf.writeln('🔗 Zoom: https://zoom.us/j/$code$q');
          }
          final cred = <String>[
            if ((cfg.meetingCode ?? '').trim().isNotEmpty)
              'ID: ${cfg.meetingCode!.trim()}',
            if (pwd.isNotEmpty) 'Пароль: $pwd',
          ];
          if (cred.isNotEmpty) buf.writeln('🔑 ${cred.join(' • ')}');
        }
      } else {
        buf.writeln('⚠ лінк ще не додано');
      }
      buf.writeln();
    }
    return buf.toString().trim();
  }

  Future<void> _shareToday(List<LessonModel> day) async {
    if (day.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Сьогодні пар немає')),
      );
      return;
    }
    try {
      await Share.share(_formatTodayForShare(day));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Не вдалося відкрити меню надсилання: $e')),
      );
    }
  }

  Future<void> _openManualUpload() async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ManualUploadScreen(apiBaseUrl: widget.apiBaseUrl),
      ),
    );
    await _loadAll();
  }

  /// Записати дату наступного навчального дня в prefs (schedule_screen може
  /// перечитати її) і перемкнути шелл на «Розклад».
  Future<void> _goToDate(DateTime d) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(kSelectedDatePrefsKey, _formatDdMmYyyy(d));
    } catch (_) {}
    widget.onOpenSchedule();
  }

  Future<void> _editReminder() async {
    final prefs = await SharedPreferences.getInstance();
    var value = _reminderMinutes;
    final result = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheet) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Нагадати про пару',
                      style: Theme.of(ctx).textTheme.titleMedium),
                  const SizedBox(height: 4),
                  Text(
                    'За скільки хвилин до початку показати сповіщення з кнопкою «Зайти на пару».',
                    style: Theme.of(ctx).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: Slider(
                          min: 0,
                          max: 30,
                          divisions: 6,
                          value: value.toDouble(),
                          onChanged: (v) => setSheet(() => value = v.round()),
                        ),
                      ),
                      SizedBox(
                        width: 56,
                        child: Text(
                          '$value хв',
                          textAlign: TextAlign.end,
                          style: const TextStyle(
                            fontSize: kBodyText,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    height: kMinTapTarget,
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: () => Navigator.pop(ctx, value),
                      child: const Text('Готово',
                          style: TextStyle(fontSize: kButtonText)),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
    if (result != null && result != _reminderMinutes) {
      await prefs.setString(kReminderLeadMinutesPrefsKey, result.toString());
      if (!mounted) return;
      setState(() => _reminderMinutes = result);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final today = _todayLessons;
    final hasSchedule = _group != null && _lessons.isNotEmpty;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _group == null ? 'УкрДУЗТ' : 'УкрДУЗТ • $_group',
          style: const TextStyle(
            fontSize: kBodyText,
            fontWeight: FontWeight.w600,
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Завантажити PDF',
            iconSize: 28,
            icon: const Icon(Icons.upload_file_outlined),
            onPressed: _openManualUpload,
          ),
          IconButton(
            tooltip: 'Нагадування про пару',
            iconSize: 28,
            icon: const Icon(Icons.notifications_outlined),
            onPressed: _editReminder,
          ),
        ],
      ),
      body: SafeArea(
        child: !hasSchedule
            ? _emptyState()
            : ListView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                children: [
                  _todayHeader(today),
                  const SizedBox(height: 12),
                  _heroCard(today),
                  if (today.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    _shareButton(today),
                    const SizedBox(height: 24),
                    _remainingList(today),
                  ],
                ],
              ),
      ),
    );
  }

  // --- віджети -------------------------------------------------------------
  Widget _emptyState() {
    final noGroup = _group == null;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              noGroup ? Icons.school : Icons.picture_as_pdf,
              size: 64,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(height: 16),
            Text(
              noGroup ? 'Оберіть свою групу' : 'У вас ще немає розкладу',
              style: const TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w600,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              noGroup
                  ? 'Відкрийте вкладку «Розклад» і оберіть групу — тут з\'явиться ваша наступна пара.'
                  : 'Куратор скинув PDF у чат Telegram? Збережіть його на телефон і завантажте сюди.',
              style: const TextStyle(fontSize: kBodyText),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            SizedBox(
              height: 64,
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: noGroup ? widget.onOpenSchedule : _openManualUpload,
                icon: Icon(
                  noGroup ? Icons.calendar_today : Icons.upload_file,
                  size: 26,
                ),
                label: Text(
                  noGroup ? 'Відкрити Розклад' : 'Завантажити PDF',
                  style: const TextStyle(fontSize: kButtonText),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _todayHeader(List<LessonModel> today) {
    final now = kyivToday();
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _weekdayUa(now),
                style: const TextStyle(
                  fontSize: kBodyText,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                _formatDdMmYyyy(now),
                style: const TextStyle(fontSize: 16, color: Colors.white70),
              ),
            ],
          ),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (today.isNotEmpty)
              Text(
                '${today.length} ${_pairWord(today.length)}',
                style: const TextStyle(fontSize: kBodyText),
              ),
            TextButton.icon(
              onPressed: widget.onOpenSchedule,
              icon: const Icon(Icons.edit_calendar_outlined, size: 18),
              label: const Text('Змінити групу'),
              style: TextButton.styleFrom(
                minimumSize: const Size(48, 44),
                padding: const EdgeInsets.symmetric(horizontal: 8),
                tapTargetSize: MaterialTapTargetSize.padded,
              ),
            ),
          ],
        ),
      ],
    );
  }

  // --- Hero-картка «Зараз / Далі» -----------------------------------------
  Widget _heroCard(List<LessonModel> today) {
    final ft = _featuredToday(today);
    if (ft != null) {
      return _isLive(ft) ? _liveHero(ft) : _upcomingHero(ft);
    }
    final nd = _nextTeachingDay();
    if (nd != null) return _nextDayHero(nd);
    return _endedCard();
  }

  Widget _liveHero(LessonModel l) {
    final now = kyivNow();
    final start = _lessonStartDt(l);
    final end = _lessonEndDt(l);
    final totalMs = end.difference(start).inMilliseconds;
    double progress = 0;
    if (totalMs > 0) {
      progress =
          (now.difference(start).inMilliseconds / totalMs).clamp(0.0, 1.0);
    }
    final left = end.difference(now);
    final cfg = getZoomConfig(l, _zoomConfigs);
    final teacher = displayTeacher(l.teacher);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.fiber_manual_record, color: Colors.red, size: 12),
                SizedBox(width: 4),
                Text(
                  'ЙДЕ ЗАРАЗ',
                  style: TextStyle(
                    color: Colors.red,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              l.subject,
              style: const TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '${l.timeStart} — ${l.timeEnd} • залишилось ${_formatDuration(left)}',
              style: const TextStyle(fontSize: kBodyText, color: Colors.white70),
            ),
            if (teacher != null) ...[
              const SizedBox(height: 4),
              Text(teacher, style: const TextStyle(fontSize: kBodyText)),
            ],
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: progress,
                minHeight: 8,
                backgroundColor: Colors.white12,
                valueColor: const AlwaysStoppedAnimation<Color>(_kGold),
              ),
            ),
            if (_homeworkFor(l) != null || _noteFor(l) != null) ...[
              const SizedBox(height: 12),
              _notePreviewLine(l),
            ],
            const SizedBox(height: 20),
            _zoomButton(l, cfg),
          ],
        ),
      ),
    );
  }

  Widget _upcomingHero(LessonModel l) {
    final now = kyivNow();
    final start = _lessonStartDt(l);
    final until = start.difference(now);
    final cfg = getZoomConfig(l, _zoomConfigs);
    final teacher = displayTeacher(l.teacher);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'НАСТУПНА ПАРА',
              style: TextStyle(
                color: Theme.of(context).colorScheme.primary,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              l.subject,
              style: const TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '${l.timeStart} — ${l.timeEnd} • через ${_formatDuration(until)}',
              style: const TextStyle(fontSize: kBodyText, color: Colors.white70),
            ),
            if (teacher != null) ...[
              const SizedBox(height: 4),
              Text(teacher, style: const TextStyle(fontSize: kBodyText)),
            ],
            if (_homeworkFor(l) != null || _noteFor(l) != null) ...[
              const SizedBox(height: 12),
              _notePreviewLine(l),
            ],
            const SizedBox(height: 20),
            _zoomButton(l, cfg),
          ],
        ),
      ),
    );
  }

  Widget _nextDayHero(_NextDay nd) {
    final first = nd.lessons.first;
    final cfg = getZoomConfig(first, _zoomConfigs);
    final teacher = displayTeacher(first.teacher);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'НАСТУПНА ПАРА',
              style: TextStyle(
                color: Theme.of(context).colorScheme.primary,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${_weekdayUa(nd.date)}, ${_formatDdMmYyyy(nd.date)}',
              style: const TextStyle(fontSize: 16, color: Colors.white70),
            ),
            const SizedBox(height: 12),
            Text(
              first.subject,
              style: const TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '${first.timeStart} — ${first.timeEnd}'
              '${nd.lessons.length > 1 ? ' • ще ${nd.lessons.length - 1} ${_pairWord(nd.lessons.length - 1)} цього дня' : ''}',
              style: const TextStyle(fontSize: kBodyText, color: Colors.white70),
            ),
            if (teacher != null) ...[
              const SizedBox(height: 4),
              Text(teacher, style: const TextStyle(fontSize: kBodyText)),
            ],
            const SizedBox(height: 20),
            SizedBox(
              height: kMinTapTarget,
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => _goToDate(nd.date),
                icon: const Icon(Icons.event, size: 24),
                label: Text(
                  'Перейти до ${_formatDdMmYyyy(nd.date)}',
                  style: const TextStyle(fontSize: kButtonText),
                ),
              ),
            ),
            const SizedBox(height: 8),
            _zoomButton(first, cfg, secondary: true),
          ],
        ),
      ),
    );
  }

  Widget _endedCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            const Icon(
              Icons.check_circle_outline,
              size: 40,
              color: Colors.green,
            ),
            const SizedBox(height: 8),
            const Text(
              'Пари на сьогодні закінчились',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            const Text(
              'Наступних пар у розкладі немає — можливо, семестр завершився '
              'або треба оновити PDF.',
              style: TextStyle(fontSize: kBodyText, color: Colors.white70),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: kMinTapTarget,
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _openManualUpload,
                icon: const Icon(Icons.upload_file, size: 24),
                label: const Text(
                  'Завантажити свіжіший PDF',
                  style: TextStyle(fontSize: kButtonText),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Універсальна кнопка Zoom для Hero-картки. Якщо лінк є — «Зайти на пару»,
  /// інакше — «Додати Zoom-лінк» з підказкою перейти у «Розклад».
  Widget _zoomButton(LessonModel l, ZoomAccessConfig? cfg,
      {bool secondary = false}) {
    final has = cfg != null;
    final label = has ? 'Зайти на пару' : 'Додати Zoom-лінк';
    final icon = has ? Icons.videocam : Icons.add_link;
    if (secondary) {
      return SizedBox(
        height: kMinTapTarget,
        width: double.infinity,
        child: OutlinedButton.icon(
          onPressed: () {
            final c = cfg;
            if (c != null) {
              launchZoom(context, c);
            } else {
              widget.onOpenSchedule();
            }
          },
          icon: Icon(icon, size: 24),
          label: Text(label, style: const TextStyle(fontSize: kButtonText)),
        ),
      );
    }
    return SizedBox(
      height: kMinTapTarget,
      width: double.infinity,
      child: FilledButton.icon(
        onPressed: () {
          final c = cfg;
          if (c != null) {
            launchZoom(context, c);
          } else {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  'Zoom-лінк ще не додано. '
                  'Відкрийте «Розклад» → тапніть «Zoom» на парі.',
                ),
              ),
            );
            widget.onOpenSchedule();
          }
        },
        icon: Icon(icon, size: 24),
        label: Text(label, style: const TextStyle(fontSize: kButtonText)),
        style: FilledButton.styleFrom(
          backgroundColor: _kGold,
          foregroundColor: const Color(0xFF1A1400),
        ),
      ),
    );
  }

  Widget _notePreviewLine(LessonModel l) {
    final hw = _homeworkFor(l);
    final note = _noteFor(l);
    final text = hw ?? note;
    if (text == null) return const SizedBox.shrink();
    final isHw = hw != null;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          isHw ? Icons.assignment : Icons.sticky_note_2,
          size: 16,
          color: isHw ? Colors.amber : Colors.cyan,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            text,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14,
              color: isHw ? Colors.amber : Colors.cyan,
            ),
          ),
        ),
      ],
    );
  }

  Widget _shareButton(List<LessonModel> today) {
    return SizedBox(
      height: kMinTapTarget,
      width: double.infinity,
      child: OutlinedButton.icon(
        onPressed: () => _shareToday(today),
        icon: const Icon(Icons.send, size: 24),
        label: const Text(
          'Поділитися сьогодні',
          style: TextStyle(fontSize: kButtonText),
        ),
      ),
    );
  }

  Widget _remainingList(List<LessonModel> today) {
    final featured = _featuredToday(today);
    final rest = today.where((l) => l != featured).toList();
    if (rest.isEmpty) return const SizedBox.shrink();
    final children = <Widget>[];
    for (var i = 0; i < rest.length; i++) {
      if (i > 0) {
        final gap = _gapMinutes(rest[i - 1], rest[i]);
        if (gap != null && gap > 45) {
          children.add(_gapDivider(gap));
        }
      }
      children.add(_remainingTile(rest[i]));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Далі сьогодні',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w600,
            color: Colors.white70,
          ),
        ),
        const SizedBox(height: 8),
        ...children,
      ],
    );
  }

  Widget _gapDivider(int minutes) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          const Expanded(child: Divider(height: 1, color: Colors.white24)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Text(
              'Вікно • ${_formatDuration(Duration(minutes: minutes))}',
              style: const TextStyle(fontSize: 12, color: Colors.white38),
            ),
          ),
          const Expanded(child: Divider(height: 1, color: Colors.white24)),
        ],
      ),
    );
  }

  Widget _remainingTile(LessonModel l) {
    final cfg = getZoomConfig(l, _zoomConfigs);
    final hasNote = _homeworkFor(l) != null || _noteFor(l) != null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: InkWell(
        onTap: widget.onOpenSchedule,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  SizedBox(
                    width: 64,
                    child: Text(
                      l.timeStart,
                      style: const TextStyle(
                        fontSize: kBodyText,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      l.subject,
                      style: const TextStyle(fontSize: kBodyText),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Icon(
                    cfg != null ? Icons.videocam : Icons.link_off,
                    size: 20,
                    color: cfg != null ? _kGold : Colors.white38,
                  ),
                ],
              ),
              if (hasNote) ...[
                const SizedBox(height: 4),
                _notePreviewLine(l),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

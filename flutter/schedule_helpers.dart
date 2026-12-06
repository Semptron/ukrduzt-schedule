part of 'schedule_screen.dart';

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

/// Two [LessonModel]s refer to the same timetable slot (same day, pair, group).
/// Used to skip the hero/featured lesson in the day list so its live-status
/// chip and Zoom button aren't shown twice (once in the hero card, once again
/// as the first list item).
bool _isSameLesson(LessonModel a, LessonModel b) =>
    a.date.trim() == b.date.trim() &&
    a.lessonNumber == b.lessonNumber &&
    a.group.trim() == b.group.trim();


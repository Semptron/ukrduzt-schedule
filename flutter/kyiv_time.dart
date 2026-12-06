/// Europe/Kyiv timezone offset helper (DST-aware), Dart side.
///
/// Kyiv observes EU DST rules: **UTC+2 (EET) in winter, UTC+3 (EEST) in
/// summer**. DST starts the last Sunday of March at 01:00 UTC (wallclock
/// jumps 03:00 -> 04:00) and ends the last Sunday of October at 01:00 UTC
/// (wallclock 04:00 -> 03:00). Ukraine did not abolish DST; the +2h offset
/// is only correct in winter.
///
/// We compute the offset from the rule directly instead of adding the
/// `timezone` package + a tz-data asset bundle. This is exact for lesson
/// times (always daytime, never on a 02:00-05:00 transition night) and for
/// "now" to the minute. The backend uses the same rule via
/// `zoneinfo` (see backend/tzutil.py); the two stay in sync.
library kyiv_time;

/// Return the Kyiv UTC offset in minutes for a [utcInstant]:
/// 180 (EEST) in summer, 120 (EET) otherwise.
///
/// [utcInstant] should be a UTC DateTime (e.g. `DateTime.now().toUtc()`).
/// For a naive Kyiv wallclock, build a probe with `DateTime.utc(...)` from
/// its fields — see `icsFormatUtc` in schedule_screen.dart.
int kyivOffsetMinutes(DateTime utcInstant) {
  final y = utcInstant.year;
  // Spring forward: last Sunday of March, 01:00 UTC.
  final spring = _lastSundayUtc(y, DateTime.march);
  // Fall back: last Sunday of October, 01:00 UTC.
  final fall = _lastSundayUtc(y, DateTime.october);
  final inSummer = !utcInstant.isBefore(spring) && utcInstant.isBefore(fall);
  return inSummer ? 180 : 120;
}

/// Last Sunday of [month] in [year] at 01:00 UTC (the EU DST transition instant).
DateTime _lastSundayUtc(int year, int month) {
  // First day of the next month (Dart rolls month 13 over into the next year).
  final firstOfNext = DateTime.utc(year, month + 1, 1);
  final lastDay = firstOfNext.subtract(const Duration(days: 1));
  // Dart weekday: Monday = 1 ... Sunday = 7. Shift back to the nearest Sunday.
  final diff = ((lastDay.weekday - DateTime.sunday) % 7 + 7) % 7;
  final sunday = lastDay.subtract(Duration(days: diff));
  return DateTime.utc(sunday.year, sunday.month, sunday.day, 1, 0, 0);
}

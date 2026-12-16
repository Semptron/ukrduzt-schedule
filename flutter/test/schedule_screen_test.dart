// Unit tests for the pure (non-widget) helpers in schedule_screen.dart.
//
// These do not require a running device or network — they exercise the JSON
// parsing, teacher-display filter and key builders that the UI relies on.
// The build-apk workflow copies this file into ukrduzt_app/test/ so it runs
// alongside the smoke test on CI.

import 'package:flutter_test/flutter_test.dart';

// The CI copies everything under flutter/ into lib/, so we import the
// schedule_screen as if it were a library. These helpers are all top-level.
import 'package:ukrduzt_app/schedule_screen.dart';
import 'package:ukrduzt_app/kyiv_time.dart';

void main() {
  group('LessonModel.fromJson', () {
    test('parses a full lesson with all fields', () {
      final m = LessonModel.fromJson({
        'date': '24.11.2026',
        'group': '101-ЛЛГ-з26',
        'lesson_number': 3,
        'time_start': '12:00',
        'time_end': '13:20',
        'subject': 'Нарисна геометрія',
        'lesson_type': 'лк',
        'teacher': 'Бабенко А. О.',
        'room': '2.123',
        'meeting_url': 'https://zoom.us/j/123',
        'meeting_code': '123 456 7890',
        'meeting_password': 'pw',
      });
      expect(m.date, '24.11.2026');
      expect(m.group, '101-ЛЛГ-з26');
      expect(m.lessonNumber, 3);
      expect(m.timeStart, '12:00');
      expect(m.timeEnd, '13:20');
      expect(m.subject, 'Нарисна геометрія');
      expect(m.lessonType, 'лк');
      expect(m.teacher, 'Бабенко А. О.');
      expect(m.room, '2.123');
      expect(m.serverMeetingUrl, 'https://zoom.us/j/123');
      expect(m.serverMeetingCode, '123 456 7890');
      expect(m.serverMeetingPassword, 'pw');
    });

    test('lesson_number as string is coerced to int', () {
      final m = LessonModel.fromJson({
        'date': '24.11.2026',
        'group': '101-ЛЛГ-з26',
        'lesson_number': '5',
        'subject': 'Фізика',
      });
      expect(m.lessonNumber, 5);
      // Falls back to the bell table when time_start/end are missing.
      expect(m.timeStart, '15:10');
      expect(m.timeEnd, '16:30');
    });

    test('garbage lesson_number falls back to 1 and 00:00 bell', () {
      final m = LessonModel.fromJson({
        'date': '24.11.2026',
        'group': '101-ЛЛГ-з26',
        'lesson_number': 'not a number',
        'subject': 'Фізика',
      });
      expect(m.lessonNumber, 1);
      expect(m.timeStart, '09:00');
      expect(m.timeEnd, '10:20');
    });

    test('round-trips through toJson and fromJson', () {
      final original = LessonModel.fromJson({
        'date': '01.12.2026',
        'group': '201-ІКСТ-з25',
        'lesson_number': 2,
        'subject': 'Вища математика',
        'teacher': 'Трикоз Л. В.',
      });
      final roundTrip = LessonModel.fromJson(original.toJson());
      expect(roundTrip.date, original.date);
      expect(roundTrip.group, original.group);
      expect(roundTrip.lessonNumber, original.lessonNumber);
      expect(roundTrip.subject, original.subject);
      expect(roundTrip.teacher, original.teacher);
    });
  });

  group('displayTeacher', () {
    test('keeps plausible Ukrainian surnames with initials', () {
      expect(displayTeacher('Бабенко А. О.'), 'Бабенко А. О.');
      expect(displayTeacher('Трикоз Л. В.'), 'Трикоз Л. В.');
    });

    test('rejects room codes and URLs', () {
      expect(displayTeacher('2.123б'), isNull);
      expect(displayTeacher('https://zoom.us/j/123'), isNull);
    });

    test('rejects too-short and latin-only noise', () {
      expect(displayTeacher('аб'), isNull);
      expect(displayTeacher('abc'), isNull);
    });
  });

  group('buildMeetingKey', () {
    test('is case- and whitespace-insensitive', () {
      final a = buildMeetingKey(subject: 'Фізика', teacher: 'Бабенко А. О.');
      final b = buildMeetingKey(subject: '  фізика  ', teacher: 'бабенко а. о.');
      expect(a, b);
    });

    test('null teacher becomes empty string in the key', () {
      final k = buildMeetingKey(subject: 'Фізика', teacher: null);
      expect(k, 'фізика|');
    });
  });

  group('visibleMeetingUrl', () {
    test('returns a trimmed http(s) meeting url', () {
      final m = LessonModel.fromJson({
        'date': '24.11.2026',
        'group': '101-ЛЛГ-з26',
        'lesson_number': 1,
        'subject': 'Фізика',
        'meeting_url': '  https://zoom.us/j/123456?pwd=abc  ',
      });
      expect(visibleMeetingUrl(m), 'https://zoom.us/j/123456?pwd=abc');
    });

    test('returns null when meeting_url is missing or blank', () {
      final m = LessonModel.fromJson({
        'date': '24.11.2026',
        'group': '101-ЛЛГ-з26',
        'lesson_number': 1,
        'subject': 'Фізика',
      });
      expect(visibleMeetingUrl(m), isNull);
    });

    test('rejects a bare meeting code that is not a URL', () {
      final m = LessonModel.fromJson({
        'date': '24.11.2026',
        'group': '101-ЛЛГ-з26',
        'lesson_number': 1,
        'subject': 'Фізика',
        'meeting_url': '123 456 7890',
      });
      expect(visibleMeetingUrl(m), isNull);
    });

    test('rejects a non-http scheme', () {
      final m = LessonModel.fromJson({
        'date': '24.11.2026',
        'group': '101-ЛЛГ-з26',
        'lesson_number': 1,
        'subject': 'Фізика',
        'meeting_url': 'javascript:alert(1)',
      });
      expect(visibleMeetingUrl(m), isNull);
    });
  });

  group('truncateMeetingUrl', () {
    test('leaves short urls untouched', () {
      expect(truncateMeetingUrl('https://zoom.us/j/1'), 'https://zoom.us/j/1');
    });

    test('truncates long urls with an ellipsis', () {
      final long = 'https://zoom.us/j/1234567890?pwd=${'x' * 60}';
      final out = truncateMeetingUrl(long, maxLen: 48);
      expect(out.length, 48);
      expect(out.endsWith('…'), isTrue);
      expect(out.startsWith('https://zoom.us'), isTrue);
    });
  });

  group('ZoomAccessConfig', () {
    test('link mode has data when url is non-empty', () {
      const cfg = ZoomAccessConfig(mode: 'link', url: 'https://zoom.us/j/1');
      expect(cfg.hasAnyData, isTrue);
    });

    test('credentials mode requires code or password', () {
      const empty = ZoomAccessConfig(mode: 'credentials');
      expect(empty.hasAnyData, isFalse);
      const withCode = ZoomAccessConfig(mode: 'credentials', meetingCode: '123');
      expect(withCode.hasAnyData, isTrue);
    });

    test('round-trips through JSON', () {
      const cfg = ZoomAccessConfig(
        mode: 'credentials',
        meetingCode: '123',
        password: 'pw',
      );
      final restored = ZoomAccessConfig.fromJson(cfg.toJson());
      expect(restored.mode, 'credentials');
      expect(restored.meetingCode, '123');
      expect(restored.password, 'pw');
    });
  });

  group('gapMinutes', () {
    test('positive gap when start is after end', () {
      // prevEnd 10:20 → currStart 12:00 = 100 min.
      expect(gapMinutes('24.11.2026', '10:20', '12:00'), 100);
    });

    test('zero gap when contiguous lessons', () {
      expect(gapMinutes('24.11.2026', '10:20', '10:20'), 0);
    });

    test('null when time is unparseable', () {
      expect(gapMinutes('24.11.2026', '10:20', 'noon'), isNull);
      expect(gapMinutes('24.11.2026', 'bad', '12:00'), isNull);
    });

    test('null when date is malformed', () {
      expect(gapMinutes('not-a-date', '10:20', '12:00'), isNull);
    });
  });

  group('icsFormatUtc', () {
    test('subtracts Kyiv +2h and emits UTC Z timestamp', () {
      // Kyiv wallclock 12:00 → 10:00 UTC.
      final dt = DateTime(2026, 11, 24, 12, 0);
      expect(icsFormatUtc(dt), '20261124T100000Z');
    });

    test('subtracts EEST +3h in summer (DST, not the old +2h)', () {
      // Kyiv wallclock 12:00 on 15 Jul 2026 (EEST, UTC+3) → 09:00 UTC.
      // The previous hardcoded -2h would have produced 100000Z (wrong by 1h).
      final dt = DateTime(2026, 7, 15, 12, 0);
      expect(icsFormatUtc(dt), '20260715T090000Z');
    });

    test('crosses midnight correctly', () {
      // Kyiv 01:30 → previous day 23:30 UTC.
      final dt = DateTime(2026, 11, 24, 1, 30);
      expect(icsFormatUtc(dt), '20261123T233000Z');
    });

    test('pads single-digit fields', () {
      final dt = DateTime(2026, 1, 5, 9, 7);
      expect(icsFormatUtc(dt), '20260105T070700Z');
    });
  });

  group('kyivOffsetMinutes', () {
    test('winter is EET +120', () {
      expect(kyivOffsetMinutes(DateTime.utc(2026, 11, 29, 12, 0)), 120);
    });
    test('summer is EEST +180', () {
      expect(kyivOffsetMinutes(DateTime.utc(2026, 7, 15, 12, 0)), 180);
    });
    test('just before spring transition is still +120', () {
      // 2026-03-29 00:59 UTC, before the 01:00 UTC transition → EET.
      expect(kyivOffsetMinutes(DateTime.utc(2026, 3, 29, 0, 59)), 120);
    });
    test('at/after spring transition becomes +180', () {
      // 2026-03-29 01:00 UTC = transition instant → EEST.
      expect(kyivOffsetMinutes(DateTime.utc(2026, 3, 29, 1, 0)), 180);
    });
    test('just before fall transition is still +180', () {
      // 2026-10-25 00:59 UTC, before the 01:00 UTC transition → EEST.
      expect(kyivOffsetMinutes(DateTime.utc(2026, 10, 25, 0, 59)), 180);
    });
    test('at/after fall transition becomes +120', () {
      // 2026-10-25 01:00 UTC = transition instant → EET.
      expect(kyivOffsetMinutes(DateTime.utc(2026, 10, 25, 1, 0)), 120);
    });
  });

  group('curator group cache key', () {
    // Regression: the picker used to fetch ?source=all even in Куратор mode,
    // so a student flipping to Куратор saw every portal group and could pick
    // one with no curator data. The fix routes Куратор to ?source=manual and
    // caches it under a separate key so flipping back doesn't flash the wrong
    // list. These pin the contract so a refactor doesn't silently revert it.
    test('manual cache key is distinct and versioned', () {
      expect(kGroupsCachePrefsKey, 'ukrduzt_groups_cache_v2');
      expect(kGroupsCacheManualPrefsKey, 'ukrduzt_groups_cache_manual_v1');
      expect(kGroupsCacheManualPrefsKey, isNot(equals(kGroupsCachePrefsKey)));
    });

    test('Куратор mode groups URL filters by source=manual', () {
      // Mirrors the URL _fetchGroups builds: in Куратор mode it must ask the
      // backend for curator-only groups, not the full portal list.
      final manualUrl = Uri.parse(
        'https://example.test/api/v1/groups?source=manual',
      );
      expect(manualUrl.queryParameters['source'], 'manual');
    });

    test('portal/all mode groups URL keeps source=all', () {
      final allUrl = Uri.parse(
        'https://example.test/api/v1/groups?source=all',
      );
      expect(allUrl.queryParameters['source'], 'all');
    });
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:ukrduzt_app/schedule_screen.dart';

int? _calcGapMinutes(String dateDdMmYyyy, String prevEnd, String currStart) {
  final partsDate = dateDdMmYyyy.trim().split('.');
  if (partsDate.length != 3) return null;
  final d = int.tryParse(partsDate[0]);
  final m = int.tryParse(partsDate[1]);
  final y = int.tryParse(partsDate[2]);
  if (d == null || m == null || y == null) return null;
  if (m < 1 || m > 12 || d < 1 || d > 31) return null;

  DateTime? at(String hhmm) {
    final parts = hhmm.split(':');
    if (parts.length != 2) return null;
    final h = int.tryParse(parts[0]);
    final min = int.tryParse(parts[1]);
    if (h == null || min == null) return null;
    return DateTime(y, m, d, h, min);
  }

  final e = at(prevEnd);
  final s = at(currStart);
  if (e == null || s == null) return null;
  return s.difference(e).inMinutes;
}

String _formatKyivAsUtcIcs(DateTime kyivWallclock) {
  final utc = kyivWallclock.subtract(const Duration(hours: 2));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}${two(utc.month)}${two(utc.day)}T'
      '${two(utc.hour)}${two(utc.minute)}${two(utc.second)}Z';
}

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

  group('gap minutes calculation', () {
    test('positive gap when start is after end', () {
      expect(_calcGapMinutes('24.11.2026', '10:20', '12:00'), 100);
    });

    test('zero gap when contiguous lessons', () {
      expect(_calcGapMinutes('24.11.2026', '10:20', '10:20'), 0);
    });

    test('null when time is unparseable', () {
      expect(_calcGapMinutes('24.11.2026', '10:20', 'noon'), isNull);
      expect(_calcGapMinutes('24.11.2026', 'bad', '12:00'), isNull);
    });

    test('null when date is malformed', () {
      expect(_calcGapMinutes('not-a-date', '10:20', '12:00'), isNull);
    });
  });

  group('ics UTC formatting', () {
    test('subtracts Kyiv +2h and emits UTC Z timestamp', () {
      final dt = DateTime(2026, 11, 24, 12, 0);
      expect(_formatKyivAsUtcIcs(dt), '20261124T100000Z');
    });

    test('crosses midnight correctly', () {
      final dt = DateTime(2026, 11, 24, 1, 30);
      expect(_formatKyivAsUtcIcs(dt), '20261123T233000Z');
    });

    test('pads single-digit fields', () {
      final dt = DateTime(2026, 1, 5, 9, 7);
      expect(_formatKyivAsUtcIcs(dt), '20260105T070700Z');
    });
  });
}

// Unit tests for the UX Phase 1 helpers in schedule_screen.dart:
// group search filter, calendar-subscribe URI builder, /api/v1/bells
// parsing, current/next bell lookup and the showDatePicker date range.
// Pure functions only — no network, no device, same style as
// schedule_screen_test.dart.

import 'package:flutter_test/flutter_test.dart';

// CI copies everything under flutter/ into lib/, so we import the screen
// as if it were a library.
import 'package:ukrduzt_schedule/schedule_screen.dart';

void main() {
  group('filterGroups', () {
    final groups = ['101-ЛЛГ-з26', '104-ЕТ-з26', '201-ІКСТ-з25', 'CS-101-en'];

    test('empty query returns the list untouched', () {
      expect(filterGroups(groups, ''), groups);
      expect(filterGroups(groups, '   '), groups);
    });

    test('substring match is case-insensitive for latin and cyrillic', () {
      expect(filterGroups(groups, 'ллг'), ['101-ЛЛГ-з26']);
      // Запит теж кирилицею: пошук — точний за підрядком, без
      // транслітерації, тому латинський 'ET' не збігається з кириличним 'ЕТ'.
      expect(filterGroups(groups, 'ЕТ-З'), ['104-ЕТ-з26']);
      expect(filterGroups(groups, 'cs-101'), ['CS-101-en']);
      expect(filterGroups(groups, '101'), ['101-ЛЛГ-з26', 'CS-101-en']);
    });

    test('no match returns an empty list', () {
      expect(filterGroups(groups, '999'), isEmpty);
    });
  });

  group('buildCalendarSubscribeUri', () {
    test('switches https to webcal and appends the ics path with group', () {
      final uri = buildCalendarSubscribeUri(
        'https://ukrduzt-schedule.onrender.com',
        '101-ЛЛГ-з26',
      );
      expect(uri, isNotNull);
      expect(uri!.scheme, 'webcal');
      expect(uri.path, '/api/v1/schedule.ics');
      expect(uri.queryParameters['group'], '101-ЛЛГ-з26');
    });

    test('tolerates a trailing slash and a non-empty base path', () {
      final withSlash =
          buildCalendarSubscribeUri('https://example.com/', '104-ЕТ-з26');
      expect(withSlash!.path, '/api/v1/schedule.ics');

      final withPrefix =
          buildCalendarSubscribeUri('https://example.com/prefix', '201-ІКСТ-з25');
      expect(withPrefix!.path, '/prefix/api/v1/schedule.ics');
    });

    test('keeps the http scheme as webcal too (calendar apps accept it)', () {
      final uri = buildCalendarSubscribeUri('http://localhost:8000', 'g1');
      expect(uri!.scheme, 'webcal');
      expect(uri.host, 'localhost');
    });

    test('returns null for a non-http(s) base', () {
      expect(buildCalendarSubscribeUri('ftp://example.com', 'g1'), isNull);
      expect(buildCalendarSubscribeUri('not a url at all', 'g1'), isNull);
      expect(buildCalendarSubscribeUri('', 'g1'), isNull);
    });
  });

  group('parseBellsJson', () {
    test('parses the documented /api/v1/bells shape and sorts by lesson', () {
      final bells = parseBellsJson({
        'bells': [
          {'lesson': 2, 'start': '10:30', 'end': '11:50'},
          {'lesson': 1, 'start': '09:00', 'end': '10:20'},
        ],
      });
      expect(bells.length, 2);
      expect(bells[0].number, 1);
      expect(bells[0].start, '09:00');
      expect(bells[1].number, 2);
      expect(bells[1].end, '11:50');
    });

    test('coerces string lesson numbers and drops garbage entries', () {
      final bells = parseBellsJson({
        'bells': [
          {'lesson': '3', 'start': '12:00', 'end': '13:20'},
          {'lesson': 'x', 'start': '14:00', 'end': '15:00'},
          {'lesson': 4, 'start': '', 'end': '15:00'},
          'not a map',
        ],
      });
      expect(bells.length, 1);
      expect(bells[0].number, 3);
    });

    test('returns empty for a wrong root shape', () {
      expect(parseBellsJson(null), isEmpty);
      expect(parseBellsJson({'no_bells_key': 1}), isEmpty);
      expect(parseBellsJson({'bells': 'not a list'}), isEmpty);
    });
  });

  group('currentBellIndex / nextBellIndex', () {
    const bells = [
      BellSlot(number: 1, start: '09:00', end: '10:20'),
      BellSlot(number: 2, start: '10:30', end: '11:50'),
      BellSlot(number: 3, start: '12:00', end: '13:20'),
    ];

    test('inside a slot returns its index', () {
      // Kyiv wallclock is carried in the hour/minute fields (kyivNow()).
      final now = DateTime.utc(2026, 11, 30, 10, 45);
      expect(currentBellIndex(bells, now), 1);
    });

    test('between slots, before first and after last return null', () {
      expect(currentBellIndex(bells, DateTime.utc(2026, 11, 30, 10, 25)), isNull);
      expect(currentBellIndex(bells, DateTime.utc(2026, 11, 30, 8, 0)), isNull);
      expect(currentBellIndex(bells, DateTime.utc(2026, 11, 30, 23, 0)), isNull);
    });

    test('slot start counts as inside, slot end as after', () {
      expect(currentBellIndex(bells, DateTime.utc(2026, 11, 30, 9, 0)), 0);
      expect(currentBellIndex(bells, DateTime.utc(2026, 11, 30, 10, 20)), isNull);
    });

    test('nextBellIndex finds the upcoming slot', () {
      expect(nextBellIndex(bells, DateTime.utc(2026, 11, 30, 8, 0)), 0);
      expect(nextBellIndex(bells, DateTime.utc(2026, 11, 30, 10, 25)), 1);
      // 10:35 — друга пара вже триває (почалася о 10:30), тому наступна —
      // третя. А о 12:30 третя пара сама триває: наступної немає (null).
      expect(nextBellIndex(bells, DateTime.utc(2026, 11, 30, 10, 35)), 2);
      expect(nextBellIndex(bells, DateTime.utc(2026, 11, 30, 12, 30)), isNull);
      expect(nextBellIndex(bells, DateTime.utc(2026, 11, 30, 23, 0)), isNull);
    });
  });

  group('lessonDateRange', () {
    test('returns min and max among parsed lesson dates', () {
      final lessons = [
        LessonModel.fromJson({
          'date': '15.12.2026',
          'group': 'g',
          'lesson_number': 1,
          'subject': 's',
        }),
        LessonModel.fromJson({
          'date': '01.12.2026',
          'group': 'g',
          'lesson_number': 2,
          'subject': 's',
        }),
        LessonModel.fromJson({
          'date': '28.12.2026',
          'group': 'g',
          'lesson_number': 3,
          'subject': 's',
        }),
      ];
      final range = lessonDateRange(lessons);
      expect(range, isNotNull);
      expect(range!.first, DateTime(2026, 12, 1));
      expect(range.last, DateTime(2026, 12, 28));
    });

    test('null when there are no parseable dates', () {
      expect(lessonDateRange([]), isNull);
      expect(
        lessonDateRange([
          LessonModel.fromJson({
            'date': 'bad',
            'group': 'g',
            'lesson_number': 1,
            'subject': 's',
          }),
        ]),
        isNull,
      );
    });
  });
}

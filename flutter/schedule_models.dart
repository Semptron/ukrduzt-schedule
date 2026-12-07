part of 'schedule_screen.dart';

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


// Local "за N хв до пари" reminders via flutter_local_notifications.
//
// DESIGN
// - A standalone service so the screen stays a pure widget: the screen calls
//   ReminderService.instance.scheduleDay(lessons, leadMinutes) on refresh and
//   cancelAll() on source switch.
// - Notifications are scheduled in the Europe/Kyiv zone (TZ.DateTime) so a
//   student abroad with a device in another timezone still gets the reminder
//   at the right Kyiv wallclock moment.
// - Lesson times from schedule_screen come as "Kyiv wallclock tagged UTC"
//   (see _parseLessonDateTime fix). We convert to a real Europe/Kyiv
//   TZDateTime directly from the wallclock fields — the tz database applies
//   DST (UTC+2 winter / UTC+3 summer). A fixed +2h would be wrong in summer.
// - Android 13+ requires SCHEDULE_EXACT_ALARM + POST_NOTIFICATIONS. We request
//   POST_NOTIFICATIONS at first enable; exact alarms are granted by the
//   manifest (see AndroidManifest snippet below). On older Android / iOS the
//   permission calls are no-ops or handled by the OS prompt.
//
// AndroidManifest additions (apply in flutter app's AndroidManifest.xml):
//   <uses-permission android:name="android.permission.POST_NOTIFICATIONS"/>
//   <uses-permission android:name="android.permission.SCHEDULE_EXACT_ALARM"
//                    android:maxSdkVersion="32"/>
//   <uses-permission android:name="android.permission.USE_EXACT_ALARM"/>
//   <receiver android:exported="false"
//     android:name="com.dexterous.flutterlocalnotifications.ScheduledNotificationReceiver" />

import 'dart:async';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;
import 'kyiv_time.dart';

class ReminderService {
  ReminderService._();
  static final ReminderService instance = ReminderService._();

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  bool _initialized = false;

  Future<void> init() async {
    if (_initialized) return;
    tz_data.initializeTimeZones();
    // Ensure Europe/Kyiv is known (present in latest_all). Fallback to UTC if
    // somehow missing — better a slightly-off reminder than a crash.
    try {
      tz.getLocation('Europe/Kyiv');
    } catch (_) {
      // ignore; getLocation throws if not found — we fall back below.
    }
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosInit = DarwinInitializationSettings(
      requestAlertPermission: true,
      requestBadgePermission: true,
      requestSoundPermission: true,
    );
    await _plugin.initialize(
      const InitializationSettings(android: androidInit, iOS: iosInit),
    );
    _initialized = true;
  }

  /// Requests POST_NOTIFICATIONS on Android 13+; on iOS asks the user once.
  /// Returns true if notifications may be shown (granted or pre-Android 13).
  Future<bool> requestPermissions() async {
    if (!_initialized) await init();
    final android = _plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    if (android != null) {
      final granted = await android.requestNotificationsPermission();
      return granted ?? true;
    }
    final ios = _plugin.resolvePlatformSpecificImplementation<
        IOSFlutterLocalNotificationsPlugin>();
    if (ios != null) {
      final granted = await ios.requestPermissions(
        alert: true,
        badge: true,
        sound: true,
      );
      return granted ?? false;
    }
    return true;
  }

  /// Converts a "Kyiv wallclock tagged UTC" DateTime (as produced by
  /// _parseLessonDateTime) into a real Europe/Kyiv TZDateTime.
  tz.TZDateTime _kyivMoment(DateTime kyivWallclockUtcTagged) {
    try {
      final loc = tz.getLocation('Europe/Kyiv');
      // Build the Kyiv-local datetime straight from the wallclock fields.
      // The tz database resolves the correct DST offset (UTC+2 / UTC+3) for
      // that wallclock — no manual +2h subtraction, which would be wrong in
      // summer. Lesson times are daytime, never on a transition night.
      return tz.TZDateTime(
        loc,
        kyivWallclockUtcTagged.year,
        kyivWallclockUtcTagged.month,
        kyivWallclockUtcTagged.day,
        kyivWallclockUtcTagged.hour,
        kyivWallclockUtcTagged.minute,
      );
    } catch (_) {
      // Fallback if the tz database isn't loaded: use the DST-aware offset
      // from kyiv_time.dart to recover the real UTC instant, then tag UTC.
      final probe = DateTime.utc(
        kyivWallclockUtcTagged.year,
        kyivWallclockUtcTagged.month,
        kyivWallclockUtcTagged.day,
        kyivWallclockUtcTagged.hour,
        kyivWallclockUtcTagged.minute,
      );
      final realUtc =
          kyivWallclockUtcTagged.subtract(Duration(minutes: kyivOffsetMinutes(probe)));
      return tz.TZDateTime.utc(
        realUtc.year,
        realUtc.month,
        realUtc.day,
        realUtc.hour,
        realUtc.minute,
      );
    }
  }

  /// Schedules a reminder [leadMinutes] before [lessonStart], with title/body
  /// describing the lesson. [id] must be stable per lesson so reschedules
  /// replace, not stack.
  Future<void> scheduleOne({
    required int id,
    required DateTime lessonStart,
    required DateTime lessonEnd,
    required String subject,
    required String lessonNumber,
    String? room,
    String? teacher,
    required int leadMinutes,
  }) async {
    if (!_initialized) await init();
    final startK = _kyivMoment(lessonStart);
    final fireAt = startK.subtract(Duration(minutes: leadMinutes));
    // Don't schedule in the past.
    final now = tz.TZDateTime.now(startK.location);
    if (!fireAt.isAfter(now)) return;

    final roomPart = (room ?? '').trim().isNotEmpty ? ', ${room!.trim()}' : '';
    final teacherPart = (teacher ?? '').trim().isNotEmpty
        ? ' • ${(teacher!).trim()}'
        : '';
    await _plugin.zonedSchedule(
      id,
      'За $leadMinutes хв • $lessonNumber пара',
      '$subject$roomPart$teacherPart',
      fireAt,
      const NotificationDetails(
        android: AndroidNotificationDetails(
          'ukrduzt_lesson_reminder',
          'Нагадування про пару',
          channelDescription: 'Сповіщення за N хвилин до початку пари',
          importance: Importance.high,
          priority: Priority.high,
          icon: '@mipmap/ic_launcher',
        ),
        iOS: DarwinNotificationDetails(),
      ),
      androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
      uiLocalNotificationDateInterpretation:
          UILocalNotificationDateInterpretation.absoluteTime,
    );
  }

  Future<void> cancelAll() async {
    if (!_initialized) await init();
    await _plugin.cancelAll();
  }
}

/// Minimal lesson shape the reminder service needs. schedule_screen passes its
/// LessonModel fields into this so the service stays decoupled from the screen.
class ReminderLesson {
  final int id;
  final DateTime start;
  final DateTime end;
  final String subject;
  final String lessonNumber;
  final String? room;
  final String? teacher;
  const ReminderLesson({
    required this.id,
    required this.start,
    required this.end,
    required this.subject,
    required this.lessonNumber,
    this.room,
    this.teacher,
  });
}

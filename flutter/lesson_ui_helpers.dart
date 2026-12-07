/// Shared UI helpers for the schedule and teacher-search screens.
///
/// Extracted from `schedule_screen.dart` and `teacher_search_screen.dart` to
/// remove the copy-pasted Zoom-config resolution, URL launching, Zoom
/// launching, and clipboard logic that lived in both screens. Each screen
/// keeps a thin private wrapper that passes its `context` and `_zoomConfigs`
/// map through to these functions, so call sites are unchanged.
///
/// Pure helpers (`looksLikeTeacher`, `getZoomConfig`) take no `BuildContext`
/// and are safe to call from anywhere, including tests.
library lesson_ui_helpers;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api_config.dart';
import 'schedule_screen.dart'
    show LessonModel, ZoomAccessConfig, buildMeetingKey, kZoomAppUrl;

/// Resolve the Zoom access config for a lesson.
///
/// Prefers a user-saved override keyed by (subject, teacher); otherwise falls
/// back to whatever the server attached to the lesson (a meeting URL, or a
/// meeting code + password). Returns null when the lesson has no usable
/// access info.
ZoomAccessConfig? getZoomConfig(
  LessonModel lesson,
  Map<String, ZoomAccessConfig> overrides,
) {
  final key = buildMeetingKey(subject: lesson.subject, teacher: lesson.teacher);
  final local = overrides[key];
  if (local != null && local.hasAnyData) {
    return local;
  }
  if ((lesson.serverMeetingUrl ?? '').trim().isNotEmpty) {
    return ZoomAccessConfig(mode: 'link', url: lesson.serverMeetingUrl!.trim());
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

/// Open [url] in the external browser/app. Normalises a missing scheme to
/// `https://`. Shows a SnackBar when the OS has no app to handle the URL.
Future<void> openExternalUrl(BuildContext context, String url) async {
  final normalized = url.startsWith('http://') || url.startsWith('https://')
      ? url
      : 'https://$url';
  final uri = Uri.parse(normalized);
  if (!await launchUrl(uri, mode: LaunchMode.externalApplication) &&
      context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Не вдалося відкрити: $normalized')),
    );
  }
}

/// Launch Zoom for [cfg]: open the meeting URL directly, or build a
/// `zoom.us/j/<code>?pwd=...` URL from credentials. Falls back to the Zoom
/// join page when neither is usable.
Future<void> launchZoom(BuildContext context, ZoomAccessConfig cfg) async {
  if (cfg.mode == 'link' && (cfg.url ?? '').trim().isNotEmpty) {
    await openExternalUrl(context, cfg.url!.trim());
    return;
  }
  final code = (cfg.meetingCode ?? '').replaceAll(RegExp(r'\s+'), '');
  if (code.isNotEmpty) {
    final pwd = (cfg.password ?? '').trim();
    final query = pwd.isNotEmpty ? '?pwd=${Uri.encodeComponent(pwd)}' : '';
    await openExternalUrl(context, 'https://zoom.us/j/$code$query');
    return;
  }
  await openExternalUrl(context, kZoomAppUrl);
}

/// Copy [value] to the clipboard and toast `"$label скопійовано: $value"`.
Future<void> copyToClipboard(
  BuildContext context,
  String label,
  String value,
) async {
  await Clipboard.setData(ClipboardData(text: value));
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text('$label скопійовано: $value')),
  );
}

/// Pre-filter for teacher candidates pulled from cached lessons.
///
/// Stricter and narrower than `displayTeacher` (which formats a known-good
/// name for display): this decides whether a raw string even looks like a
/// Ukrainian "Surname I." name before the API teacher list is fetched, so the
/// local cache doesn't leak room codes, URLs, or base64 tokens into the
/// teacher chip strip.
bool looksLikeTeacher(String name) {
  final t = name.trim();
  if (t.length < 4 || t.length > 60) return false;
  // room codes like 1.125б / 2.220б
  if (RegExp(r'^\d+\.[\wА-Яа-яІіЇїЄєҐґ]+$').hasMatch(t)) return false;
  if (t.toLowerCase().contains('http') || t.toLowerCase().contains('zoom')) {
    return false;
  }
  if (RegExp(r'^[A-Za-z0-9+/=_-]{16,}$').hasMatch(t)) return false;
  // must contain a Cyrillic letter (Ukrainian names)
  if (!RegExp(r'[А-Яа-яІіЇїЄєҐґ]').hasMatch(t)) return false;
  // prefer "Surname X." pattern
  return RegExp(r"^[А-ЯІЇЄҐ][а-яіїєґ'’`-]+\s+[А-ЯІЇЄҐ]").hasMatch(t);
}

/// A small pill that labels which source a lesson came from, shown on each
/// lesson card in "Усі" mode so a student can tell site pairs from curator
/// pairs at a glance.
///
/// Three states (the source label must distinguish every case):
///  - [ScheduleSource.portal]              → "🌐 Сайт"    (blue)
///  - [ScheduleSource.manual], not shadowed → "📄 Куратор" (orange)
///  - [ScheduleSource.manual] + [overridden] → "📄 Куратор" plus a faded 🌐,
///    meaning "the curator replaced the site version of this pair". When
///    [onTap] is set the badge is tappable, so the screen can reveal the
///    original site version of the pair.
///
/// In single-source modes every card is the same source, so the screen only
/// renders this badge in [ScheduleSource.all] — there it earns its place.
class SourceBadge extends StatelessWidget {
  final ScheduleSource source;
  final bool overridden;
  final VoidCallback? onTap;

  const SourceBadge({
    super.key,
    required this.source,
    this.overridden = false,
    this.onTap,
  });

  static const Color _siteColor = Color(0xFF2563EB);
  static const Color _curatorColor = Color(0xFFEA580C);

  @override
  Widget build(BuildContext context) {
    if (source != ScheduleSource.all) return const SizedBox.shrink();
    final isManual = source == ScheduleSource.manual;
    final color = isManual ? _curatorColor : _siteColor;
    final icon =
        isManual ? Icons.description_outlined : Icons.language_outlined;
    final label = isManual ? 'Куратор' : 'Сайт';
    final core = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.5), width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 3),
          Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
          if (overridden) ...[
            const SizedBox(width: 4),
            Icon(
              Icons.language_outlined,
              size: 11,
              color: _siteColor.withValues(alpha: 0.75),
            ),
          ],
        ],
      ),
    );
    if (onTap == null) return core;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: core,
    );
  }
}

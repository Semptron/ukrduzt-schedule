library;

/// Deep-link handling for the ukrduzt:// URI scheme.
///
/// The app registers an Android intent filter for `ukrduzt://group/<id>` so
/// that tapping a link like `ukrduzt://group/101-ЛЛГ-з26` (e.g. shared in a
/// chat or pushed from a notification) opens the app directly on that group's
/// schedule. See build-apk.yml "Register ukrduzt:// deep link" step for the
/// platform-side intent filter.
///
/// This file holds the pure URI parser only — it has no Flutter/uni_links
/// dependency, so the unit test (test/deep_link_test.dart) exercises it
/// without a binding. The wiring of the parsed group id into the running
/// app (subscribing to uni_links, setting the selected group) lives in
/// main.dart because that needs the SharedPreferences and the
/// ScheduleScreen state.

/// The URI scheme the app owns. Kept as a top-level constant so the test and
/// the Android intent filter agree on it.
const String kDeepLinkScheme = 'ukrduzt';

/// Recognised deep-link paths. Today only group selection; adding more is a
/// one-line change in [parseDeepLink].
enum DeepLinkTarget { group }

/// A parsed deep link. [target] is what to open; [value] is the group id for
/// a [DeepLinkTarget.group] target (URL-decoded and trimmed).
class ParsedDeepLink {
  final DeepLinkTarget target;
  final String value;

  const ParsedDeepLink({required this.target, required this.value});
}

/// Parse a `ukrduzt://...` URI into a [ParsedDeepLink], or return null when
/// the URI is not a recognised deep link.
///
/// Accepted forms:
///   ukrduzt://group/101-ЛЛГ-з26
///   ukrduzt://group/101-%D0%9B...  (URL-encoded group id)
///   ukrduzt://group/101-ЛЛГ-з26/   (trailing slash tolerated)
///
/// Anything else (wrong scheme, no host, empty group id) returns null so the
/// caller can ignore it and fall back to the normal startup group selection.
ParsedDeepLink? parseDeepLink(String rawUri) {
  final trimmed = rawUri.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (uri.scheme.toLowerCase() != kDeepLinkScheme) return null;
  // Host is "group" in ukrduzt://group/<id>; the path is "/<id>".
  if (uri.host.toLowerCase() != 'group') return null;
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.isEmpty) return null;
  // Only single-segment group ids are supported; ignore deeper paths.
  // Uri.pathSegments are already percent-decoded; decoding again would throw
  // on raw Cyrillic or a literal '%'.
  final decoded = segments.first.trim();
  if (decoded.isEmpty) return null;
  return ParsedDeepLink(target: DeepLinkTarget.group, value: decoded);
}

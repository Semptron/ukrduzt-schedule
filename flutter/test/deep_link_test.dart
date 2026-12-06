// Unit tests for the pure deep-link parser in deep_link.dart.
//
// The parser has no Flutter/uni_links dependency, so these run as plain
// flutter_test tests with no binding. The CI copies this file into
// ukrduzt_app/test/.

import 'package:flutter_test/flutter_test.dart';
import 'package:ukrduzt_schedule/deep_link.dart';

void main() {
  group('parseDeepLink', () {
    test('parses a plain group id', () {
      final link = parseDeepLink('ukrduzt://group/101-ЛЛГ-з26');
      expect(link, isNotNull);
      expect(link!.target, DeepLinkTarget.group);
      expect(link.value, '101-ЛЛГ-з26');
    });

    test('tolerates a trailing slash', () {
      final link = parseDeepLink('ukrduzt://group/101-ЛЛГ-з26/');
      expect(link, isNotNull);
      expect(link!.value, '101-ЛЛГ-з26');
    });

    test('URL-decodes an encoded group id', () {
      final link = parseDeepLink('ukrduzt://group/101-%D0%9B%D0%9B%D0%93-%D0%B726');
      expect(link, isNotNull);
      expect(link!.value, '101-ЛЛГ-з26');
    });

    test('rejects the wrong scheme', () {
      expect(parseDeepLink('https://group/101-ЛЛГ-з26'), isNull);
      expect(parseDeepLink('intent://group/101-ЛЛГ-з26'), isNull);
    });

    test('rejects a non-group host', () {
      expect(parseDeepLink('ukrduzt://teacher/101-ЛЛГ-з26'), isNull);
      expect(parseDeepLink('ukrduzt://open/123'), isNull);
    });

    test('rejects an empty or missing group id', () {
      expect(parseDeepLink('ukrduzt://group/'), isNull);
      expect(parseDeepLink('ukrduzt://group/   '), isNull);
      expect(parseDeepLink('ukrduzt://group'), isNull);
    });

    test('rejects garbage / empty input', () {
      expect(parseDeepLink(''), isNull);
      expect(parseDeepLink('   '), isNull);
      expect(parseDeepLink('not a url at all'), isNull);
    });

    test('scheme is case-insensitive', () {
      final link = parseDeepLink('UKRDUZT://group/101-ЛЛГ-з26');
      expect(link, isNotNull);
      expect(link!.value, '101-ЛЛГ-з26');
    });

    test('ignores extra path segments beyond the group id', () {
      // ukrduzt://group/<id>/something is treated as a single group id
      // (first segment), since multi-segment targets are not defined yet.
      final link = parseDeepLink('ukrduzt://group/101-ЛЛГ-з26/extra');
      expect(link, isNotNull);
      expect(link!.value, '101-ЛЛГ-з26');
    });
  });
}

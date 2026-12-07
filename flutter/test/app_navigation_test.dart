import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:ukrduzt_app/deep_link_service.dart';
import 'package:ukrduzt_app/main.dart';
import 'package:ukrduzt_app/schedule_screen.dart';

void main() {
  testWidgets(
    'deep links open the schedule tab and tabs load lazily',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final deepLinks = DeepLinkService.instance;
      addTearDown(() {
        deepLinks.pendingGroup.value = null;
        deepLinks.dispose();
      });
      deepLinks.pendingGroup.value = null;

      await tester.pumpWidget(const UkrduztCorrespondenceApp());

      var navigation = tester.widget<NavigationBar>(
        find.byType(NavigationBar),
      );
      expect(navigation.selectedIndex, 0);
      expect(find.byType(ScheduleScreen), findsNothing);

      deepLinks.pendingGroup.value = '101-ЛЛГ-з26';
      await tester.pump();

      navigation = tester.widget<NavigationBar>(
        find.byType(NavigationBar),
      );
      expect(navigation.selectedIndex, 1);
      expect(find.byType(ScheduleScreen), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}

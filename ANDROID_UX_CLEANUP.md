# Android app UX cleanup

Changes in `flutter/schedule_screen.dart`:

- Removed the permanently visible Moodle shortcut from the app bar; Moodle remains available in the overflow menu.
- Moved day sharing and exporting a selected day to the overflow menu to remove the extra Telegram / calendar action row.
- Removed the inaccurate “Преміум підключено” label. Offline/curator mode now uses a short, factual status line.
- Replaced five always-visible lesson action buttons with one primary Zoom action and a compact per-lesson menu.
- Kept Zoom editing, notes/homework, materials, and AI assistant available in that menu.
- Hidden the empty “Додати завдання / дедлайн” placeholder; existing homework remains visible, and adding/editing it is available in “Нотатка та завдання”.

No features were intentionally deleted. No database, local preference keys, API routes, or Android widget behavior were changed.

Build/test status: Flutter SDK was not available in the editing environment, so `flutter analyze`, `flutter test`, and a release APK build still need to be run in GitHub Actions or a Flutter-enabled environment.

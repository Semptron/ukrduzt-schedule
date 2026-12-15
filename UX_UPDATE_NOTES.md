# UkrDUZT Schedule — UX update

## Зміни в цій збірці
- На головному екрані дія «Змінити групу» винесена в помітну зону поруч із датою та кількістю пар.
- Підказка для налаштування нагадувань уточнена: «Нагадування про пару».
- Збережено основний сценарій «Зараз / Наступна пара», кнопку входу в Zoom, поширення розкладу та нижню навігацію.
- Адмін-панель не додається до студентської навігації; адміністративний маршрут залишається окремим.

## Перевірка
Flutter SDK відсутній у середовищі підготовки цієї збірки, тому `flutter analyze` та `flutter test` тут не запускалися. Перед публікацією необхідно виконати їх у CI або локально.

## UX cleanup — December 2026

- Removed the always-visible day export and Telegram action row from the schedule screen; both actions are available from the existing overflow menu, with day-specific actions disabled when there are no lessons.
- Replaced the verbose offline/premium banner with a compact, truthful offline-cache indicator. Removed the hard-coded “Premium connected” claim.
- Simplified lesson cards to one prominent contextual action: upcoming/live lessons show “Відкрити Zoom”; completed lessons show “Матеріали”.
- Moved less-frequent lesson actions (change Zoom link, notes/homework, materials, AI assistant) into a per-lesson overflow menu. Student Zoom-link editing remains available.
- Preserved schedule source filters, date selection, reminders, refresh, calendar subscription, curator Zoom proposal, and sharing/export functionality.

Validation note: Flutter/Dart SDK is not installed in this execution environment, so `flutter analyze` and widget tests could not be run here. This package is a source update, not a deployed release.

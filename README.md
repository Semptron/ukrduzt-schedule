# УкрДУЗТ Розклад

> Розклад навчальних пар для студентів заочних груп Українського державного університету залізничного транспорту (УкрДУЗТ).

[![Backend CI](https://img.shields.io/badge/backend-CI-python%203.13-blue)](.github/workflows/backend-ci.yml)
[![Build APK](https://img.shields.io/badge/flutter-3.50-02569B)](.github/workflows/build-apk.yml)
[![Deploy](https://img.shields.io/badge/deploy-Render%20free-frankfurt-success)](render.yaml)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

Цей репозиторій містить повноцінний застосунок із трьох пов'язаних частин:

1. **Backend** — сервіс на Python / FastAPI, що періодично завантажує PDF‑розклади з навчального порталу [`kart.edu.ua/osvita/portal-rz`](https://kart.edu.ua/osvita/portal-rz), розбирає їх за геометрією таблиць (pdfplumber) і зберігає в SQLite, а далі віддає через REST API, iCalendar‑фід та окремий легкий ендпоінт для Android‑віджета.
2. **Flutter‑застосунок** — мобільний клієнт (Material 3, світла + темна теми) із Hero‑карткою «Зараз / Далі», пошуком за викладачами, ручним додаванням PDF від куратора, локальними нагадуваннями та підпискою на календар.
3. **Android‑віджет** — нативний Kotlin‑провайдер `AppWidgetProvider`, що через `WorkManager` оновлює на домашньому екрані «наступну пару».

Backend розгорнуто на Render (free plan, регіон Frankfurt) за адресою `https://ukrduzt-schedule.onrender.com`.

---

## Зміст

- [Можливості](#можливості)
- [Архітектура](#архітектура)
- [Структура проєкту](#структура-проєкту)
- [Технологічний стек](#технологічний-стек)
- [Backend](#backend)
  - [REST API](#rest-api)
  - [Модель синхронізації та конкурентності](#модель-синхронізації-та-конкурентності)
  - [Парсер PDF](#парсер-pdf)
  - [Змінні середовища](#змінні-середовища)
- [Flutter‑застосунок](#flutter-застосунок)
- [Android‑віджет](#android-віджет)
- [CI/CD](#cicd)
- [Локальний запуск](#локальний-запуск)
  - [Backend без Docker](#backend-без-docker)
  - [Backend у Docker](#backend-у-docker)
  - [Flutter](#flutter)
- [Тести](#тести)
- [Безпека](#безпека)
- [Часовий пояс](#часовий-пояс)
- [Резервне копіювання](#резервне-копіювання)
- [Ліцензія](#ліцензія)

---

## Можливості

- **Автоматична синхронізація з порталом.** Фоновий цикл кожну годину (налаштовується через `SYNC_INTERVAL_SECONDS`) завантажує всі PDF‑розклади, розбирає їх у пам'яті (без тимчасових файлів) і оновлює базу. Паралельний пул із 4 воркерів прискорює синхронізацію приблизно в 4 рази.
- **Три джерела даних.** `portal` (сайт), `manual` (PDF від куратора) та `all` (обидва, причому `manual` перекриває `portal` для тих самих `дата × група × № пари`). Студент бачить бейдж джерела на кожній парі.
- **Hero‑екран «Зараз / Далі».** Одна найактуальніша подія: поточна пара з прогрес‑баром до кінця, або наступна зі зворотним відліком, або перша пара наступного навчального дня з кнопкою «Перейти до [дата]».
- **Пошук за викладачами.** Окремий екран із фільтром за частиною ПІБ, українським алфавітним сортуванням.
- **Ручне додавання PDF.** Два режими: публічний розбір «тільки для себе» (`POST /api/v1/parse-pdf`, без запису в базу) та завантаження куратора з токеном (`POST /api/v1/admin/upload`, з персистентним збереженням і перекриттям порталу).
- **Локальні нагадування.** «За N хв до пари» через `flutter_local_notifications`, планування в `Europe/Kyiv`, тож студент за кордоном отримає нагадування у правильний київський момент.
- **Підписка на календар.** Експорт розкладу у RFC 5545 iCalendar‑фід (`GET /api/v1/schedule.ics`) для Google/Apple/Outlook Calendar. Часи в UTC, отримані з київського «стінового» часу, тож DST (UTC+2 зима / UTC+3 літо) враховується коректно.
- **Android‑віджет «наступна пара».** Періодичне оновлення кожні 15 хвилин через `WorkManager`, тап відкриває застосунок (опційно з дип‑лінком `ukrduzt://group/<id>`).
- **Deep links.** Схема `ukrduzt://group/<id>` відкриває застосунок на потрібній групі (холодний старт і теплий тап — один обробник через `app_links`).
- **Звіти про збої.** Sentry інтегровано опціонально (no‑op, коли `SENTRY_DSN` не задано).
- **Жорсткі дефолти доступності.** Мінімальний шрифт 18sp, мінімальний тап‑таргет 56dp — без лабіринту налаштувань.

---

## Архітектура

```
┌─────────────────────────────────────────────────────────────────────────┐
│                         Render (Frankfurt, free)                        │
│                                                                         │
│   ┌───────────────────────────────────────────────────────────────────┐ │
│   │  FastAPI (uvicorn, Python 3.13)            data/schedule.db        │ │
│   │  ├── scraper.run_sync  ──►  httpx + ThreadPoolExecutor(4)  ──┐    │ │
│   │  ├── parser (pdfplumber)                                     │    │ │
│   │  ├── database (SQLite WAL, busy_timeout=30s)                 │    │ │
│   │  ├── quality (санітизація)                                   │    │ │
│   │  ├── backup ──►  S3‑сумісний бакет (boto3)  ◄── restore       │    │ │
│   │  ├── ics (iCalendar VEVENT)                                  │    │ │
│   │  └── widget_endpoint                                         │    │ │
│   └────────────────────────────┬──────────────────────────────────┴────┘ │
│                                │ HTTPS                                   │
└────────────────────────────────┼─────────────────────────────────────────┘
                                 │
        ┌────────────────────────┴────────────────────────┐
        │                                                  │
        ▼                                                  ▼
┌───────────────────────┐                    ┌──────────────────────────┐
│  Flutter‑застосунок   │                    │  Android AppWidgetProvider │
│  (Material 3)         │                    │  (Kotlin + WorkManager)    │
│  ├── Hero «Зараз/Далі»│                    │  GET /api/v1/widget/{group}│
│  ├── Розклад / Вчитель│                    └──────────────────────────┘
│  ├── manual upload    │
│  ├── reminders        │
│  └── .ics підписка    │
└───────────────────────┘
```

Потік даних: портал → `scraper` (завантаження PDF у `BytesIO`) → `parser` (геометрія таблиць) → `quality.sanitize_lessons` → `database.replace_source_lessons` (SQLite) → `backup.backup_database` (S3). Клієнти читають готові рядки через REST.

---

## Структура проєкту

```
.
├── backend/                       # FastAPI‑сервіс (канонічний Docker‑контекст)
│   ├── main.py                    # Додаток, маршрути, middleware, конкурентність
│   ├── scraper.py                 # Завантаження PDF із порталу з retry + пулом
│   ├── parser.py                  # Парсинг PDF за геометрією таблиць (BELLS, регекси)
│   ├── database.py                # SQLite (WAL), схема, міграції, запити
│   ├── quality.py                 # Санітизація груп/викладачів/предметів
│   ├── backup.py                  # Off‑site бекап у S3‑сумісне сховище
│   ├── ics.py                     # Збірка RFC 5545 VEVENT + екранування
│   ├── widget_endpoint.py         # Легкий payload «наступна пара» для віджета
│   ├── tzutil.py                  # Europe/Kyiv now/today, конверсія для .ics
│   ├── json_logging.py            # Структурований JSON‑лог із request_id
│   ├── docker-entrypoint.sh       # Запуск uvicorn від непривілейованого app
│   ├── Dockerfile                 # multi‑stage (builder → runtime), uid 10001
│   ├── docker-compose.yml         # Локальний запуск з named volumes
│   ├── requirements.txt           # Піновані залежності з верхніми межами
│   ├── requirements-dev.txt       # pytest, pytest‑cov тощо
│   ├── data/schedule.db           # Сід‑база (комітиться для миттєвого першого старту)
│   └── tests/                     # pytest‑тести + фікстура PDF
├── flutter/                       # Dart‑джерела застосунку + нативні ресурси
│   ├── main.dart                  # Корінь, Material 3, теми
│   ├── api_config.dart            # kApiBaseUrl, таймаути, enum ScheduleSource
│   ├── home_screen.dart           # Hero «Зараз / Далі»
│   ├── schedule_screen.dart       # Перегляд розкладу + нотатки/ДЗ
│   ├── teacher_search_screen.dart # Пошук за викладачами
│   ├── manual_upload_screen.dart  # Завантаження PDF від куратора
│   ├── reminder_service.dart      # Локальні нагадування
│   ├── schedule_models.dart       # Моделі даних
│   ├── schedule_helpers.dart      # Допоміжні функції
│   ├── schedule_sheets.dart       # Bottom‑sheet‑и
│   ├── lesson_ui_helpers.dart     # Zoom‑конфіг, запуск пари
│   ├── deep_link.dart / deep_link_service.dart   # ukrduzt:// обробка
│   ├── widget_bridge.dart         # Міст до SharedPreferences для віджета
│   ├── kyiv_time.dart             # Час у Києві на клієнті
│   ├── error_reporter.dart        # Sentry init (no‑op без DSN)
│   ├── pubspec.yaml               # Залежності Flutter
│   ├── android_widget/            # Нативний Kotlin + Android‑ресурси віджета
│   │   ├── kotlin/MainActivity.kt
│   │   ├── kotlin/NextLessonWidgetProvider.kt
│   │   └── res/{layout,drawable,values,xml}/...
│   └── test/                      # Flutter‑тести
├── .github/
│   ├── workflows/backend-ci.yml   # pytest + coverage на Python 3.13
│   ├── workflows/build-apk.yml    # Flutter 3.50, split‑per‑ABI APK + віджет
│   └── dependabot.yml             # Автооновлення залежностей
├── Dockerfile                     # Root‑level fallback Dockerfile
├── render.yaml                    # Render Blueprint (rootDir: backend)
├── requirements.txt               # Дзеркало backend/requirements.txt (для root context)
├── LICENSE                        # MIT
└── .gitignore
```

---

## Технологічний стек

| Шар              | Технологія                                                                                  |
| ---------------- | ------------------------------------------------------------------------------------------- |
| Backend          | Python 3.13, FastAPI, Starlette, Uvicorn                                                    |
| Парсинг PDF      | pdfplumber (геометрія таблиць, злиття комірок за x‑overlap)                                 |
| Скрейпінг        | httpx, BeautifulSoup4, `ThreadPoolExecutor(4)` з retry                                      |
| База даних       | SQLite (WAL, `synchronous=NORMAL`, `busy_timeout=30s`)                                      |
| Резерв. копія    | boto3 → S3‑сумісний бакет (Supabase Storage / Cloudflare R2 / MinIO)                        |
| Rate limiting    | slowapi (per‑IP: 60/хв читання, 5/хв sync, 30/хв parse, 10/хв upload, 120/хв widget)       |
| Часовий пояс     | `zoneinfo.ZoneInfo("Europe/Kyiv")`, tzdata                                                  |
| Мобільний клієнт | Flutter 3.50 / Dart ≥3.10, Material 3                                                       |
| Нагадування      | flutter_local_notifications + timezone                                                      |
| Crash‑репорти    | sentry_flutter (no‑op без `SENTRY_DSN`)                                                     |
| Deep links       | app_links 7.x (`ukrduzt://group/<id>`)                                                      |
| Віджет           | Kotlin, AppWidgetProvider, WorkManager, RemoteViews                                          |
| CI/CD            | GitHub Actions (backend‑ci, build‑apk), Dependabot                                          |
| Деплой           | Render Blueprint (render.yaml), Docker, регіон Frankfurt                                    |
| Ліцензія         | MIT                                                                                         |

---

## Backend

### REST API

| Метод  | Маршрут                          | Ліміт        | Auth          | Призначення                                                                      |
| ------ | -------------------------------- | ------------ | ------------- | -------------------------------------------------------------------------------- |
| GET    | `/`                              | —            | —             | Інформація про сервіс та список ендпоінтів                                        |
| GET    | `/health`                        | —            | —             | Статус, `sync_in_progress`, `initial_sync_done`, останні stats/error              |
| GET    | `/api/v1/bells`                  | —            | —             | Розклад дзвоників (8 пар, 09:00–21:00)                                            |
| GET    | `/api/v1/groups`                 | —            | —             | Список груп, фільтр `?source=portal\|manual\|all`, `Cache-Control: max-age=60`    |
| GET    | `/api/v1/teachers`               | —            | —             | Список викладачів, той самий фільтр `source`                                      |
| GET    | `/api/v1/stats`                  | —            | —             | Звіт якості бази (валідні групи/викладачі тощо)                                   |
| GET    | `/api/v1/changes`                | —            | —             | Останні зміни (`?limit=1..100`)                                                    |
| GET    | `/api/v1/schedule`               | 60/хв        | —             | Пошук за `?group=`, `?teacher=`, `?date=ДД.ММ.РРРР`, `?source=`; `max-age=300`    |
| GET    | `/api/v1/widget/{group}`         | 120/хв       | —             | Легкий payload «наступна пара» для віджета; `max-age=60`                          |
| GET    | `/api/v1/schedule.ics`           | 60/хв        | —             | RFC 5545 iCalendar‑фід, `Content-Type: text/calendar`                            |
| GET    | `/api/v1/version`                | —            | —             | Версія API, інтервал синхронізації, стан                                           |
| POST   | `/api/v1/sync`                   | 5/хв         | token\*       | Запуск синхронізації (`?force=true` вимагає `X-Sync-Token`), повертає 202        |
| POST   | `/api/v1/parse-pdf`              | 30/хв        | —             | Публічний розбір PDF «тільки для себе», без запису в базу                          |
| POST   | `/api/v1/admin/upload`           | 10/хв        | token\*       | Завантаження PDF від куратора, `source_type='manual'`, одразу бекап               |
| GET    | `/api/v1/admin/uploads`          | —            | token\*       | Список завантажених файлів                                                        |
| DELETE | `/api/v1/admin/uploads/{id}`     | —            | token\*       | Видалення ручного файлу (розтінює портал для тих самих пар)                       |

\* **token** — заголовок `X-Sync-Token` потрібен лише коли задано `SYNC_TOKEN`. Без нього ендпоінти відкриті (тільки локальна розробка).

**Поведінка під час синхронізації.** Коли синхронізація триває і запит `/schedule` (або `.ics`) не знаходить рядків, API повертає **503 з `Retry-After: 10`** — а не 404. Це не дає клієнту закешувати «не знайдено» на 5 хвилин під час активного перебудування бази (стосується як початкової синхронізації після старту, так і примусової).

### Модель синхронізації та конкурентності

- `_sync_running` — `threading.Event` (не lock‑як‑прапорець). Встановлюється **синхронно до** запуску воркер‑треду, тож `/health` і `/version` бачать коректний стан у момент запиту синхронізації без гонки.
- `_sync_lock` — `threading.Lock`, серіалізує саму роботу: лише одна синхронізація виконується одночасно.
- `_execute_sync_safe` скидає `_sync_running` у `finally`, тож фоновий цикл і ручний тригер мають одну точку звільнення.
- Запити до `/sync`, коли синхронізація вже триває, повертають **202 `already_running`** (не помилку).
- Кожна синхронізація отримує власний `request_id` через contextvars, тож усі лог‑рядки (scraper, database, backup) діляться одним id — незамінно при тріажі з Render‑логів.

### Парсер PDF

- Основна стратегія — **геометрія таблиць** з pdfplumber: рядок‑заголовок → колонки груп із x‑діапазонами; клітинка дати в колонці 0; номер пари в колонці 1; клітинки пар покривають кілька груп через злиття за x‑overlap.
- Обробка «перевернутих» дат: pdfplumber іноді витягує дати справа‑наліво (`6202.11.42` → `24.11.2026`) — `REVERSED_DATE_RE` це виправляє.
- Підтримується рівно **8 пар** (`MAX_LESSON_NUMBER = 8`); `detect_lesson_number` обрізає лічильник до 8, щоб не нумерувати неіснуючі пари.
- Розклад дзвоників `BELLS`:

  | Пара | Початок | Кінець |   | Пара | Початок | Кінець |
  | ---- | ------- | ------ | - | ---- | ------- | ------ |
  | 1    | 09:00   | 10:20  |   | 5    | 15:10   | 16:30  |
  | 2    | 10:30   | 11:50  |   | 6    | 16:40   | 18:00  |
  | 3    | 12:00   | 13:20  |   | 7    | 18:10   | 19:30  |
  | 4    | 13:40   | 15:00  |   | 8    | 19:40   | 21:00  |

- `quality.sanitize_lessons` відкидає сміття (номери аудиторій як ПІБ, URL Zoom, злиті «предмет+викладач»), тож до API доходять лише валідні записи.
- Семантика перекриття: рядки `source_type='manual'` перекривають `portal` для тих самих `(date, group, lesson_number)` у `query_lessons`. Видалення manual‑файлу «розтінює» портал — він знову стає авторитетним.

### Змінні середовища

| Змінна                  | За замовч.                | Призначення                                                                                  |
| ----------------------- | ------------------------- | -------------------------------------------------------------------------------------------- |
| `SYNC_INTERVAL_SECONDS` | `3600`                    | Каденса фонової синхронізації (знизьте в staging)                                             |
| `SYNC_TOKEN`            | (порожнє)                 | Bearer‑токен для `?force=true` та `/admin/*`; Render генерує автоматично                      |
| `CORS_ALLOW_ORIGINS`    | `*`                       | Список через кому для credentialed CORS; `*` вимикає credentials (за CORS‑спец.)              |
| `ALLOWED_HOSTS`         | `*`                       | TrustedHostMiddleware; вкажіть хост продакшену для захисту від host‑header spoofing           |
| `LOG_JSON`              | (увімкн.)                 | `0` — людячітний лог для локальної розробки й тестів                                          |
| `PORT`                  | `8000`                    | Render інжектує (типово 10000)                                                                |
| `BACKUP_S3_ENDPOINT`    | (порожнє)                 | S3‑сумісний endpoint; без нього бекап — no‑op                                                 |
| `BACKUP_S3_BUCKET`      | (порожнє)                 | Назва бакета                                                                                 |
| `BACKUP_S3_ACCESS_KEY`  | (порожнє)                 | Access key                                                                                   |
| `BACKUP_S3_SECRET_KEY`  | (порожнє)                 | Secret key                                                                                   |
| `BACKUP_S3_REGION`      | (порожнє)                 | Регіон                                                                                        |
| `BACKUP_KEEP`           | `14`                      | Кількість об'єктів у ретеншені                                                               |
| `API_BASE_URL`          | onrender URL              | Flutter `--dart-define`; куди застосунок стукає                                              |
| `INITIAL_GROUP`         | (порожнє)                 | Flutter `--dart-define`; закріпити групу для кураторського білду                              |
| `SENTRY_DSN`            | (порожнє)                 | Flutter `--dart-define`; no‑op без нього                                                      |

---

## Flutter‑застосунок

Застосунок побудовано на Material 3 зі світлою та темною темами (темна з золотим акцентом `#D4AF37` на фоні `#0E121D`). Екрани:

- **`home_screen.dart`** — Hero «Зараз / Далі»: поточна пара з прогрес‑баром / наступна зі зворотним відліком / перша пара наступного навчального дня. Під нею — стрічка сьогоднішніх пар із роздільниками «Вікно» для перерв >45 хв. Три дії: «Завантажити PDF», «Зайти на пару», «Поділитися сьогодні».
- **`schedule_screen.dart`** — перегляд розкладу з нотатками та ДЗ, чіпи джерела (`Сайт` / `Куратор` / `Усі`).
- **`teacher_search_screen.dart`** — пошук викладачів, українське алфавітне сортування.
- **`manual_upload_screen.dart`** — вибір PDF через `file_picker` і завантаження на `/admin/upload`.
- **`reminder_service.dart`** — локальні нагадування «за N хв до пари» в `Europe/Kyiv`.

`api_config.dart` централізує мережеву конфігурацію: `kApiBaseUrl` (overridable через `--dart-define=API_BASE_URL=...`), таймаути (`kMetadataTimeout=15s`, `kScheduleTimeout=30s`), enum `ScheduleSource { portal, manual, all }`. Кеш SharedPreferences (`ukrduzt_schedule_cache_<group>`) дозволяє офлайн‑перегляд.

> **Нотатка про CI:** у репозиторії немає повного Flutter‑проєкту. CI‑воркфлоу `build-apk.yml` створює його на льоту через `flutter create --org ua.edu.kart.schedule`, копіює Dart‑файли з `flutter/`, зливає залежності з `flutter/pubspec.yaml`, реєструє дип‑лінк `ukrduzt://` та віджет у `AndroidManifest.xml`, виставляє `compileSdk/targetSdk = 34`, вмикає core library desugaring і збирає split‑per‑ABI release APK.

---

## Android‑віджет

`NextLessonWidgetProvider` — нативний Kotlin `AppWidgetProvider`, зареєстрований через `res/xml/next_lesson_widget_info.xml` з `RemoteViews`‑розміткою `res/layout/widget_next_lesson.xml`.

- Оновлюється **кожні 15 хвилин** через `WorkManager` (`PeriodicWorkRequestBuilder`) і після кожного запуску застосунку через `scheduleRefresh`.
- Опитує `GET /api/v1/widget/{group}` (мінімальний payload: предмет, вікно часу, аудиторія, тип, «починається через N хв»).
- Групу читає з `SharedPreferences` того самого ключа, що й Flutter (`FlutterSharedPreferences.xml`); без групи показує підказку відкрити застосунок.
- Тап відкриває застосунок (`MainActivity` launcher intent) і, якщо група задана, стріляє дип‑лінком `ukrduzt://group/<id>`.

---

## CI/CD

**`backend-ci.yml`** — запускається на push/PR у `main` при змінах у `backend/**`:
- Python 3.13 (збігається з prod‑образом — «тестуємо те, що шипимо»);
- `compileall` + `pytest -v --cov` → `coverage.xml` та HTML‑репорт як артефакти;
- `concurrency.cancel-in-progress` для одного ref.

**`build-apk.yml`** — запускається на push у `main` та вручну:
- Java 17 (Temurin) + Flutter 3.50 з кешуванням Gradle/pub;
- створює Flutter‑проєкт, зливає залежності, патчить `AndroidManifest.xml` (INTERNET permission, дип‑лінк, receiver віджета);
- decode підписувального keystore з секретів, конфігурує release signing у `build.gradle`;
- `flutter analyze --no-fatal-infos --no-fatal-warnings` (неблокуючий) + `flutter test`;
- `flutter build apk --release --split-per-abi` з ретраями на транзієнтні Maven‑помилки (429/5xx);
- перейменовує APK у `ukrduzt-<sha>-<abi>.apk` та завантажує як артефакт.

**`dependabot.yml`** — автоматичне оновлення залежностей.

**`render.yaml`** — Render Blueprint: `runtime: docker`, `rootDir: backend`, `plan: free`, `region: frankfurt`, `healthCheckPath: /health`, `autoDeploy: true`, `SYNC_TOKEN: generateValue: true`. На free‑плані диск ефемерний (БД відбудовується з порталу на кожному старті; manual‑завантаження відновлюються з S3‑бекапу через `backup.restore_if_empty`). Платний план дозволяє розкоментувати `disk`.

---

## Локальний запуск

### Backend без Docker

```bash
cd backend
python -m venv .venv && source .venv/bin/activate
pip install -r requirements-dev.txt        # включає requirements.txt + тести
# Опційно: налаштуйте S3‑бекап (інакше no‑op)
export SYNC_INTERVAL_SECONDS=3600
export SYNC_TOKEN=""                       # порожнє = відкритий доступ (тільки dev)
uvicorn main:app --reload --port 8000
```

Документація OpenAPI: `http://127.0.0.1:8000/docs`. Сід‑база `backend/data/schedule.db` вже містить схему та стартові дані, тож API готовий до першого запиту ще до завершення початкової синхронізації з порталу.

### Backend у Docker

```bash
cd backend
docker compose up --build
# або: docker build -t ukrduzt-schedule-api . && docker run -p 8000:8000 ukrduzt-schedule-api
```

`docker-compose.yml` піднімає сервіс як `uid 10001`, з named volumes `schedule-data` та `schedule-downloads`, `TZ=Europe/Kyiv`, логування `json-file` з ротацією 10 МБ × 3. Кореневий `Dockerfile` — запасний fallback на випадок, якщо хост ігнорує `render.yaml` і будує з кореня репозиторію.

### Flutter

```bash
cd flutter            # або згенеруйте повний проєкт, як у build-apk.yml
flutter pub get
flutter run
# кастомний API / закріплена група:
flutter run --dart-define=API_BASE_URL=http://10.0.2.2:8000 --dart-define=INITIAL_GROUP=101-ЛЛГ-з26
# release APK:
flutter build apk --release --split-per-abi
```

---

## Тести

**Backend** (`backend/tests/`, pytest):

| Файл                       | Що покриває                                                        |
| -------------------------- | ------------------------------------------------------------------ |
| `test_main.py`             | Маршрути, middleware, 503 під час sync, токен‑гейт                |
| `test_scraper.py`          | Завантаження з retry, skip патернів, пул                           |
| `test_parser.py`           | Геометрія таблиць, перевернуті дати, 8 пар                        |
| `test_parser_diagnostics.py` | Структурна діагностика (scan vs non‑standard layout)             |
| `test_database.py`         | Схема, міграції, manual‑over‑portal, українське сортування        |
| `test_quality.py`          | Санітизація груп/викладачів/предметів                             |
| `test_backup.py`           | Бекап/restore (no‑op без бакета)                                   |
| `test_json_logging.py`     | request_id propagation                                             |
| `test_tzutil.py`           | Europe/Kyiv, DST                                                   |
| `test_widget_endpoint.py`  | Вибір хронологічно наступної пари                                 |

Тест‑фіксура `tests/fixtures/meh_1kurs_24.11-02.12.2026.pdf` — реальний PDF‑розклад.

**Flutter** (`flutter/test/`): `deep_link_test.dart`, `manual_upload_test.dart`, `schedule_screen_test.dart`, `source_toggle_test.dart`, `ux_phase1_test.dart`, `widget_bridge_test.dart`. CI додатково додає smoke‑тест «застосунок збирається без крашу».

---

## Безпека

- **Rate limiting** (slowapi, per‑IP): читання 60/хв, sync 5/хв, parse 30/хв, upload 10/хв, widget 120/хв — один клієнт чи бот не виснажить free‑інстанс Render.
- **Token‑гейт** `X-Sync-Token` для `?force=true` та `/admin/*` — випадковий відвідувач не зможе перепарсити все чи отруїти базу.
- **Валідація PDF**: перевірка magic‑байтів `%PDF-` (перейменований `.exe`/`.png` відкидається ще до pdfplumber), ліміт 20 МБ, лише `.pdf`.
- **Заголовки безпеки**: `Strict-Transport-Security` (1 рік, includeSubDomains), `X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`, `Referrer-Policy: strict-origin-when-cross-origin`, `Content-Security-Policy: default-src 'self'`.
- **TrustedHostMiddleware** — за замовч. no‑op (`*`); у продакшені вкажіть `ALLOWED_HOSTS`, щоб блокувати host‑header spoofing та DNS‑rebinding.
- **CORS**: при `*` credentials вимкнені (спец. CORS забороняє `*` + `allow_credentials`); для credentials вкажіть явні origins.
- **GZip** для відповідей >1 КБ.
- **Непривілейований runtime**: Docker образ біжить від `uid 10001` (`app`), entrypoint спершу `chown` Render‑диск від root, потім дропає до `app`.
- **`request_id` propagation** (`X-Request-Id`) для end‑to‑end трасування запиту.

---

## Часовий пояс

Усі часові розрахунки — у `Europe/Kyiv` через `zoneinfo.ZoneInfo("Europe/Kyiv")` (DST: UTC+2 зима / UTC+3 літо). `tzutil.py` надає `kyiv_now()` / `kyiv_today()`; для .ics часи конвертуються з київського стінового часу в UTC. Docker образ встановлює `tzdata` і `TZ=Europe/Kyiv`. Це критично, бо парсер виводить рік коротких дат із локального київського часу, а нагадування мають спрацювати у правильний момент навіть за кордоном.

---

## Резервне копіювання

Render free має ефемерний диск — кожен редеплой витирає локальну ФС. Щоб не втратити manual‑завантаження куратора (єдине джерело для них):

- `backup.py` робить байт‑копію живого SQLite через `Connection.backup()` (онлайн, безпечно під час записів) і завантажує в S3‑сумісний бакет через boto3.
- `restore_if_empty()` на старті (lifespan) тягне найновіший бекап, якщо локальна база порожня — ще до першої синхронізації.
- Тригери: старт (`restore_if_empty`), після кожної портальної синхронізації (`backup_database("sync")`) та після кожного manual‑завантаження (`backup_database("manual")` — найцінніший write, бекап одразу, а не чекає на період).
- Ретеншн: зберігається останні `BACKUP_KEEP` (типово 14) об'єктів; старі видаляються.
- Усе через env vars; без бакета — logged no‑op (локальна розробка й тести працюють без кред).

---

## Ліцензія

[MIT](LICENSE) © 2026 UkrDUZT Розклад contributors.

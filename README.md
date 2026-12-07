# UkrDUZT Schedule

Розклад заочного відділення **Українського державного університету залізничного
транспорту** (УкрДУЗТ): FastAPI-бекенд, що скрапить та парсить PDF-розклад з
порталу `do.kart.edu.ua`, і Flutter-додаток для студентів (перегляд розкладу,
Zoom-дзвінки, нотатки, нагадування, home-screen widget, підписка на календар).

## Архітектура

```
┌────────────┐   scrape+parse    ┌──────────────┐    REST/JSON    ┌──────────────┐
│ do.kart.    │ ───────────────▶ │  backend     │ ◀────────────▶ │ Flutter app  │
│ edu.ua (PDF)│                  │  FastAPI     │   schedule.ics │ (Android/iOS)│
└────────────┘                   │  SQLite      │                └──────────────┘
                                 │  pdfplumber  │   widget JSON ─▶ Android widget
                                 └──────────────┘
```

- **backend/** — FastAPI + SQLite. `scraper.py` завантажує PDF з порталу,
  `parser.py` (pdfplumber) витягує пари, `quality.py` фільтрує сміття,
  `database.py` зберігає. `main.py` — роути. `tzutil.py` — Europe/Kyiv (DST).
- **flutter/** — Dart-сорс додатку. CI (`build-apk.yml`) зливає його у
  Flutter-проєкт `ukrduzt_app/` і будує APK. `kyiv_time.dart` — DST-aware
  Kyiv-час на стороні клієнта (синхронізовано з `backend/tzutil.py`).
- **render.yaml** — Blueprint для деплою бекенду (Docker, `rootDir: backend`).

## Структура репозиторію

```
backend/           FastAPI: main, parser, scraper, database, quality, tzutil, widget_endpoint, backup, json_logging
backend/Dockerfile єдиний Dockerfile (контекст збірки = backend/)
backend/requirements.txt (+ requirements-dev.txt для тестів)
backend/data/schedule.db   seed-БД (див. нижче)
flutter/           Dart-сорс + android_widget/ + test/
.github/workflows/ backend-ci.yml (pytest), build-apk.yml (flutter build)
docs/archive/      історичні журнали змін (CHANGELOG.md, changes.md, …)
render.yaml        Render Blueprint
```

## Швидкий старт

### Backend (локально)
```bash
cd backend
python -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt -r requirements-dev.txt
uvicorn main:app --reload --port 8000
pytest            # 120+ тестів
```
Ендпоінти: `/health`, `/api/v1/groups`, `/api/v1/teachers`, `/api/v1/schedule`,
`/api/v1/bells`, `/api/v1/schedule.ics`, `/api/v1/widget/{group}`,
`/api/v1/admin/upload` (потрібен `SYNC_TOKEN`).

### Flutter (локально)
Сорс у `flutter/` — це бібліотека, яку CI зливає у звичайний Flutter-проєкт:
```bash
flutter create --org ua.edu.kart.schedule ukrduzt_app
cp flutter/*.dart ukrduzt_app/lib/         # + android_widget/ → android/app/
# CI зливає залежності з flutter/pubspec.yaml у ukrduzt_app/pubspec.yaml
cd ukrduzt_app && flutter pub get && flutter run
flutter test        # 47+ тестів
```

## Деплой на Render

`render.yaml` (Blueprint): web-сервіс `ukrduzt-schedule-api`, `rootDir: backend`,
`dockerfilePath: ./Dockerfile`, plan `free`, region `frankfurt`,
`healthCheckPath: /health`. Змінні оточення:

| Ключ | Обов'язково | Призначення |
| --- | --- | --- |
| `SYNC_TOKEN` | так | захист адміністративних ендпоінтів (`/api/v1/sync`, `/api/v1/admin/*`) |
| `SYNC_INTERVAL_SECONDS` | ні | інтервал фонової синхронізації (за замовч. 3600) |
| `BACKUP_S3_BUCKET` | ні | S3-сумісний бакет для бекапів SQLite (бакет у `backup.py`) |
| `SENTRY_DSN` | ні | тільки Flutter, через `--dart-define` |

На плані **free** Render-диск недоступний, тому `data/schedule.db` перебудовується
з порталу на кожному старті. Щоб зберігати БД між деплоями — перейдіть на
`starter` і розкоментуйте блок `disk` у `render.yaml`.

> **Єдиний Dockerfile.** Збірка завжди йде з контексту `backend/` (через
> `render.yaml` або `docker compose` у `backend/`). Кореневого fallback-Dockerfile
> більше немає — якщо хост ігнорує `render.yaml`, вкажіть Root Directory = `backend/`.

## Часовий пояс (Europe/Kyiv, з DST)

Усі часи — Kyiv wallclock. Бекенд використовує `zoneinfo` через
`backend/tzutil.py` (`kyiv_now()`, `kyiv_today()`, `to_ics_utc()`), клієнт —
`flutter/kyiv_time.dart` (`kyivOffsetMinutes()`). Обидва враховують європейське
DST: **UTC+2 (EET) зима / UTC+3 (EEST) літо**. Хардкод `+2h` прибрано — він давав
зсув на годину влітку в iCal-стрічці, widget «наступна пара» та нагадуваннях.

## Seed-БД `backend/data/schedule.db`

44 KB комітовано навмисно: миттєві дані до першої синхронізації з порталом.
`init_db()` створює схему через `CREATE TABLE IF NOT EXISTS`, тому seed ніколи не
перезаписується, а відсутня БД створюється порожньою і наповнюється скрапером.
Журнали/WAL/бекапи ігноруються (див. `.gitignore`).

## Тести

- **Backend:** `cd backend && pytest` — 120+ тестів (роути, парсер, якість,
  widget, tzutil/DST-регресії).
- **Flutter:** `cd ukrduzt_app && flutter test` — 47+ тестів
  (`flutter/test/`, включно з DST-кейсами `kyiv_time.dart`).

## Ліцензія

[MIT](LICENSE).

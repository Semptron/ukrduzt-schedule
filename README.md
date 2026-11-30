# ukrduzt-schedule

Сервіс розкладу заочного навчання УкрДУЗТ: Python/FastAPI бекенд, що парсить
PDF-розклади з [порталу](https://kart.edu.ua/osvita/portal-rz), та Flutter
додаток для студентів.

## Структура

```
backend/   — FastAPI + pdfplumber + SQLite (WAL)
flutter/   — dart-джерела додатку (CI збирає з них ukrduzt_app/)
.github/   — CI: backend-тести + coverage, збірка APK
```

## Бекенд: локальний запуск

```bash
cd backend
pip install -r requirements-dev.txt
python -m pytest tests/ -v            # 93 тести
uvicorn main:app --reload              # http://localhost:8000/docs
```

## Бекенд: Docker

```bash
cd backend
docker compose up -d --build
```

`docker-compose.yml` використовує **named volumes** (`schedule-data`,
`schedule-downloads`), тож проблем із правами на bind-mount немає. Якщо
хочете bind-mount — створіть каталоги з uid 10001:
```bash
mkdir -p data downloads && sudo chown -R 10001:10001 data downloads
```

## Деплой на Render

Сервіс типу **Web Service → Docker**. Налаштування в дашборді
(*Settings → Build & Deploy*), усі шляхи відносно Root Directory:

| Поле | Значення |
|---|---|
| Root Directory | `backend` |
| Dockerfile Path | `backend/` `./Dockerfile` |
| Docker Build Context Directory | `backend/` `.` |
| Docker Command | *(порожньо — запуск робить `docker-entrypoint.sh`)* |
| Health Check Path | `/health` |

Порт слухається з `$PORT`, який Render задає сам — вручну нічого не треба.
Замість ручних налаштувань можна створити сервіс через **Blueprint** з
`render.yaml` у корені репозиторію (там те саме).

> **Страхова сітка:** окрім `backend/Dockerfile`, у корені репозиторію лежать
> `Dockerfile`, `requirements.txt` та `.dockerignore`. Якщо Render проігнорує
> `render.yaml` або в дашборді жорстко вказати контекст збірки на корінь,
> кореневий `Dockerfile` збирає той самий образ через `COPY backend/ .` —
> збірка не падає з `requirements.txt: not found`. Канонічний шлях лишається
> `render.yaml` → `rootDir: backend/`.

На плані `free` Render не дає persistent disk, тож SQLite-база
відновлюється з порталу при кожному старті (~1 хв). Щоб база жила між
деплоями — план `starter` + диск, змонтований у `/app/data` (див. коментар у
`render.yaml`).

### Змінні середовища

| Змінна | За замовч. | Призначення |
|---|---|---|
| `SYNC_INTERVAL_SECONDS` | `3600` | Період фонової синхронізації |
| `TZ` | `Europe/Kyiv` (у Dockerfile) | Часовий пояс контейнера — критично для виведення року коротких дат біля Нового року |
| `SYNC_TOKEN` | (порожньо) | Якщо встановлено, `POST /api/v1/sync?force=true` вимагає заголовок `X-Sync-Token: <значення>` (403 без нього). Захищає від DoS через примусовий репарсинг |
| `CORS_ALLOW_ORIGINS` | `*` | Список доменів через кому для credentialed CORS; `*` = permissive без credentials |
| `ALLOWED_HOSTS` | `*` | Список дозволених Host-заголовків через кому; прод: `ukrduzt-schedule.onrender.com`. Захищає від host-header spoofing |
| `BACKUP_S3_BUCKET` | (порожньо) | S3-сумісний бакет (Supabase/R2/MinIO) для off-site бекапів SQLite. Без нього бекап — no-op |
| `BACKUP_S3_ENDPOINT` | (порожньо) | Endpoint бакета (для R2/MinIO). S3 — порожньо |
| `BACKUP_S3_ACCESS_KEY` / `BACKUP_S3_SECRET_KEY` | (порожньо) | Кред бакета |
| `BACKUP_S3_REGION` | (порожньо) | Region бакета |
| `BACKUP_KEEP` | `14` | Скільки останніх бекапів зберігати (retention) |

Генерувати `SYNC_TOKEN`:
```bash
openssl rand -hex 24
```

### Ручне завантаження розкладу (коли куратор скинув інший файл)

На сайті порталу іноді висить один розклад, а куратор групи скидає зовсім інший.
Щоб додати або замінити розклад вручну, є окремий API та вкладка у додатку:

- **API (довірений користувач):**
  - `POST /api/v1/admin/upload` — завантажити PDF (multipart, поле `file`, необов'язкове `note`). Парсить in-memory, зберігає з `source_type='manual'`. Ті самі (дата, група, пара), що й на порталі, — **переважають** над порталом; решта портальних пар лишається.
  - `GET /api/v1/admin/uploads` — список завантажених файлів.
  - `DELETE /api/v1/admin/uploads/{id}` — видалити файл; його пари зникають і для тих дат знову стає актуальним розклад з порталу.
  - Всі три ендпойнти вимагають `X-Sync-Token`, якщо на сервері встановлено `SYNC_TOKEN`.
- **Додаток (вкладка «Додати файл»):** вибирає PDF через `file_picker`, надсилає на `/api/v1/admin/upload`, показує список уже завантажених файлів з можливістю видалити. Токен зберігається локально (SharedPreferences).

### Перемикач «Розділ 1 портал / Розділ 2 офлайн»

На екранах «Розклад» та «Викладачі» є `SegmentedButton` з трьома режимами:

- **Розділ 1 (портал)** — лише розклад, зібраний скрапером з сайту УкрДУЗТ.
- **Розділ 2 (офлайн)** — лише пари, дати, групи та викладачі з **завантажених куратором файлів**. Сайтній розклад повністю виключається: інші групи/викладачі, яких немає в ручних файлах, не показуються.
- **Усі** — обидва джерела; для тих самих (дата, група, пара) ручний запис переважає над портальним (це режим за замовчуванням).

Реалізовано через параметр запиту `?source=portal|manual|all` для `/api/v1/groups`, `/api/v1/teachers` та `/api/v1/schedule`. Вибір зберігається в SharedPreferences (`ukrduzt_schedule_source_v1`) і синхронізується між двома екранами.

## Flutter

```bash
# Дев-збірка з продакшн-URL
flutter create --org ua.edu.kart.schedule ukrduzt_app
cp flutter/*.dart ukrduzt_app/lib/
cp flutter/test/*.dart ukrduzt_app/test/
# вставити залежності з flutter/pubspec_dependencies_snippet.txt
cd ukrduzt_app && flutter pub get
flutter analyze
flutter test
```

Перевизначити URL API під час збірки:
```bash
flutter run --dart-define=API_BASE_URL=https://staging.example.com
flutter build apk --release --dart-define=API_BASE_URL=https://...
```

## Нові зручності для студента

1. **📅 У календар** — кнопка в рядку чипів генерує `.ics` з усіма парами дня
   й відкриває share-sheet → «Додати в календар» одним тапом. Час у UTC з
   Kyiv wallclock, коректно на пристрої в будь-якому поясі.
2. **🪟 Вікна між парами** — між картками пар одного дня з проміжком >30 хв
   з'являється сіра смужка «вікно 1 год 20 хв».
3. **🔔 Нагадування за N хв до пари** — іконка в AppBar, вибір
   `[вимкнено, 5, 10, 15, 30] хв`, локальні push-сповіщення через
   `flutter_local_notifications` у зоні `Europe/Kyiv`. **Вимагає** додавання
   permission-рядків в `AndroidManifest.xml` (див. коментар у
   `flutter/reminder_service.dart`).
4. **Пам'ять обраної дати** — додаток відкривається на дні, який ви
   переглядали минулого разу, а не завжди на «сьогодні».
5. **GET /api/v1/schedule.ics** — серверний `.ics`-фід для підписки в
   календарі раз і назавжди (ті ж фільтри `group/teacher/date/source`).
6. **🔗 Клікабельне посилання на Zoom у картці пари** — коли бекенд витягнув
   з розкладу meeting_url, картка пари показує саме посилання інлайн (синім
   підкресленим текстом з іконкою «відкрити»), тап → зовнішній браузер /
   Zoom-додаток через `url_launcher` з `LaunchMode.externalApplication`.
   Без копіювання у буфер і без пошуку кнопки «Zoom».
7. **🔗 Deep-link `ukrduzt://group/<id>`** — посилання виду
   `ukrduzt://group/101-ЛЛГ-з26` (з чату, сповіщення, веб-сторінки) відкриває
   додаток одразу на цій групі. Холодний старт і теплий тап обробляються через
   `uni_links`; `main()` підписується до `runApp`. Android intent-filter
   додається кроком у `build-apk.yml`.
8. **📱 Home-screen widget «наступна пара»** — нативний Android AppWidgetProvider
   показує на домашньому екрані наступну пару (предмет, час, аудиторія,
   «через N хв»). Тягне `GET /api/v1/widget/{group}` кожні 15 хв (WorkManager),
   кешує у власні SharedPreferences. Тап → deep-link на ту групу. Коли
   користувач змінює групу в додатку, MethodChannel
   `ua.edu.kart.schedule/widget` миттєво оновлює widget.

## Production hardening (надійність + безпека)

1. **Off-site бекап SQLite** — Render free tier має ephemeral диск: при кожному
   redeploy локальна БД стирається, й курація «Розділу 2» зникала. `backup.py`
   snap-шотить SQLite у S3-сумісний бакет (Supabase/R2/MinIO) після кожної
   синхронізації й після кожного ручного завантаження; при старті відновлює
   останній бекап. Без `BACKUP_S3_BUCKET` — no-op (dev/тести). Див. env-таблицю.
2. **Rate-limiting** — `/api/v1/schedule*` 60 req/хв, `/api/v1/sync` 5 req/хв,
   `/api/v1/admin/upload` 10 req/хв per-IP. Захищає Render free instance від
   одного боту, що задушить усіх. 429 + Retry-After.
3. **Security headers** — HSTS, X-Content-Type-Options, X-Frame-Options,
   Referrer-Policy, CSP на кожній відповіді (включно з помилками). TrustedHost
   відкидає spoofed Host при `ALLOWED_HOSTS`.
4. **Версіоновані міграції БД** — ad-hoc `ALTER` замінено на `PRAGMA user_version`
   з кроками; кожна зміна схеми — новий ідемпотентний блок, старі не
   редагуються.
5. **Sentry error reporting** — у release-збірці з `--dart-define=SENTRY_DSN=...`
   ловить неопрацьовані винятки й catch-блоки з контекстом (`where`/`group`/`source`).
   Без DSN — no-op, мережі не торкається.
6. **Доступність** — `Semantics` на «вікнах» між парами для TalkBack/VoiceOver.
7. **Структуроване JSON-логування** — кожен лог бекенду серіалізується у
   JSON-об'єкт на рядок (`ts`, `level`, `logger`, `msg`, `request_id`, `extra`,
   `exception`) через власний `JsonFormatter`. `request_id` — у `contextvars`,
   тож усі логи одного HTTP-запиту (і фонового sync) групуються під одним id;
   Render log streams / Datadog / Loki / `jq` фільтрують за полем без регулярок.
   Кирилиця — без `\uXXXX`-ескейпів. Вимкнено `LOG_JSON=0` для локальної розробки.

## Що виправлено у цій версії

Ключові стабілізатори (деталі — у `docs/changes.md`):

1. **Колізія кириличних імен файлів** — скрапер парсить PDF з `BytesIO` у пам'яті,
   а не з тимчасового файлу; два різні кириличні PDF більше не перетирають одне
   одного у паралельному пулі завантажень.
2. **TZ контейнера** — `TZ=Europe/Kyiv` у Dockerfile + compose; виведення року
   для коротких дат більше не з'їжджає біля Нового року.
3. **503 під час повторної синхронізації** — `/api/v1/schedule` повертає 503
   (Retry-After) щоразу, коли йде синхронізація й даних ще немає; клієнт не
   кешує "не знайдено" на 5 хвилин.
4. **Race у стані синхронізації** — `threading.Event` встановлюється синхронно
   до старту потоку; `/health` і `/version` одразу бачать "sync in progress".
5. **CORS** — `allow_origins=["*"]` більше не поєднується з `allow_credentials`
   (заборонено спекою); credentialed-режим вмикається явним списком доменів.
6. **Авторизація `/api/v1/sync`** — bearer-токен `SYNC_TOKEN` для `force=true`.
7. **Docker volumes** — named volumes замість bind-mount, `user: "10001:10001"`.
8. **9-та пара** — `LESSON_NUM_RE` та `BELLS` підтримують 9-ту пару замість
   мовчазного перетворення на 8-му.
9. **Flutter** — `--dart-define=API_BASE_URL`, lifecycle-таймер (пауза у фоні),
   User-Agent на запитах, timeouts 15/30 с замість 65 с, Kyiv-час замість
   локального часу пристрою, dispose контролерів одразу після діалогу.
10. **Тестове покриття** — 40 backend-тестів (було 26) + 13 Flutter-тестів.

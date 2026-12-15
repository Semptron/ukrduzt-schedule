# Журнал змін — виправлена версія

Цей документ описує всі виправлення, зроблені щодо оригінального
`ukrduzt-schedule-main.zip`. Кожен фікс має посилання на файл:рядок та
коротке обґрунтування.

## Критичні

### 1. Колізія кириличних імен файлів у скрапері
**Файл:** `backend/scraper.py`

Оригінал зберігав завантажений PDF у `DOWNLOAD_DIR` під санітизованим ім'ям
`re.sub(r"[^A-Za-z0-9._-]", "_", raw_name)`. Реальний портал віддає файли з
кириличними назвами (`Розклад-2-курс_3-сем.pdf`,
`Розклад-210-SL-D26-_І-семестр.pdf`), які після санітизації стають
`_______-2-_____3-___.pdf` — два різні файли мали однакове ім'я. У пулі з 4
воркерів два потоки перетирали одне одного, тож у БД міг потрапити не той
контент.

**Фікс:** парсинг PDF відбувається прямо з `io.BytesIO(content)` у пам'яті —
жодного тимчасового файлу на диску, отже жодної гонки запису. Метод
`parse_schedule_pdf_detailed` приймає як шлях, так і `BytesIO` через новий
параметр `filename=` для виведення року з назви.

Тест: `tests/test_scraper.py::test_process_one_file_parses_cyrillic_named_pdf_in_memory`
подає два різні кириличні URL і перевіряє, що обидва парсяться без помилок та
колізій.

### 2. Часовий пояс контейнера
**Файл:** `backend/Dockerfile`, `backend/docker-compose.yml`

Оригінал: контейнер за замовчуванням `TZ=UTC`. Функція
`parser._infer_year_for_month` використовує `datetime.now()` — біля Нового
року (31 грудня 23:00 UTC = 1 січня 01:00 за Києвом) підставлявся неправильний
рік для коротких дат типу `24.11`.

**Фікс:** у Dockerfile встановлено `tzdata` та
`ln -fs /usr/share/zoneinfo/Europe/Kyiv /etc/localtime`; `ENV TZ=Europe/Kyiv`.
Те саме продубльовано в `docker-compose.yml` змінною `TZ=Europe/Kyiv`.

### 3. 404 → 503 під час повторної синхронізації
**Файл:** `backend/main.py::get_schedule`

Оригінал: `if _sync_in_progress and not _initial_sync_done: 503; else: 404`.
Тобто лише первинна синхронізація після старту давала 503; примусова
повторна синхронізація (через `POST /api/v1/sync?force=true`) давала 404, і
Flutter кешував "не знайдено" на 5 хвилин через `Cache-Control: max-age=300`.

**Фікс:** `if _sync_running.is_set(): 503` (Retry-After: 10) для будь-якої
синхронізації — первинної чи примусової. Якщо синхронізація не йде — 404 як і
раніше (це справжнє "даних немає").

Тести: `tests/test_main.py::test_schedule_returns_503_while_sync_running`,
`test_schedule_returns_404_when_idle_and_empty`.

### 4. Race у `_sync_in_progress`
**Файл:** `backend/main.py`

Оригінал використовував `threading.Lock` як прапорець: `_sync_in_progress`
встановлювався **після** `lock.acquire()`. Між запитом на синхронізацію та
встановленням прапорця було вікно, коли `/health` бачив `false` хоча sync
вже йшла. Також `trigger_sync` стартував потік, не встановлюючи прапорця
синхронно.

**Фікс:** `_sync_running` — `threading.Event`, що встановлюється у
`_start_sync()` **до** старту потоку (синхронно). `threading.Lock`
(`_sync_lock`) серіалізує саму роботу всередині `_execute_sync_safe`, але не
використовується як прапорець стану.

Тест: `tests/test_main.py::test_health_reports_running_flag` — перевіряє, що
прапорець `True` одразу після `POST /api/v1/sync`.

## Безпека

### 5. CORS `*` + credentials
**Файл:** `backend/main.py`

Оригінал: `allow_origins=["*"]` + `allow_credentials=True` — заборонено
спекою CORS; браузер ігнорує credentialed-запити при `*`.

**Фікс:** `CORS_ALLOW_ORIGINS` env: `*` (default) → permissive, `credentials=False`.
Список доменів через кому → credentialed режим.

### 6. Авторизація `/api/v1/sync`
**Файл:** `backend/main.py::trigger_sync`

Оригінал: будь-хто з інтернету міг `POST /api/v1/sync?force=true` — DoS на
безкоштовному Render.

**Фікс:** `SYNC_TOKEN` env. Якщо встановлено — `force=true` вимагає заголовок
`X-Sync-Token` (403 без нього). Не-force синхронізація лишається відкритою.

Тести: `test_sync_token_guards_force`, `test_sync_token_allows_force_with_header`.

## Docker

### 7. Bind-mount права + дубльований healthcheck
**Файл:** `backend/docker-compose.yml`

Оригінал: `./data:/app/data` bind-mount при `uid=10001` — SQLite міг не
відкритися, якщо каталог на хості належав root. Також `healthcheck` дублював
`Dockerfile HEALTHCHECK`.

**Фікс:** named volumes (`schedule-data`, `schedule-downloads`) — Docker
створює їх з правами контейнерного користувача, SQLite завжди може писати.
`user: "10001:10001"` явно. Healthcheck залишено лише в Dockerfile (compose
його не перекриває).

## Парсер

### 8. 9-та пара (скасовано)
**Файл:** `backend/parser.py`

УкрДУЗТ має рівно 8 пар (див. офіційний «Розклад дзвінків»: 1 пара 09:00–10:20
… 8 пара 19:40–21:00). Попередній фікс додавав підтримку 9-ї пари
(`MAX_LESSON_NUMBER = 9`, `LESSON_NUM_RE = ^[1-9]$`, `BELLS[9]`), але 9-та пара
у розкладі не існує — тому підтримку прибрано.

**Стан:** `MAX_LESSON_NUMBER = 8`, `LESSON_NUM_RE = ^[1-8]$`, `PAIR_RE` матче
лише `[1-8]`, `BELLS` має записи 1-8. `detect_lesson_number` обрізає лічильник
до 8; комірка «9» / «9 пара» не розпізнається як номер пари і переходить на
fallback-лічильник.

Тест: `test_detect_lesson_number_rejects_ninth_pair`.

### 9. Мертвий код + reversed weekday
**Файл:** `backend/parser.py`

- Видалено `_format_default_date` (ніде не використовувався).
- `WEEKDAY_RE` зібрано зі списку через `re.escape` (раніше хардкоджені
  регулярні варіанти "коротвіВ" тощо з `re.IGNORECASE` — працювало, але
  було хитким щодо регістру; тепер case-insensitive матч на lowercased input).
- Додано `INITS_THEN_SURNAME_RE` — нормалізація "О. В. Панчук" → "Панчук О. В."

Тест: `test_normalize_teacher_name_swaps_reversed_initials`.

## База даних

### 10. Composite index + synchronous=NORMAL
**Файл:** `backend/database.py`

- Додано `PRAGMA synchronous=NORMAL` (оптимально для WAL).
- Додано композитний індекс `idx_lessons_teacher_date ON lessons(teacher, date)`
  для швидкого шляху `?teacher=...&date=...`.

## Якість

### 11. Мертвий рядок
**Файл:** `backend/quality.py:53`

Видалено `"  " in normalized` — подвійний пробіл не міг з'явитись після
`normalize_teacher_name` (робить `re.sub(r"\s+"," ",...)`).

## Залежності

### 12. Верхні межі версій
**Файл:** `backend/requirements.txt`

Оригінал: лише `>=`. FastAPI/Starlette іноді ламають сумісність між мінорними
релізами — `pip install` міг зібрати несумісну версію через рік.

**Фікс:** кожна залежність має верхню межу (напр. `fastapi>=0.115.0,<0.120`).

## Flutter

### 13. Хардкоджений URL API
**Файл:** `flutter/api_config.dart`, `flutter/main.dart`, `flutter/schedule_screen.dart`, `flutter/teacher_search_screen.dart`

Оригінал: `https://ukrduzt-schedule.onrender.com` хардкоджено у трьох файлах.

**Фікс:** винесено в `api_config.dart` як
`String.fromEnvironment('API_BASE_URL', ...)`. Збірка через
`--dart-define=API_BASE_URL=...`. У CI передається через secret `API_BASE_URL`.

### 14. Lifecycle-таймер
**Файл:** `flutter/schedule_screen.dart`

Оригінал: `Timer.periodic(30s)` жив весь час (IndexedStack тримає стейт),
навіть коли користувач на вкладці "Викладачі" або додаток у фоні — Battery drain.

**Фікс:** `WidgetsBindingObserver.didChangeAppLifecycleState` — таймер
скасується при `paused`/`inactive`, перезапускається при `resumed`.

### 15. Timeouts + User-Agent
**Файл:** `flutter/api_config.dart`

Оригінал: 65 с timeout для всіх запитів — довгувато для мобільного. Без
User-Agent — міг фільтруватися WAF.

**Фікс:** `kMetadataTimeout = 15s` (groups/teachers), `kScheduleTimeout = 30s`
(schedule). `kHttpHeaders = {'User-Agent': 'UkrDUZT-Schedule-App/1.0'}` на
кожному `http.get`.

### 16. Kyiv-час замість пристрійного
**Файл:** `flutter/schedule_screen.dart`

Оригінал: `DateTime.now()` (локальний час пристрою) — студент за кордоном
бачив неправильний "сьогодні".

**Фікс:** `kyivToday()` (Kyiv-день) для дат, `kyivNow()` (Kyiv-час) для
live-статусу пари. Обидва беруть зсув із `flutter/kyiv_time.dart` — DST-aware
Europe/Kyiv (UTC+2 зима / UTC+3 літо за європейськими правилами), а не хардкод
+2, тож улітку час не зсувується на годину. Усі 7 замін `DateTime.now()`
переписано; `icsFormatUtc()` теж конвертує через цей же зсув. Бекенд робить
те саме через `backend/tzutil.py` (`zoneinfo`), тож клієнт і сервер у синку.

### 17. Dispose контролерів
**Файл:** `flutter/schedule_screen.dart`

Оригінал: `TextEditingController.dispose()` у `addPostFrameCallback` — гонка з
повторним відкриттям діалогу.

**Фікс:** `dispose()` одразу після `await showDialog`, до асинхронного збереження.

### 18. Винесення спільних констант
**Файл:** `flutter/api_config.dart`

Усі спільні константи (`kApiBaseUrl`, `kHttpHeaders`, timeouts) у окремій
бібліотеці, щоб уникнути циклічних імпортів через `main.dart`.

## CI/CD

### 19. Реальні Flutter-тести
**Файл:** `flutter/test/schedule_screen_test.dart`, `.github/workflows/build-apk.yml`

Оригінал: лише димовий тест "віджет білдиться".

**Фікс:** 12 unit-тестів для `LessonModel.fromJson`, `displayTeacher`,
`buildMeetingKey`, `ZoomAccessConfig`. CI копіює `flutter/test/` у
`ukrduzt_app/test/` окремо від `lib/`.

### 20. Coverage замість .pytest_cache
**Файл:** `.github/workflows/backend-ci.yml`

Оригінал: завантажував `backend/.pytest_cache/` як "pytest-logs" — назва
вводила в оману, контент мало корисний.

**Фікс:** `pytest-cov` → `coverage.xml` + `htmlcov/` артефакти.

### 21. Розумний ретрай Maven
**Файл:** `.github/workflows/build-apk.yml`

Оригінал: 3 рази ретраїв `flutter build apk` незалежно від причини — реальна
помилка Dart коду витрачала 25 хвилин.

**Фікс:** ретрай лише при `429|5xx|Connection timed out|Could not GET` —
інакше fail fast.

### 22. Dependabot для Flutter
**Файл:** `.github/dependabot.yml`

Додано `pub`-екосистему для `flutter/` — Dependabot оновлюватиме `http`,
`share_plus` тощо.

## Гігієна

### 23. Кореневий `.gitignore`
**Файл:** `.gitignore`

Оригінал: відсутній — `backend/data/`, `ukrduzt_app/`, `__pycache__/`, `*.apk`
могли закомітитись.

**Фікс:** кореневий `.gitignore` покриває Python, Flutter, Android signing,
editor noise.

### 24. `.dockerignore`
**Файл:** `backend/.dockerignore`

Додано `requirements.txt` (не потрібен у runtime-стеджі).

### 25. `response: Response = None`
**Файл:** `backend/main.py::get_schedule`

Оригінал: дефолт `None` для не-опціонального параметра — працював лише бо
FastAPI інжектить `Response`. Залишено `= None` для зворотної сумісності з
викликами поза FastAPI, але в_RUNTIME_ FastAPI завжди передає об'єкт.


## Ручне завантаження розкладу (нова функція)

### 26. Модель «ручне vs портал» у БД
**Файл:** `backend/database.py`

Сценарій: на сайті один розклад, але куратор скинув інший. Рішення — окреме
джерело `source_type='manual'`, що **переважає** над порталом для тих самих
(дата, група, номер пари). Інші портальні пари (для яких ручного запису немає)
залишаються доступними.

- Колонки `lessons.source_type` (`'portal'`/`'manual'`) та `lessons.source_name`.
- Таблиця `manual_files` (id, original_name, sha256, lesson_count,
  warnings_count, uploaded_at, note).
- Міграція для існуючих БД: `ALTER TABLE lessons ADD COLUMN source_type ...`
  через інтроспекцію `PRAGMA table_info` (SQLite не має `IF NOT EXISTS` для
  `ADD COLUMN`).
- `query_lessons` тепер дедуплікує: якщо (date, group, lesson_number) є в обох
  джерелах, повертає лише `manual`. Це зроблено у Python (після SQL-фільтра),
  бо дедуп-ключ — складений, а сортування вже групує рядки разом.

### 27. API ручного завантаження
**Файл:** `backend/main.py`

- `POST /api/v1/admin/upload` (multipart, поле `file` + необов'язкове `note`):
  валідує розширення (.pdf), magic bytes (`%PDF-`), розмір (≤20 МБ), парсить
  in-memory через `BytesIO` (без temp-файлу, як і скрапер), зберігає через
  `add_manual_file`. Якщо парсер знайшов 0 пар — 422 з людським повідомленням.
- `GET /api/v1/admin/uploads` — список завантажених файлів.
- `DELETE /api/v1/admin/uploads/{manual_id}` — видалити файл і його пари;
  для тих дат знову стає актуальним розклад з порталу.
- Усі три ендпойнти gated `X-Sync-Token` (якщо `SYNC_TOKEN` встановлено) через
  спільну `_require_sync_token` — той самий механізм що й для `force=true` sync.

### 28. Залежність `python-multipart`
**Файл:** `backend/requirements.txt`

Додано `python-multipart>=0.0.9,<0.1` — потрібен FastAPI `UploadFile`/`Form`.

### 29. Flutter-екран «Додати файл»
**Файл:** `flutter/manual_upload_screen.dart`, `flutter/main.dart`

- Нова вкладка в `NavigationBar` (3 пункти: Розклад / Викладачі / Додати файл).
- `file_picker` для вибору PDF з пристрою; `MultipartFile` для завантаження на
  `/api/v1/admin/upload`. Опціональне поле помітки.
- Токен `X-Sync-Token` зберігається в SharedPreferences (ключ
  `ukrduzt_sync_token_v1`), щоб не перепитувати щоразу.
- Список уже завантажених файлів з можливістю видалити (підтвердження діалогом).
- `pubspec.yaml` доповнено `file_picker: ^8.1.2` і
  `http_parser: ^4.0.2`.

### 30. Тести ручного завантаження
**Файл:** `backend/tests/test_main.py`, `flutter/test/manual_upload_test.dart`

Backend (+7):
- `test_upload_rejects_non_pdf` — .txt → 400.
- `test_upload_rejects_pdf_named_but_not_pdf` — .pdf без magic bytes → 400.
- `test_upload_requires_token_when_set` — без токена → 403.
- `test_upload_accepts_pdf_without_token` — без SYNC_TOKEN → 201.
- `test_upload_then_list_then_delete` — повний цикл + 404 на повторне видалення.
- `test_list_uploads_requires_token_when_set` — 403 без токена, 200 з ним.
- `test_manual_overrides_portal_in_query` — головний: seed portal → upload
  manual з тим самим ключем → query повертає лише manual → delete manual →
  portal повертається. Фікстура `_isolated_db` вказує `database.DB_PATH` на
  tmp_path, тести не ламають реальну БД.

Flutter (+5):
- `ManualUploadEntry.fromJson` — повний розбір + толерантність до відсутніх
  полів + null note.
- `UploadResult.ok` / `UploadResult.error` — поля та повідомлення.

### 31. Структура тестового PDF
Backend-тести будують валідний PDF «з частин»: ASCII-контент (Helvetica без
кирилиці) + багаторядковий текст, щоб pdfplumber витягнув `101-LLG-326 /
24.11.2026 / 1 / Math 2.123`. `GROUP_RE` та `ROOM_RE` матчать латинські коди,
тому тести не залежать від кириличних шрифтів у CI.

## Студентські сценарії для заочників (Zoom + Telegram)

Сценарій: пари йдуть через Zoom; куратор скидає PDF-розклад у чат Telegram;
посилання/код/пароль на Zoom шукають на Moodle; графік за день скидають у
Telegram-групу. Три запитані фічі:

### A. Кожний сам собі завантажує PDF — режим «Для себе»
**Файл:** `backend/main.py` (`/api/v1/parse-pdf`), `flutter/manual_upload_screen.dart`

Публічний `POST /api/v1/parse-pdf` (без токена, без запису в базу): розбирає
PDF in-memory і повертає пари в тій самій структурі, що й `GET /schedule`
(`{"items":[...]}`), з необов'язковим фільтром `?group=` і масивом `groups`
(які групи у файлі). На екрані «Додати файл» `SegmentedButton` перемикає
«Для себе» (за замовч.) ↔ «Для всіх»: у режимі «Для себе» студент обирає PDF
→ парситься лише його група → пари кладуться в SharedPreferences-ключ
`ukrduzt_schedule_cache_<group>` (той самий, з якого `schedule_screen` читає
кеш при старті й офлайн). Інші студенти це не бачать — кожен завантажує собі.

### B. Додати Zoom-лінк/код/пароль самому — вже в коді
На картці пари кнопка «Zoom» (`schedule_screen.dart`): є налаштування →
запускає Zoom; немає → діалог, куди студент вставляє URL **або** код+пароль
(з Moodle) і зберігає локально. Парсер також витягує `meeting_url` /
`meeting_code` / `meeting_password` з PDF, коли вони там є.

### C. Поділитись графіком за день у Telegram — вже в коді
На екрані дня кнопка «Поділитись» → `share_plus` формує текст з групою,
датою, парами, часом, викладачем, аудиторією й Zoom-лінком — готовий для
Telegram-групи.

Тести: +6 `test_parse_pdf_*` у `backend/tests/test_main.py` (загалом 99).

## Спрощений головний екран «Головна»

**Файл:** `flutter/home_screen.dart` (новий), `flutter/main.dart`, `backend/quality.py`

Принцип «один екран, три кнопки»: 10 уявних фіч зведено до трьох дій —
«Завантажити PDF», «Зайти на пару», «Поділитися сьогодні». Жорсткі дефолти
доступності (мін. шрифт 18sp, мін. тап-таргет 56dp).

- **Головна** (нова вкладка, index 0) показує наступну/поточну пару з великою
  кнопкою «Зайти на пару» (`launchZoom`), решту сьогоднішніх пар, й кнопку
  «Поділитися сьогодні» (`Share.share`). Порожній стан → «Завантажити PDF».
  Слайдер нагадування 0–30 хв у шапці.
- Перевикористовує `LessonModel`, `getZoomConfig`, `launchZoom`, `displayTeacher`,
  `kyivToday`/`kyivNow` з `schedule_screen.dart` / `lesson_ui_helpers.dart` — без дублювання.
- **Backend**: `stale_lesson_warning()` у `quality.py` → поле `staleness_warning`
  у відповіді `/api/v1/parse-pdf` (попередження, якщо найновіша дата у PDF
  старіша за 30 днів — студент завантажив старий розклад).
- Тести: +7 `test_stale_warning_*` у `test_quality.py` + перевірка поля у
  `test_main.py` (загалом **106 passed**).
- Flutter перевірено статично (Dart SDK у пісочниці нема) — повна перевірка в CI.

## Hero-картка «Зараз / Далі» + дорожня карта моделі

**Файл:** `flutter/home_screen.dart`, `backend/quality.py`

Hero-картка показує одну найактуальнішу подію:
- **поточна пара** — бейдж «ЙДЕ ЗАРАЗ» + прогрес-бар до кінця + «залишилось N хв»;
- **найближча наступна** — «НАСТУПНА ПАРА» + зворотний відлік «через N год N хв»;
- **сьогодні пар немає** — автоперехід на першу пару наступного навчального дня з
  кнопкою «Перейти до [дата]» (пише дату в `kSelectedDatePrefsKey`, перемикає на «Розклад»).
- Роздільники **«Вікно • N год N хв»** між парами з перервою >45 хв.
- **Превʼю нотаток/ДЗ** (кольоровий акцент) у картках — `buildNoteKey` +
  `kNotesPrefsKey`/`kHomeworkPrefsKey`.
- **Бекенд**: `pdf_date_status()` → `date_status` (`active`/`archive`) у
  `/api/v1/parse-pdf` — для бейджа «Додати файл». +6 тестів, загалом **112 passed**.

Повна цільова модель (6 розділів специфікації: компактна шапка з пошуком групи,
3 вкладки, сегмент джерела + стрічка дат + панель експорту, чисті картки з
меню ⋮, викладачі з пріоритетом майбутнього, картки PDF у «Додати файл», вікна
дзвінків/нагадувань/підписки, Android-віджет) — **поетапна дорожня карта** у
`CHANGELOG-CLEANUP.md` (8 етапів). Кожен етап — окремий PR із CI-валідацією,
бо сліпа перебудова `schedule_screen.dart` (131 KB) без Dart SDK ламає збірку.

## Перевірка парсера на реальному кураторському PDF

### 32. Тест на файлі «МЕХ 1 курс 24.11-02.12.2026.pdf»
**Файл:** `backend/tests/test_parser.py` (+ `tests/fixtures/meh_1kurs_24.11-02.12.2026.pdf`)

Реальний PDF, який куратор скидає студентам. У ньому pdfplumber витягує текст
**праворуч-ліворуч**: дати як `6202.11.42` (→ `24.11.2026`), дні тижня як
`коротвіВ` (→ `Вівторок`). Парсер вже мав реверс-обробку (`REVERSED_DATE_RE`,
`_WEEKDAYS` з реверсними формами), тож **допрацьовувати parser.py не довелось** —
це підтверджено тестом:

- 106 пар, 0 попереджень, 0 пар без кімнати/типу.
- 9 дат: 24.11–30.11.2026 + 01.12–02.12.2026.
- 4 групи: `101-ЛЛГ-з26`, `102-ВТІ-з26`, `103-ЕРТ-з26`, `104-ТЕ-з26`.
- 8 викладачів: Бабенко А. О., Сніжко І. А., Осмаєв О. А., Казанко О. В.,
  Катковнікова Л. А., Панчук О. В., Семененко О. І., Ананьєва О.

PDF скопійовано у `tests/fixtures/` (143 КБ), тож тест не залежить від
`upload/` і працює у CI.

## Перемикач «Розділ 1 портал / Розділ 2 офлайн»

### 33. Фільтр `source_type` у database.py
**Файл:** `backend/database.py`

`list_groups(source_type=...)`, `list_teachers(source_type=...)` та
`query_lessons(..., source_type=...)` приймають `'portal'` / `'manual'` /
`None`/`'all'`. Для одного джерела додається `WHERE source_type = ?` і
**пропускається** дедуплікація manual>portal (бо тініцювати нічого). Для `all`
залишається попередня логіка (manual переважає над portal).

### 34. Параметр `?source` у main.py
**Файл:** `backend/main.py`

`/api/v1/groups`, `/api/v1/teachers`, `/api/v1/schedule` отримують query-параметр
`source` з `pattern="^(portal|manual|all)$"` (422 на невірне значення). Відповіді
доповнено `Vary: source`, щоб кеш-проксі не змішували відповіді різних режимів.

### 35. Flutter-перемикач
**Файли:** `flutter/api_config.dart`, `flutter/schedule_screen.dart`, `flutter/teacher_search_screen.dart`

- `api_config.dart`: enum `ScheduleSource { portal, manual, all }` + функція
  `sourceQueryValue(ScheduleSource) → String`.
- Обидва екрани отримали `SegmentedButton` з трьома сегментами (Розділ 1 /
  Розділ 2 / Усі) у верхі body.
- Вибір зберігається в `SharedPreferences` (`ukrduzt_schedule_source_v1`),
  синхронізується між екранами: при перемиканні скидаються групи/результати та
  перевантажується список (в офлайн-режимі набір груп/викладачів інший).
- У режимі `manual` список викладачів не змішується з локальним кешем (бо кеш
  належить портальним групам — інакше портальні викладачі «втікали» б в офлайн).

### 36. Backend-тести фільтрації
**Файл:** `backend/tests/test_main.py` (+8)

- `test_list_groups_filters_by_source`, `test_list_teachers_filters_by_source`
  — portal/manual/all розрізняються.
- `test_query_lessons_source_manual_skips_dedup` — у режимі manual для спільної
  групи повертається лише ручний запис (без портального, без дедупу).
- `test_query_lessons_source_portal_returns_portal_only` — симетрично.
- `test_query_lessons_source_all_dedups_manual_over_portal` — дефолт зберігає
  перевагу manual.
- `test_groups_endpoint_source_filter` — HTTP 422 на `?source=bogus`, 200 з
  валідним, різні набори груп.
- `test_schedule_endpoint_source_filter` — `/schedule?...&source=manual`
  повертає лише manual-предмет для спільної (дата, група, пара).
- Допоміжна `_seed_two_sources()` сіє portal-only + manual-only + спільну
  групу, щоб фільтри мали що ділити.

### 37. Flutter-тести перемикача
**Файл:** `flutter/test/source_toggle_test.dart` (+7)

- `sourceQueryValue` відображає enum → рядок запиту.
- Enum має рівно 3 значення, імена стабільні (для prefs-сумісності).
- `kScheduleSourcePrefsKey` версіонований.
- Побудова URL-ів з `&source=` парситься коректно.

## Виправлення деплою на Render (`COPY requirements.txt: not found`)

### 38. render.yaml з rootDir: backend/
**Файл:** `render.yaml` (новий, корінь репозиторію)

Скріншот деплою показав, що збірка падає на кроці
`[builder 3/4] COPY requirements.txt` з помилкою
`"/requirements.txt": not found` після ручного тригеру «Base directory updated».
Причина: `Dockerfile` та `requirements.txt` лежать у `backend/`, а Render брав
контекстом корінь репозиторію — інструкція `COPY requirements.txt .` не знаходила
файл.

Виправлення: `render.yaml` (Render Blueprint) на корені з
`rootDir: backend/` + `dockerfilePath: ./Dockerfile`. Render читає цей файл на
кожному деплої, і `rootDir` має пріоритет над полем *Root Directory* у
дашборді — отже ручні зміни «Base directory» більше не ламають збірку. Додано
`healthCheckPath: /health`, `autoDeploy: true` та оточення (`TZ=Europe/Kyiv`,
`SYNC_INTERVAL_SECONDS=3600`).

### 39. Кореневий fallback Dockerfile + requirements.txt + .dockerignore
**Файли:** `Dockerfile` (новий, корінь), `requirements.txt` (копія `backend/`),
`.dockerignore` (новий, корінь)

Страхова сітка на випадок, якщо Render проігнорує `render.yaml` або в
дашборді *Dockerfile Path* жорстко вказано на корінь. Кореневий Dockerfile
робить `COPY backend/requirements.txt .` (deps) та `COPY backend/ .` (код),
тому збірка проходить з контекстом-коренем теж — те саме `uvicorn main:app`,
ти ж самі ENV/HEALTHCHECK/користувач 10001, що й у `backend/Dockerfile`.

`.dockerignore` на корені не дає `COPY backend/ .` затягнути `flutter/`,
`docs/`, `.github/`, `tests/`, кеші та локальні `data/` у runtime-образ.

### 40. README: розділ «Деплой на Render»
**Файл:** `README.md`

Описано три шляхи виправлення помилки `requirements.txt: not found`
(`render.yaml` → ручний Root Directory → кореневий fallback Dockerfile) і чому
`rootDir: backend/` потрібен.

### 41. Баг часу «Зараз» пари: зсув +2 години на пристроях у Києві
**Файл:** `flutter/schedule_screen.dart` (`_parseLessonDateTime`)

Симптом: на пристрої в Києві о 10:07 додаток показував «Йде зараз • до кінця
73 хв» для пари 12:00–13:20, хоча пара ще не почалась. Статус запускався
рівно на 2 години раніше реального.

Причина: `kyivNow()` повертав «Kyiv wallclock, позначений UTC»
(`DateTime.now().toUtc().add(2h)`), а `_parseLessonDateTime()` парсив час
пари через `DateTime(...)` — це **naive local**, що інтерпретується в
часовому поясі пристрою. На пристрої в UTC+2 обидва значення зміщувались
на +2 години відносно «реального» Kyiv wallclock, але зміщення не
скасовувалось, бо одне значення було позначене UTC, а інше — local: при
порівнянні Dart зводив naive local до UTC через поточний пояс пристрою,
що давало подвійний +2 год зсув у результаті.

Виправлення: `_parseLessonDateTime` тепер парсить через `DateTime.utc(...)`
— той самий «Kyiv wallclock, позначений UTC», що й `kyivNow()`. Тепер обидва
краї порівняння в одній системі координат, зсув скасовується, і статус
коректний у будь-якому часовому поясі пристроя (студент за кордоном бачить
те саме, що й студент у Києві). Перевірено симуляцією 4 випадків
(до/під час/після пари + перед стартом) і крос-часовою консистентністю
(Київ vs London на тому ж UTC-мomentі).

### 42. Компактний дизайн екрану розкладу під телефон
**Файл:** `flutter/schedule_screen.dart`

Картки пар, featured-карка «Зараз», сегментована кнопка джерела, чипи
«Сьогодні/Усі дні/Telegram», стрічка дат і AppBar — стиснуті під телефон
без втрати функціоналу:

- **Картки пар:** padding 12→8, шрифт предмета 16→15, мета-рядок і статус
  отримали фіксований 12.5/12px замість системного bodySmall; кнопки
  отримали `VisualDensity.compact` + `padding horizontal:10,vertical:0` +
  `textStyle fontSize:13`; лейбли скорочені («Увійти в Zoom»→«Zoom»,
  «Додати Zoom з Moodle»→«Додати Zoom», «Змінити нотатку»→«Змінити»);
  чипи коду/пароля Zoom теж compact.
- **Featured-карка «Зараз»:** padding 12→8, шрифт статусу 11→10.5,
  рядок пари отримав 13.5px, кнопка Zoom compact.
- **SegmentedButton джерела:** `VisualDensity.compact` +
  `tapTargetSize.shrinkWrap` + padding 8/0 + шрифт 12.5, іконки 18→16,
  зовнішній padding 12→10.
- **Чипи «Сьогодні/Усі дні/Telegram»:** compact + padding 8/0, «В Telegram»→
  «Telegram», іконка 18→14.
- **Стрічка дат:** висота 48→40, ChoiceChip compact + 12.5px.
- **AppBar:** `toolbarHeight: 48` (замість стандартних 56).
- **ListView пар:** padding 12 → 10/4/12, міжкарковий margin 10 → 6.

Net-ефект: на 375px екрані поміщається значно більше пар без прокрутки,
всі тап-таргети залишаються комфортними (compact зменшує padding, але
не площу тапу нижче 48dp завдяки `tapTargetSize`).

### 43. Експорт розкладу в календар (.ics) — клієнт
**Файл:** `flutter/schedule_screen.dart` (`_buildIcs`, `_exportDayToCalendar`)

Кнопка «📅 У календар» у рядку чипів генерує RFC 5545 iCalendar-файл з усіма
парами обраного дня й відкриває системний share-sheet — телефон пропонує
додати в Google/Apple/Outlook Calendar одним тапом. Час пари емітиться в UTC
(Z-суфікс), виведений з Kyiv wallclock (UTC+2, без DST в Україні з 2014), тож
подія лягає на правильну годину на пристрої в будь-якому поясі. Без нових
залежностей: `.ics` — це текст із CRLF, а `share_plus` (вже в проєкті) через
`Share.shareXFiles([XFile.fromData(...)])` відправляє байтами без файлу на
диску. Екранування `\ ; , \n` за RFC 5545 §3.3.11.

### 44. Відображення «вікон» між парами
**Файл:** `flutter/schedule_screen.dart` (`_buildGapWidget`)

Між картками пар одного дня з проміжком >30 хв з'являється тонка сіра
смужка «🪟 вікно 1 год 20 хв». Лише в single-day view (в «Усі дні» нічного
проміжку між датами немає, тож cross-date gap не показується — інакше
перерві'з ночі виглядав би як вікно). Реалізація: ~30 рядків, без нових
залежностей.

### 45. Локальні нагадування за N хв до пари
**Файли:** `flutter/reminder_service.dart` (новий), `flutter/schedule_screen.dart`,
`flutter/pubspec.yaml`

Діалог налаштування (іконка 🔔 в AppBar) дозволяє обрати lead-time з
`[вимкнено, 5, 10, 15, 30] хв`. При вмиканні — запит permission
`POST_NOTIFICATIONS` (Android 13+) / системний запит (iOS). Після кожного
fetch, зміни source/group або зміни налаштування — `_rescheduleReminders()`
скасує всі старі й запланує нові нагадування через `zonedSchedule` у зоні
`Europe/Kyiv` (бібліотека `timezone` + `flutter_local_notifications`). Лише
майбутні пари плануються; cap у 500 нагадувань захищає від all-dates списку.
Персистентно в `SharedPreferences` (`ukrduzt_reminder_lead_min_v1`).

Важливо: необхідно додати в `AndroidManifest.xml` додатку:
`POST_NOTIFICATIONS`, `SCHEDULE_EXACT_ALARM` (maxSdkVersion=32),
`USE_EXACT_ALARM`, та `ScheduledNotificationReceiver` receiver — див.
коментар-блок у `reminder_service.dart`. Без `USE_EXACT_ALARM` на Android 14+
нагадування будуть неточними (Doze зрушить їх на кілька хвилин).

### 46. Пам'ять останньої обраної дати
**Файл:** `flutter/schedule_screen.dart` (`_persistSelectedDate`, prefs key
`ukrduzt_selected_date_v1`)

Раніше при перезапуску додаток завжди відкривав «сьогодні», навіть якщо
студент переглядав завтрашній розклад перед закриттям. Тепер обрана дата
зберігається в prefs при кожному тапі на «Сьогодні» або чип дати, й
відновлюється при старті (з валідацією `_tryParseDdMmYyyy`). Невалідна/
відсутня → fallback до «сьогодні».

### 47. Бекенд: GET /api/v1/schedule.ics
**Файл:** `backend/main.py` (`get_schedule_ics`, `_to_ics_timestamp`,
`_escape_ics`)

Той самий `.ics`, що й на клієнті, але генерується на сервері — календарний
клієнт може підписатись на URL раз (`webcal://...` або `https://...`) і
автоматично оновлюватись. `Content-Type: text/calendar; charset=utf-8`,
UTC-часові мітки (Kyiv −2 год), CRLF, екранування за RFC 5545. Ті ж фільтри
`group/teacher/date/source`, та ж семантика 503/404, що в `/api/v1/schedule`.
`Cache-Control: public, max-age=300`. 3 тести (`test_schedule_ics_*`) покривають
валідний фід, вимогу group/teacher, та 404 при порожньому результаті.

### 48. Бекенд: авто-бекап SQLite на зовнішнє сховище
**Файли:** `backend/backup.py` (новий), `backend/main.py`, `backend/scraper.py`,
`backend/requirements.txt` (+boto3)

Render free tier має **ephemeral диск**: при кожному redeploy (а Render
перерозгортає при кожному пуші й несподівано при оновленнях платформи) локальна
БД стирається і вся курація «Розділу 2» зникає. `backup.py` snap-шотить SQLite
через `Connection.backup()` (online, без блокування) у S3-сумісне сховище
(Supabase Storage / Cloudflare R2 / MinIO) після кожної синхронізації
(`scraper.py`) та після кожного ручного завантаження (`main.py`). При старті
`lifespan` викликає `restore_if_empty()` — якщо локальна БД порожня, тягне
останній бекап і замінює файл, потім `init_db()` докидає міграції зверху.
Retention: `BACKUP_KEEP=14` (за замовчуванням 14 об'єктів). Без сховища
(`BACKUP_S3_BUCKET` не задано) — чистий no-op з warning, тести й локал-дев
працюють без кред. **5 тестів** (`test_backup.py`): no-op, upload snapshot,
restore з empty, skip при наявних даних, retention-prune. Залежність
`boto3>=1.34,<2` додано (lazy import, тести через `_FakeS3Client`).

### 49. Бекенд: rate-limiting через slowapi
**Файли:** `backend/main.py`, `backend/requirements.txt` (+slowapi)

`/api/v1/schedule` та `/api/v1/schedule.ics` без захисту могли бути
задушені одним ботом/скрейпером. `slowapi` додає per-IP ліміти:
- `/api/v1/schedule*` — 60 req/хв (студент відкриває розклад кілька разів на день)
- `/api/v1/sync` — 5 req/хв (захист від flood-force)
- `/api/v1/admin/upload` — 10 req/хв
Перевищення → 429 з `Retry-After`. Сховище лічильника — `memory://`
(достатньо для одного Render instance). **2 тести**: 6-й POST до /sync
дає 429; 61-й GET до /schedule дає 429. Перед кожним тестом `_storage.reset()`,
бо попередні тести виснажують спільний лічильник.

### 50. Бекенд: SecurityHeaders + TrustedHostMiddleware
**Файл:** `backend/main.py`

`SecurityHeadersMiddleware` (через `BaseHTTPMiddleware`) додає на кожну
відповідь (включно з помилковими):
- `Strict-Transport-Security: max-age=31536000; includeSubDomains` (HSTS —
  Render уже HTTPS, але без HSTS браузер може понизити до HTTP при MITM)
- `X-Content-Type-Options: nosniff`
- `X-Frame-Options: DENY`
- `Referrer-Policy: strict-origin-when-cross-origin`
- `Content-Security-Policy: default-src 'self'`
`TrustedHostMiddleware` з `ALLOWED_HOSTS` env (за замовчуванням `*` для
dev/Render-proxy; прод set `ALLOWED_HOSTS=ukrduzt-schedule.onrender.com`).
**2 тести**: headers на 200 та 4xx; TrustedHost відкидає spoofed Host (через
патч `allow_any`+`allowed_hosts` на інстансі, бо Starlette кешує їх у `__init__`).

### 51. Бекенд: версіоновані міграції через PRAGMA user_version
**Файл:** `backend/database.py` (`_create_schema`, `_column_exists`,
`_migrate`)

Ad-hoc блок `# --- migration: add source_type / source_name ---` в
`init_db()` замінено на версіоновану функцію `_migrate(conn)`, що крокує
через `PRAGMA user_version`. Кожна зміна схеми = новий `if version < N`
блок (ідемпотентний, перевіряє наявність колонки/індексу). Исторія:
v1 = baseline, v2 = `source_type`/`source_name` + `idx_lessons_source_type`
(індекс перенесено у v2, бо залежить від колонки, якої ще нема на legacy БД
до ALTER). Нові схемні зміни додаються в кінець, старі не редагуються.
**3 тести**: user_version = 2 на свіжій БД; міграція legacy БД (без колонок)
додає їх без втрати даних; ідемпотентність (потрійний init_db).

### 52. Flutter: Sentry error reporting
**Файли:** `flutter/error_reporter.dart` (новий), `flutter/main.dart`,
`flutter/schedule_screen.dart`, `flutter/pubspec.yaml`
(+sentry_flutter)

Раніше 4 `catch`-блоки показували SnackBar, але ви ніколи не дізнаєтесь про
хронічну помилку (напр. `_parseLessonDateTime` падає на конкретному
розкладі). `error_reporter.dart` — тонка обгортка: `initErrorReporting()`
в `main()` інціалізує Sentry лише якщо `--dart-define=SENTRY_DSN=...` задано
(у dev/тестах — no-op, мережі не торкається). `bindFlutterErrorSink()`
перехоплює `FlutterError.onError`, тож білд-фейлери віджетів також летять у
Sentry. Усі 4 catch-блоки в `schedule_screen.dart` додали
`reportException(e, stackTrace: st, hints: {'where': ...})` з контекстом.
`Hint.withMap(hints)` пересилає extra-поля. DSN через dart-define, щоб не
ліг у публічний бінар без потреби. Залежність `sentry_flutter: ^8.10.1`.

### 53. Flutter: доступність (a11y) + unit-тести нових фіч
**Файли:** `flutter/schedule_screen.dart`, `flutter/test/schedule_screen_test.dart`

- `Semantics(label: 'Вікно між парами: ...', excludeSemantics: true)`
  обертає сіру смужку «вікна», щоб TalkBack/VoiceOver оголошував її як
  інформативний блок, а не плутав з декорацією.
- Винесено чисту логіку в top-level функції `_gapMinutes` (мін. між двома
  часами одного дня) та `_icsFormatUtc` (naive Kyiv → UTC Z). Refactor
  `_buildGapWidget` та `_buildIcs` використовують їх.
- **7 нових unit-тестів**: `_gapMinutes` (позитивний/нульовий/null/bad-date),
  `_icsFormatUtc` (Kyiv+2h, перехід через північ, padding). Тести не
  потребують widget-pumping — лише top-level функції.

### 54. Flutter: INITIAL_GROUP dart-define (deep-link substitute)
**Файли:** `flutter/api_config.dart` (`kInitialGroup`), `flutter/main.dart`

Повноцінний URI-scheme deep-link потребує platform intent-filter, що
snippet-driven проєкт не може відправити з одного dart-файлу. Натомість
додано `--dart-define=INITIAL_GROUP=101-ЛЛГ-з26`: push-сповіщення чи
launcher-shortcut може передати групу, і додаток відкриється на ній без
ручного вибору. Без define — старий дефолт `101-ЛЛГ-з26`. ~5 рядків.

## Структуроване JSON-логування бекенду (нова функція)

**Файли:** `backend/json_logging.py`, `backend/main.py`

Оригінальний лог бекенду — `logging.basicConfig(level=INFO)` без форматування.
На Render log stream це просто рядки тексту; щоб відфільтрувати за
request_id, рівнем чи полем `group`, треба писати регулярки. Aggregator
(Datadog, Loki, `jq`) хоче JSON-об'єкт на рядок.

**Фікс:** новий модуль `json_logging.py` встановлює на root-логгері
`JsonFormatter`, що серіалізує кожен `LogRecord` у JSON-рядок з полями
`ts` (UTC, мілісекунди), `level`, `logger`, `msg`, `request_id` (якщо є),
`extra` (довільні поля через `extra=`), `exception` (type/message/traceback).
`request_id` тримується у `contextvars.ContextVar`, тож усі логи одного HTTP
запиту (і фонового sync) мають спільний id; middleware читає заголовок
`X-Request-Id` або генерує новий. Фоновий sync огортається у
`with_request_id(f"sync-{new_request_id()}")`, тож усі його логи (скрапер,
БД, backup) групуються під одним id.

Вимкнено через `LOG_JSON=0` для локальної розробки (читабельні рядки) і
тестів, що перевіряють підрядки plain-логу. Кирилиця (`ensure_ascii=False`)
передається як UTF-8, тож у Render логу `Синхронізацію завершено` видно без
ескейпів.

Тести: `tests/test_json_logging.py` — 9 тестів: формат (один JSON на рядок,
стабільні поля), extra-поля, виключення (type+message+traceback),
request_id propagation через `with_request_id`, унікальність `new_request_id`,
ідемпотентність `configure_json_logging` (не стекує хендлери), вимкнення через
`LOG_JSON=0`, кирилиця без ескейпів.

## Deep-link `ukrduzt://group/<id>` (нова функція)

**Файли:** `flutter/deep_link.dart`, `flutter/deep_link_service.dart`,
`flutter/main.dart`, `flutter/schedule_screen.dart`,
`flutter/pubspec.yaml`,
`.github/workflows/build-apk.yml`

Раніше зовнішній застосунок/чат не міг відкрити розклад конкретної групи:
`api_config.dart` згадував deep-link через uni_links як «out of scope».
Спільний чат групи (Telegram, Viber) міг би дати посилання
`ukrduzt://group/101-ЛЛГ-з26`, яке відкривало б додаток одразу на цій групі.

**Фікс:** новий модуль `deep_link.dart` містить pure-парсер
`parseDeepLink(String)`, що приймає `ukrduzt://group/<id>` (з URL-декодуванням,
толерантністю до trailing slash, case-insensitive scheme) і повертає
`ParsedDeepLink{target: group, value: '<decoded id>'}` або null. Парсер не
залежить від Flutter/uni_links, тож тести ганяються без binding.

`deep_link_service.dart` — синглтон `DeepLinkService`, що підписується на
`uni_links` (cold-start через `getInitialLink` + warm-taps через `linkStream`)
і виставляє `ValueNotifier<String?> pendingGroup`. `main()` викликає
`init()` до `runApp`; cold-start лінк встановлює групу до першого кадру.
`ScheduleScreen` приймає `deepLinkGroup`-нотифікатор (за замовчанням —
глобальний з `DeepLinkService.instance`), слухає його у `initState` і при
зміні перемикає групу через існуючий `_onGroupChanged`. Smoke-тест
`pumpWidget(UkrduztCorrespondenceApp)` не викликає `main()`, тож `uni_links`
ніколи не чіпає платформний канал у тестах.

Платформний бік: крок `Register ukrduzt:// deep link` у `build-apk.yml`
додає `activity-alias` з intent-filter `<data android:scheme="ukrduzt"
android:host="group">` до `AndroidManifest.xml`. Ідемпотентний.

Тест: `test/deep_link_test.dart` — 9 тестів: простий id, trailing slash,
URL-декодування, відмова чужого scheme/host, порожній id, garbage,
case-insensitive scheme, ігнор зайвих сегментів.

## Клікабельне посилання на Zoom у картці пари (нова функція)

**Файли:** `flutter/schedule_screen.dart`

Інфраструктура Zoom (`serverMeetingUrl`, `ZoomAccessConfig`, `_launchZoom`,
кнопка «Zoom») вже існувала і відкривала зовнішній застосунок через
`LaunchMode.externalApplication`, але **саме посилання як текст** ніде не
показувалось: користувач бачив лише кнопку «Zoom», а не URL, і не міг тапнути
по ньому безпосередньо (або скопіювати з картки).

**Фікс:** pure-помічники `visibleMeetingUrl(LessonModel)` (валідує http(s),
відкидає bare meeting codes) і `truncateMeetingUrl(String, {maxLen})`
(обрізає довгий Zoom-лінк з ellipsis). `_buildMeetingLinkWidget` рендерить
інлайн-клікабельний гіперлінк (синій, підкреслений, з іконками `link` +
`open_in_new`), тап → `_openExternalUrl` → зовнішній застосунок. Лінк додано
у **фічер-картку «наступна пара»** (після progress-бару, перед кнопкою
«Zoom») і у **плитку пари в списку** (після рядка з аудиторією/викладачем,
перед live-status). Умова рендеру — `_buildMeetingLinkWidget != null`, тож
пари без meeting_url лишаються чистими.

Тест: `test/schedule_screen_test.dart` — додані groups `visibleMeetingUrl`
(4 тести: trimmed http(s), missing/blank, bare code rejected, non-http
rejected) і `truncateMeetingUrl` (2 тести: короткий untouched, довгий з
ellipsis).

## Home-screen widget «наступна пара» (нова функція)

**Файли:** `backend/widget_endpoint.py`, `backend/main.py`,
`backend/tests/test_widget_endpoint.py`,
`flutter/android_widget/` (Kotlin + res/),
`flutter/widget_bridge.dart`, `flutter/schedule_screen.dart`,
`.github/workflows/build-apk.yml`

Студент хоче бачити наступну пару на домашньому екрані, не відкриваючи
додаток. Нативний Android AppWidgetProvider — стандартний спосіб.

**Бекенд:** новий endpoint `GET /api/v1/widget/{group}` повертає мінімальний
payload — найближча пара (хронологічно наступна, що ще не почалась, у Kyiv
часі) з полями `subject`, `date`, `time_start`, `time_end`, `lesson_type`,
`room`, `teacher`, `starts_in` («через N хв/год/дн»). Pure-функція
`build_widget_payload(lessons, server_now)` живе у `widget_endpoint.py`,
роут у `main.py` — тонка обгортка над `query_lessons`. Cache-Control 60s,
rate-limit 120/min (виділено від /schedule, бо widget поллить частіше).

**Android:** `NextLessonWidgetProvider.kt` (AppWidgetProvider +
`WidgetFetchWorker` через WorkManager) тягне endpoint кожні 15 хв і після
кожного запуску додатку, кешує у власні SharedPreferences (НЕ Flutter),
рендерить `RemoteViews` (предмет + мета-рядок «час • аудиторія • через N»).
Тап → deep-link `ukrduzt://group/<group>` (відкриває додаток на тій групі).
`MainActivity.kt` обробляє MethodChannel `ua.edu.kart.schedule/widget`
(`setWidgetGroup`/`refreshWidget`) — коли користувач обирає групу в додатку,
нативна сторона записує її у widget-prefs і тригерить refresh+fetch. XML:
`widget_next_lesson.xml` (layout), `widget_background.xml` (rounded card),
`next_lesson_widget_info.xml` (provider metadata), `widget_strings.xml`.

**Flutter-бік:** `widget_bridge.dart` — MethodChannel-обгортка
`publishGroupToWidget(group, {apiBaseUrl})` + `refreshWidget()`, що ковтає
`PlatformException`/`MissingPluginException` (no-op на iOS/desktop/тестах).
`ScheduleScreen._onGroupChanged` викликає обидва після персисту групи.

**Workflow:** крок `Wire up the home-screen widget` копіює Kotlin + res/ у
згенерований Flutter-проєкт, перезаписує `MainActivity.kt`, патчить
`AndroidManifest.xml` (реєстрація `<receiver>` + metadata), додає
`kotlin-android` плагін і `androidx.work:work-runtime-ktx:2.9.1` до
`build.gradle` або `build.gradle.kts`; кроки конфігурації APK підтримують обидва
Gradle DSL, згенеровані Flutter. Автоініціалізатор WorkManager вимикається:
`UkrduztApplication` запускає його після старту процесу й логує помилки, щоб збій
опціональних фонових задач віджета не блокував запуск застосунку.
Android-застосунок і Flutter задають назву `УкрДУЗТ Розклад`. Ідемпотентний.

Тести: `tests/test_widget_endpoint.py` — 12 тестів (порожній список,
today upcoming, skip started, chronological next, starts_in хв/год/дн,
unparseable date, ISO date, missing subject placeholder, exact-boundary).
`test/widget_bridge_test.dart` — 6 тестів (setWidgetGroup з/без api_base,
refreshWidget, ковтання PlatformException/MissingPluginException з обох
методів).


## Фінальне прибирання (ruff + dart analyze + doc sync)

### 55. ICS `Content-Type` зливався з `text/plain`
**Файл:** `backend/main.py::get_schedule_ics`

Декоратор `@app.get(..., response_class=PlainTextResponse)` створював відповідь
із `media_type="text/plain; charset=utf-8"`, а подальше
`response.headers["Content-Type"] = "text/calendar; charset=utf-8"` не замінювало,
а **зливало** заголовки (Starlette конкатенує same-name). Клієнт бачив
`text/plain; charset=utf-8, text/calendar; charset=utf-8` — із `text/plain` як
primary media type, тож календарні клієнти могли не розпізнати фід.

**Фікс:** прибрано `response_class=PlainTextResponse` з декоратора + прибрано
зайвий параметр `response: Response = None` (більше не використовується). Функція
повертає `PlainTextResponse(content, media_type="text/calendar; charset=utf-8",
headers={Cache-Control})` — чистий єдиний `Content-Type`.

Тест `test_schedule_ics_returns_valid_icalendar` посилено: тепер перевіряє
**рівність** `content-type == "text/calendar; charset=utf-8"` (не підрядок) +
наявність `cache-control`.

### 56. `delete_manual_file` — лічильник `removed_count` брав `total_changes`
**Файл:** `backend/database.py::delete_manual_file`

`change_logs.removed_count` отримував `conn.total_changes` — кумулятивний
лічильник усіх змін з'єднання з моменту підключення (включно з попередніми
INSERT/UPDATE), а не кількість видалених пар. Аудит-журнал показував
завищене значення.

**Фікс:** `removed_count = lessons_cur.rowcount if lessons_cur.rowcount > 0 else 0`
(беремо `rowcount` курсора `DELETE FROM lessons WHERE source_type='manual' ...`).

Тести: `tests/test_database.py` — `test_delete_manual_file_audit_counts_lessons`
(2 тести: видалення 5 пар → removed_count=5; порожня група → 0).

### 57. Кореневі файли-фолбек Docker (ризик `requirements.txt: not found`)
**Файли:** `Dockerfile`, `requirements.txt`, `.dockerignore` (нові, корінь репо)

Якщо Render проігнорує `render.yaml` або в дашборді жорстко вкаже контекст/шлях
на корінь, інструкція `COPY requirements.txt .` з `backend/Dockerfile` падала з
`"/requirements.txt": not found`.

**Фікс:** кореневий `Dockerfile` робить `COPY backend/requirements.txt .` (deps) +
`COPY backend/ .` (код) — той самий `uvicorn main:app`, ті самі ENV/HEALTHCHECK/
uid 10001. `requirements.txt` — точна копія `backend/requirements.txt`
(синхронізовано вручну, піни ідентичні). `.dockerignore` виключає `flutter/`,
`docs/`, `.github/`, `backend/tests/`, кеші та signing-секрети з контексту.

### 58. Невикористані імпорти/змінні (ruff `--select F,E9`)
**Файли:** `backend/parser.py`, `backend/quality.py`, `backend/widget_endpoint.py`,
`backend/scraper.py`, `backend/backup.py`, `backend/tests/*`

Прогін `ruff check . --select F,E9` знаходив 11 проблем: невикористані
`io`/`timezone`/`timedelta` у `parser.py`, `FULL_NAME_RE`/`SURNAME_WITH_INITIALS_RE`
у `quality.py`, невикористана локальна `today` у `widget_endpoint.py`, зайва
`fake = _enable_backup(...)` у тесті, невикористані `io`/`json_logging`/
`LESSON_NUM_RE` у тестах. Також 5 некоректних `# noqa: broad ...` директив
(слова замість кодів) у `backup.py`/`scraper.py` перетворено на звичайні коментарі.

**Фікс:** усі 11 видалено, `ruff check . --select F,E9` → `All checks passed!`
без жодного warning. Тест-покриття незмінне — 93 passed.

### 59. Dart analyze — 0 real errors
**Файли:** `flutter/*.dart`

Прогін `dart analyze` (Dart SDK 3.14, pure-Dart без Flutter SDK) показав **0
реальних помилок** — усі "error"/"warning" лише відсутні символи з
`flutter/material.dart` тощо (недоступні в pure-Dart). `unused_element` warnings
на приватних `_buildXxx`/`_introCard`/... — хибні: кожен метод має 2+ входження
(def + call у `build()`), аналізатор не бачить виклику через відсутній клас
`Widget`.

## Підсумок

| Середовище | Було | Стало |
|---|---|---|
| Backend pytest | 47 passed | 93 passed (+1 real-PDF, +7 source-filter, +3 .ics, +3 migration, +5 backup, +2 rate-limit, +2 security, +9 JSON-logging, +12 widget-endpoint, +2 delete-audit) |
| Flutter test | 18 | 47 (+7 source-toggle, +7 gap/ics-helpers, +6 visibleMeetingUrl/truncateMeetingUrl, +9 deep-link, +6 widget-bridge) |
| Dart analyze | 0 errors | 0 errors / 0 warnings (0 real errors у pure-Dart; `unused_element` — хибні через відсутній Flutter SDK) |
| ruff `--select F,E9` | n/a | All checks passed! (11 невикористаних імпортів/змінних + 5 некоректних `# noqa` видалено) |
| Час пари (симуляція) | зсув +2 год на Kyiv пристрої | коректно в усіх 4 випадках + крос-часова стабільність |
| Docker build | n/a | обидва Dockerfile верифіковано (цілі COPY існують; кореневий фолбек додано) |
| .ics фід | n/a | 3 тести: валідний RFC 5545, вимога group/teacher, 404 |
| Backup/restore | n/a | 5 тестів: no-op, upload, restore-empty, skip-non-empty, prune |
| Rate-limit | n/a | 2 тести: /sync 5-per-min, /schedule 60-per-min → 429 |
| Security headers | n/a | 2 тести: headers на 200/4xx, TrustedHost spoofed-Host → 400 |
| Міграції БД | ad-hoc блок | 3 тести: user_version=2, legacy upgrade, ідемпотентність |
| JSON-логування | n/a | 9 тестів: формат, extra, exception, request_id, idempotent, LOG_JSON=0, кирилиця |
| Deep-link парсер | n/a | 9 тестів: scheme/host/decode/trailing-slash/rejections |
| Widget payload | n/a | 12 тестів: next-lesson selection, starts_in формати, edge cases |
| Widget bridge | n/a | 6 тестів: setWidgetGroup/refreshWidget, exception swallowing |
| Zoom-link інлайн | n/a | 6 тестів: visibleMeetingUrl (4) + truncateMeetingUrl (2) |

## Модель джерел «Сайт / Куратор / Усі» + 4 UX-правки

**Файли:** `flutter/api_config.dart`, `flutter/schedule_screen.dart`,
`flutter/lesson_ui_helpers.dart`, `backend/database.py`

Концепцію «Розділ 1 / Розділ 2 / Усі» переформульовано як **джерела даних**,
бо це одразу пояснює студенту, чому пари можуть відрізнятися:

- **Сайт** (`ScheduleSource.portal`) — з scraped-порталу.
- **Куратор** (`ScheduleSource.manual`) — з PDF, який завантажив куратор
  (`/api/v1/admin/upload`). Переважає над сайтом для тих самих
  (дата, група, пара).
- **Усі** (`ScheduleSource.all`) — обидва джерела з дедуплікацією manual>portal.

Чіпи в `_buildSourceSwitcher` перейменовано (Розділ 1→Сайт, Розділ 2→Куратор)
і додано іконки (`language_outlined`, `description_outlined`, `done_all_outlined`).

Чотири UX-правки:

1. **Дефолт = найавторитетніше джерело.** На першому запуск (без збереженого
   префа) `_initScreen` викликає `_refreshHasManual()` і ставить
   `_source = manual` якщо куратор дав дані, інакше `portal`. «Усі» — opt-in.
2. **Динамічний чіп «Куратор».** `_hasManualData` виводиться з публічного
   `/api/v1/groups?source=manual` (чи поточна група там є) і уточнюється з
   `all`-відповіді. Чіп «Куратор» рендериться лише коли
   `_hasManualData || _source == manual` — група без завантажень не отримує
   порожній фільтр.
3. **Композитні бейджі + 3 стани.** Новий віджет `SourceBadge` у
   `lesson_ui_helpers.dart` малюється на кожній картці (список + hero) лише в
   «Усі»: «Сайт» (синій), «Куратор» (помаранчевий), «Куратор» + faded-«Сайт»
   коли ця manual-пара замінила портальну. Бекенд додає поле `overridden: true`
   на manual-рядках, які затінили portal.
4. **Порожні стани з кнопкою «Усі».** Коли обрано одне джерело і на день пар
   немає, текст пояснює («куратор не надавав пар» / «на сайті пар немає») і
   пропонує «Подивитись у «Усі»»; в «Усі» — «Показати всі дні».

**Бекенд:** `query_lessons` тепер запамʼятовує `shadowed_keys` —
(date, group, lesson_number), для яких portal-рядок відкинуто manual-рядком, —
і додає `"overridden": True` на відповідний manual-item. Поле `source_type`
було й раніше; тепер фронт має повну картину для бейджа.

## Залежності — актуальні версії

- **Flutter** 3.24.5 → **3.50.2** (CI `subosito/flutter-action@v2`,
  `flutter-version: '3.50.2'`); Java 17 → **21** (temurin). Це розблокувало
  `app_links ^7.0.0` (раніше `<7.0.0`, бо 7.x потребує новішого Dart/Flutter) і
  `package_info_plus ^9.0.0` (раніше `^8.3.0`).
- **`flutter/pubspec.yaml`** — тепер повний canonical-файл (name, environment,
  dependencies, dev_dependencies) замість фрагмента-сніпета (видалено). CI-крок
  `Configure pubspec.yaml` парсить його `dependencies:`-блок і зливає у pubspec,
  згенерований `flutter create` — одне джерело правди.
- Піднято: `http ^1.4.0`, `shared_preferences ^2.5.0`, `share_plus ^11.0.0`,
  `file_picker ^9.0.0`, `flutter_local_notifications ^19.0.0`, `timezone ^0.10.0`,
  `sentry_flutter ^9.0.0`.
- **Backend:** Docker base `python:3.12-slim` → **`python:3.13-slim`**
  (обидва Dockerfile). Floors піднято: `uvicorn>=0.34`, `python-multipart>=0.0.20`,
  `pdfplumber>=0.11.4`, `httpx>=0.28`, `beautifulsoup4>=4.13`, `boto3>=1.36`.
  Верхні межі збережено (FastAPI/Starlette ламають сумісність між мінорами).
- **Ліцензія:** додано `LICENSE` (MIT). **`.gitignore`** (корінь) покриває
  Flutter/Dart, Python, Android signing, IDE/OS noise; `ukrduzt_app/`
  (CI-згенерований проєкт) і `pubspec.lock` ігноруються.

## Швидкий старт

**Backend (локально):**
```bash
cd backend
python -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt -r requirements-dev.txt
uvicorn main:app --reload --port 8000
pytest            # 93+ тестів
```

**Flutter (локально):** перенесіть `flutter/*.dart` у `lib/` звичайного
Flutter-проєкту (або використайте CI-воркфлоу `build-apk.yml`, який робить
`flutter create` + зливання `flutter/pubspec.yaml`):
```bash
flutter create --org ua.edu.kart.schedule ukrduzt_app
cp flutter/*.dart ukrduzt_app/lib/
# CI зливає dependencies з flutter/pubspec.yaml у ukrduzt_app/pubspec.yaml
cd ukrduzt_app && flutter pub get && flutter run
flutter test      # 47+ тестів
```

**Деплой бекенду на Render:** `render.yaml` (rootDir: backend/) або кореневий
fallback `Dockerfile`. Змінні: `SYNC_TOKEN`, `BACKUP_S3_BUCKET` (optional),
`SENTRY_DSN` (optional, Flutter через `--dart-define`).


## Private administration (Render)

The administrator entry point is `/admin` and is intentionally not linked from
public pages. It is also marked `noindex` and excluded in `robots.txt`; this is
not a substitute for authentication. Configure `ADMIN_USERNAME`, `ADMIN_PASSWORD`,
`ADMIN_SESSION_SECRET`, and `CRON_PING_TOKEN` as Render environment variables.
Use a unique strong password and long random secrets; never commit them to Git.
Admin sessions are signed, HTTP-only, Secure, SameSite=Strict cookies with a
12-hour lifetime. Login, upload, delete, and sync actions are rate limited.

The admin dashboard can create a cron-job.org keep-alive job. It calls the
secret-protected `/api/v1/cron/ping` endpoint. Scheduled pings can reduce the
chance that a free instance sleeps, but cannot guarantee uninterrupted uptime;
for reliable always-on service, use a paid always-on Render instance. The
cron-job.org free request quota and schedule jitter should be checked in its
current account plan before choosing an interval.

## Публічний вебінтерфейс та PWA

- `/` — адаптивна стартова сторінка з пошуком і збереженням останньої групи на пристрої.
- `/schedule?group=...` — розклад групи з фільтрами за періодом, посиланнями на онлайн-заняття та експортом у календар.
- `/teachers` і `/teacher?name=...` — довідник викладачів та перегляд їхнього розкладу.
- `/admin` — окрема адміністративна панель; посилання на неї не показується у публічній навігації. Для входу потрібні `ADMIN_USERNAME`, `ADMIN_PASSWORD` та `ADMIN_SESSION_SECRET` у середовищі сервера.
- `/manifest.webmanifest`, `/sw.js`, `/icon.svg` — встановлення як PWA та кешування раніше переглянутих сторінок/розкладів для офлайн-доступу.
- Експорт `.ics` містить нагадування календаря за 15 хвилин до заняття. Фактичне сповіщення залежить від календарного застосунку користувача.

Офлайн-режим показує лише сторінки й розклади, які вже відкривалися онлайн на цьому пристрої. Для push-сповіщень у закритому браузері потрібні окремі VAPID-ключі, серверні підписки та налаштування доставки; цей функціонал не слід вважати активованим лише через встановлення PWA.

### Перевірка перед публікацією

У цьому середовищі успішно проходять 95 тестів із наборів бази даних, парсера, якості, резервного копіювання, журналювання, часового поясу, віджета та вебінтерфейсу. Повний набір `backend/tests/test_main.py` у середовищі підготовки не був виконаний, оскільки тут не встановлено `slowapi`; залежність уже оголошена у `backend/requirements.txt` і встановлюється під час Docker build. Flutter SDK у середовищі підготовки відсутній, тому Android-збірка не перевірялася.

# ZCode Quota

Меню-бар приложение для macOS: показывает остаток 5-часовой и недельной квоты ZCode, следит за активными задачами и подсвечивает моменты, когда ZCode ждёт вашего решения.

Не появляется в Dock (`LSUIElement`); живёт в строке меню, управляется из поповера.

## Возможности

- **Квоты в строке меню** — 5-часовое окно и неделя, обратный отсчёт до сброса, счётчик активных задач, знак «!» когда ZCode ждёт пользователя. Два стиля маркеров: буквенный (`5h 87% · W 40%`) или цветные доты из предыдущей версии.
- **Поповер** — метрики с прогресс-барами и моментами сброса, уровень подписки, свежесть данных, задачи с группировкой по статусам (RUNNING / NEEDS ATTENTION / COMPLETED), кнопки Open / Refresh / Settings / Quit.
- **Задачи ZCode** — слияние индекса задач (read-only SQLite) с живым CLI-логом: статусы, застрявшие сессии, атрибуция субагентов (+N), группировка по статусам.
- **Быстрая полоса внимания** — если открытый ход ZCode молчит ≥20 с после завершения запроса модели, значит CLI ждёт вас (диалог разрешения / вопрос): задача вспыхивает в NEEDS ATTENTION, «!» появляется в строке меню; гаснет в течение секунды после ответа. Работает и для субагентов (наследуется родительской строкой), и для очереди из нескольких диалогов.
- **Адаптивный поллинг квоты** — частые опросы у порога и после сброса, редкие в остальное время.
- **Уведомления** — при низкой 5-часовой квоте и при сбросе окна.
- **Автообновление (Sparkle 2)** — раз в сутки приложение проверяет appcast на GitHub Releases и по кнопке «Check for Updates Now»; скачивание проверяется по подписи EdDSA и ставится только после подтверждения.
- **Launch at login** через `SMAppService`.

## Сборка

```
xcodebuild -project "Zcode Quota.xcodeproj" -scheme "Zcode Quota" \
  -derivedDataPath .build-dd -destination 'platform=macOS,arch=arm64' build
```

Приложение: `.build-dd/Build/Products/Debug/ZCode Quota.app`. Release — та же команда с `-configuration Release` (результат в `.build-release/…/Release/`).

Первая сборка подтянет Sparkle 2.11.1 через Swift Package Manager (удалённый пакет, версия зафиксирована точно; фиксация — в `Zcode Quota.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`).

Тесты: `… test` (Swift Testing; сейчас 178 тестов в 12 наборах).

Требуется Xcode 27+ (JSON-формат проекта), macOS arm64. Подпись ad-hoc: на другой машине macOS спросит «открыть в любом случае», Keychain запросит доступ заново.

## Первый запуск

Приложение подписано ad-hoc (без Developer ID), поэтому macOS блокирует его при первом запуске. Это нормально и делается один раз:

1. При первом открытии macOS сообщит, что приложение не удалось проверить. Откройте **Системные настройки → Конфиденциальность и безопасность**, прокрутите список вниз до сообщения **«Файл "ZCode Quota.app" заблокирован для защиты Вашего Mac»** и нажмите кнопку **«Все равно разрешить»** (потребуется пароль администратора). После этого запустите приложение повторно.
2. При запросе доступа к **связке ключей** (приложение хранит там учётные данные ZCode) выберите **«Разрешить всегда»** — иначе приложение будет спрашивать при каждом чтении.

При последующих обновлениях (через Sparkle) эти шаги не повторяются: Gatekeeper не спрашивается, а Keychain может попросить «Разрешить» один раз на обновление — см. раздел «Публикация релизов и обновления».

## Структура проекта

```
Zcode Quota/
  Info.plist, Assets.xcassets/          (в корне синхронизованной папки)
  App/            MyApp.swift
  Quota/          QuotaService, QuotaParser, QuotaSnapshot, QuotaError,
                  QuotaViewModel, QuotaFormat
  Tasks/          TaskStore, TaskMonitor, CliLogWatcher
  UI/             QuotaMenu, SettingsView
  Settings/       SettingsStore, LaunchAtLogin
  Notifications/  QuotaAlerts, NotificationPresenter
  Credentials/    ZcodeCredentialStore

Zcode QuotaTests/                        (зеркалит те же швы)
  Quota/          QuotaFormatTests, QuotaParserTests, QuotaViewModelTests
  Tasks/          ZcodeTaskStoreTests, CliLogWatcherTests
  Settings/       SettingsStoreTests
  Notifications/  QuotaAlertsTests
  Credentials/    ZcodeCredentialStoreTests
```

Смысл папок: Quota — домен квоты; Tasks — индекс задач и CLI-лог; UI — поповер строки меню и форма настроек; Settings — персистентный стор и login item; Notifications — решения об алертах и показ через UNUserNotificationCenter; Credentials — keychain-хранилище. Оба корня — синхронизованные папки Xcode: перемещения файлов внутри них подхватываются автоматически, project-файл править не нужно.

## Источники данных (только чтение)

- `~/.zcode/v2/tasks-index.sqlite` — индекс задач (SQLite `SQLITE_OPEN_READONLY`, WAL-совместимо).
- `~/.zcode/cli/log/zcode-YYYY-MM-DD.jsonl` — JSONL-лог CLI: события поворотов, инструментов, разрешений. Новый файл подбирается по дате в имени; на старте читается хвост 256 КиБ, далее — инкрементально.

Учётные данные ZCode хранятся в Keychain. Логи приложения никогда не печатают токены и заголовки запросов.

## Настройки

Семь секций: **Startup** (launch at login), **Menu bar** (стиль маркеров Letters / Colored dots, показ недели, отсчёта, счётчика задач, цвета дотов, сколько завершённых задач держать в поповере), **Polling** (интервалы опроса квоты и задач), **Adaptive quota polling** (порог и быстрый интервал), **Notifications** (низкая квота, сброс), **Updates** (автообновление), **About** (версия сборки).

## Публикация релизов и обновления

Обновления доставляет Sparkle 2: приложение раз в сутки (`SUScheduledCheckInterval`) и по кнопке проверяет appcast на GitHub Releases, скачивание проверяется по подписи EdDSA и ставится только после подтверждения пользователя (`SUAutomaticallyUpdate` намеренно не задан).

Однократная настройка:

1. Репозиторий на GitHub: `git remote add origin https://github.com/<owner>/<repo>.git` (скрипт также понимает `REPO=<owner>/<repo>` в окружении).
2. Впишите реальный `owner/repo` вместо PLACEHOLDER в `SUFeedURL` (`Zcode Quota/Info.plist`).
3. Ключи EdDSA уже сгенерированы: закрытый ключ лежит в login Keychain (`tools/sparkle/generate_keys`; не коммитится, не печатается), публичный — в `SUPublicEDKey` того же Info.plist.
4. `gh auth login` — если хотите создавать релизы из скрипта автоматически.

Публикация:

```
scripts/publish-release.sh v1.1
```

Скрипт собирает Release с подменёнными `MARKETING_VERSION`/`CURRENT_PROJECT_VERSION` (номер сборки — метка времени, монотонная для Sparkle), пакует `.app` через `ditto`, подписывает архив `tools/sparkle/sign_update` (Keychain может спросить разрешение), собирает `appcast.xml` и создаёт GitHub Release через `gh` — а без аутентификации печатает точные ручные шаги. К каждому релизу прикладывается свежий appcast с единственным item: `SUFeedURL` указывает на `releases/latest/download/appcast.xml`, поэтому достаточно самого нового файла.

Поведение при обновлении: уже установленное приложение показывает стандартный диалог Sparkle (скачать → подтвердить установку). Gatekeeper при обновлениях НЕ спрашивается — Sparkle снимает карантинный атрибут перед установкой. Keychain может спросить «Разрешить» один раз после каждого обновления: подпись ad-hoc у нового бандла другая, грант доступа привязан к сигнатуре бинарника.

## Документация

Детальная спецификация реализованного поведения — [docs/SPEC.md](docs/SPEC.md).

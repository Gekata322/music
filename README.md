# AI DJ — автономный музыкальный плеер (YouTube Music)

Нативное SwiftUI-приложение для iPhone (iOS 17+): играет музыку YouTube / YouTube Music **прямо в приложении** через AVPlayer. Без Spotify, без подписок, без сторонних программ. Плюс встроенный ИИ-диджей (Google Gemini или любой OpenAI-совместимый API).

> Проект полностью переработан: прежняя интеграция Spotify (OAuth + Connect-пульт) удалена. Теперь звук играет локально, вся медиатека хранится на устройстве.

## Возможности

- **Автономное воспроизведение** — нативный AVPlayer, фоновый режим (`UIBackgroundModes: audio`), управление с экрана блокировки и гарнитуры (`MPNowPlayingInfoCenter` + `MPRemoteCommandCenter`), авто-переход по очереди.
- **Поиск через зеркала** — публичные инстансы **Piped API** (основные + резервные) с автоматическим fallback на **Invidious API**. Опционально — **YouTube Data API v3** (ключ из Google Cloud) для более точного поиска и импорта плейлистов.
- **Аудиопотоки** — прямые ссылки от зеркал (с прокси-вариантами через сам инстанс); если источник не отвечает, плеер сам пробует следующий кандидат и следующее зеркало.
- **Медиатека на устройстве** — избранное, история прослушивания, плейлисты (JSON-файл в Documents). Никаких аккаунтов и синхронизаций.
- **Импорт плейлистов по ссылке** — `youtube.com/playlist?list=PL…`, `music.youtube.com`, или голый идентификатор `PL…`. До 500 треков с пагинацией.
- **ИИ-диджей, два режима**:
  - **«Из медиатеки»** — ИИ выбирает треки из твоего избранного и истории под текстовый запрос (выдуманные id отбрасываются);
  - **«Сгенерировать»** — ИИ придумывает плейлист «Исполнитель — Трек», приложение само находит каждый трек поиском YouTube и **сразу запускает очередь**.
- **Настройки зеркал** — основной + список резервных зеркал Piped/Invidious, добавляй свой self-hosted инстанс.
- Тёмная тема, три вкладки: **Поиск**, **Медиатека**, **ИИ-Диджей**.

## Сборка .ipa через GitHub Actions

1. Push в `main` (или вручную: **Actions → Build iOS IPA → Run workflow**).
2. Забери артефакт **Music-unsigned-ipa** со страницы запуска — это неподписанный `Music-unsigned.ipa`.

Workflow: `macos-15`, Xcode 16.2, `xcodebuild archive` без подписи → упаковка в .ipa → upload-artifact.

## Локальная сборка (нужен Mac с Xcode 16+)

```bash
git clone https://github.com/Gekata322/music.git
cd music
bash build_ipa.sh      # → build/Music-unsigned.ipa
```

Или открой `Music.xcodeproj` в Xcode: подпиши своей Personal Team (Signing & Capabilities) и запусти на iPhone.

## Установка на iPhone

Неподписанный .ipa нужно подписать своим Apple ID:

- **Sideloadly** (Windows/macOS): подключи iPhone → перетащи .ipa → введи Apple ID → Install;
- **AltStore**: установи через AltServer;
- **TrollStore** — если подходит под твою версию iOS.

Бесплатный Apple ID — до 3 приложений, пересборка подписи раз в 7 дней. Неподписанный файл — это нормально: подпись делает Sideloadly/AltStore.

## Первый запуск

1. (Необязательно) Настрой ИИ: ключ **Gemini** — бесплатно в [Google AI Studio](https://aistudio.google.com/apikey), или «OpenAI-совместимый» (OpenAI, DeepSeek, OpenRouter, локальный Ollama). Ключ хранится в Keychain.
2. Вкладка **Поиск** → найди трек → тап: звук заиграет сразу (мини-плеер внизу, тап по нему — полноэкранный плеер).
3. Долгое нажатие на трек: **в избранное / играть следующим / в очередь / в плейлист**.
4. Вкладка **Медиатека** → «Импорт плейлиста по ссылке» → вставь ссылку на любой публичный плейлист YouTube.

## Настройка зеркал

Поиск и аудио идут через публичные инстансы — они иногда перегружены. В **Настройках** можно:

- менять порядок зеркал (первое — основное, остальные — резервные);
- добавить свой инстанс Piped (self-hosted работает быстрее всех);
- указать ключ YouTube Data API v3 (ускоряет поиск и импорт плейлистов).

Списки живых инстансов: [Piped Instances](https://github.com/TeamPiped/Piped/wiki/Instances), [Invidious Instances](https://github.com/iv-org/documentation/blob/master/docs/instances.md).

## Структура проекта

```
Music/
  App/       MusicApp, AppServices (DI-контейнер), AppRootView
  Models/    Track — единая модель трека (videoId, title, artist…)
  Services/
    AudioPlayerService.swift   — AVPlayer: очередь, фон, NowPlaying, RemoteCommand
    YouTubeMusicService.swift  — Piped/Invidious/Data API: поиск, стримы, плейлисты
    LibraryStore.swift         — локальная медиатека (JSON в Documents)
    AIDJService.swift          — ИИ-диджей: 2 режима (Gemini / OpenAI-совместимый)
    KeychainStore.swift        — хранение API-ключей
  Features/  Search, Library, Player, AIDJ — экраны
  Views/     Components, Onboarding, Settings, MiniPlayerBar, RootTabView
Music.xcodeproj   — Xcode 16 (FileSystemSynchronized: файлы подключаются сами)
```

## Частые вопросы

**Трек не играет / тишина.** Публичные зеркала иногда отдают битые ссылки. Смени первое зеркало в Настройках или добавь своё. Плеер автоматически пробует прямые и прокси-ссылки каждого зеркала (watchdog 10 секунд на источник).

**«Ни одно зеркало не ответило».** Проверь интернет; добавь рабочий инстанс из списков выше.

**Плейлист не импортируется.** Смешанные (Mix, `RD…`) и приватные плейлисты API не отдают. Обычные `PL…` работают.

**Ливы / радио?** Прямые эфиры не поддерживаются.

**Юридическая заметка.** Приложение использует публичные инстансы Piped/Invidious и предназначено для личного использования.

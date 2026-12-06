# Music Desktop — плеер для ПК на Rust

Тот же плеер, что и iOS-приложение, но для компьютера: нативное окно на Rust
(egui), звук через rodio + symphonia. Работает с тем же backend'ом
(FastAPI + yt-dlp), что и мобильное приложение — отдельный сервер не нужен,
никакой второй копии backend'а поднимать не надо.

Ветка `desktop-rust` **не трогает** `main` и iOS-код: весь десктоп живёт
в папке `desktop-rust/`. Влить можно через Pull Request, когда всё устроит.

## Что умеет

- поиск по YouTube + SoundCloud (тот же `/search` backend'а);
- воспроизведение через `/play/{id}` — включая HLS-потоки SoundCloud:
  плейлист m3u8 клиент сам разворачивает в сегменты и склеивает в поток;
- стриминг «на обгон» загрузки — трек стартует до конца скачивания;
- пауза/продолжить, предыдущий/следующий, автопереход к следующему треку
  в конце (очередь = порядок выдачи поиска);
- перемотка (seek) и громкость;
- обложки, прогресс скачивания, понятные ошибки backend'а (502 с причинами).

## Как запустить

### 1. Установить Rust

https://rustup.rs — по ОС:

- **Windows**: rustup-init.exe (попросит Visual Studio Build Tools —
  компонент «Desktop development with C++»);
- **macOS**: `xcode-select --install`, затем rustup;
- **Linux**: `sudo apt install build-essential pkg-config libasound2-dev`
  (ALSA нужна rodio для вывода звука; PulseAudio/PipeWire работают поверх
  ALSA как обычно).

### 2. Перейти на ветку

```bash
git fetch origin
git checkout desktop-rust
```

(Либо забрать Pull Request: он открывается из этой ветки в `main`.)

### 3. Собрать и запустить

```bash
cd desktop-rust
cargo run --release
```

Первая сборка займёт несколько минут (egui + symphonia — крупные
зависимости). Быстрый прогон без оптимизаций: `cargo run`.

### 4. Указать адрес backend'а

Любой из способов:

- поле **Backend** прямо в окне приложения (адрес, Enter или «ОК»);
- переменная окружения перед запуском:
  ```bash
  MUSIC_BACKEND_URL=https://music-xxxx.onrender.com cargo run --release
  ```
- по умолчанию — `http://127.0.0.1:8000` (если backend запущен локально).

Это тот же адрес, что в настройках iOS-приложения. Если backend на Render
уснул — первый поиск может занять 30-60 секунд, пока сервер просыпается.

## Сборка отдельного бинарника

```bash
cargo build --release
# готовый файл: desktop-rust/target/release/music-desktop
# (Windows: music-desktop.exe) — можно копировать и запускать без Rust
```

## Как устроен код

- `src/api.rs` — клиент backend'а: `/search`, `/play/{id}`, обложки;
- `src/player.rs` — движок: скачивание потока в temp-файл (с разворачиванием
  HLS-плейлистов), блокирующее чтение «на обгон», декодирование symphonia,
  вывод rodio, перемотка пересозданием декодера на нужной секунде;
- `src/app.rs` — интерфейс egui: поиск, список, обложки, контролы;
- `src/main.rs` — точка входа eframe.

Аудио идёт через сервер (`/play`), поэтому нет ни IP-привязки ссылок, ни
403 — ровно та же схема, что и у iOS-клиента.

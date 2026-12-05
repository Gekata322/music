# Music Backend — аудио-сервер для iOS-плеера

Лёгкий **FastAPI + yt-dlp** сервер (один файл, ~450 строк). iOS-приложение из
корня репозитория играет музыку **нативным AVPlayer** прямо по URL этого
сервера — без WKWebView, зеркал Piped/Invidious и ошибки YouTube 152.

## Эндпоинты

| Метод | Путь | Описание |
|-------|------|----------|
| GET | `/search?q=...&limit=20` | Поиск треков на YouTube (`ytsearch{limit}:...`, `extract_flat=True`) → `{"query", "results": [{"videoId", "title", "artist", "duration", "thumbnailURL"}]}` |
| GET | `/play/{video_id}` | **HTTP 302 Redirect** на лучший аудиопоток (`bestaudio[ext=m4a]/bestaudio`) — AVPlayer играет прямо по этому URL. `?proxy=1` — поток качается через сервер (если YouTube привязал ссылку к IP сервера) |
| GET | `/stream/{video_id}` | JSON `{"videoId", "streamUrl", "duration", "expiresIn"}`; `?redirect=1` — вместо JSON сразу 302 |
| GET | `/health` | `{"status": "ok", "ytDlp": ..., "cachedStreams": ...}` |

Кэш прямых ссылок — **2 часа** в памяти (по умолчанию), кэш поиска — 10 минут,
неудачные извлечения — 2 минуты (чтобы не долбить YouTube зря).

## Локальный запуск

```bash
cd backend
pip install -r requirements.txt
uvicorn main:app --host 0.0.0.0 --port 8000
# проверка: http://localhost:8000/health
```

Через Docker:

```bash
cd backend
docker build -t music-backend .
docker run -p 8000:8000 music-backend
```

## Деплой на Render.com (бесплатно)

1. Репозиторий уже на GitHub — открой [dashboard.render.com](https://dashboard.render.com) → **New +** → **Web Service** → подключи репозиторий.
2. Настройки:
   - **Runtime**: Docker
   - **Root Directory**: `backend`
   - **Instance Type**: Free
3. **Deploy Web Service** → получишь адрес вида `https://music-backend-xxxx.onrender.com`.
4. Проверь в браузере `https://<адрес>/health` — должно вернуть `{"status": "ok", ...}`.

## Деплой на Koyeb (бесплатно)

1. [app.koyeb.com](https://app.koyeb.com) → **Create Web Service** → **GitHub** → выбери репозиторий.
2. **Build mode**: Dockerfile; **Work directory**: `backend`.
3. **Port**: 8000 (Koyeb подставит свой PORT — Dockerfile это учитывает).
4. Deploy → адрес вида `https://<имя>-<org>.koyeb.app`.

## Переменные окружения (необязательные)

| Переменная | Назначение |
|------------|-----------|
| `YTDLP_PROXY` | HTTP/SOCKS-прокси для запросов к YouTube (обход блокировок IP датацентра) |
| `YTDLP_COOKIES_FILE` | Путь или URL файла cookies YouTube (обход «Sign in to confirm you're not a bot») |

## Подключение к приложению

На iPhone: **Настройки → Сервер аудио (Backend URL)** → вставь адрес сервера
(например `https://music-backend-xxxx.onrender.com`) → **Сохранить источники**.
Пересборка `.ipa` не нужна — адрес хранится в UserDefaults и применяется сразу.

## Нюансы бесплатных тарифов

- **Sleep**: инстанс засыпает без трафика; первый запрос после сна может занять
  до минуты. Если трек не стартовал — нажми Play ещё раз (или держи сервер
  «тёплым» внешним пингером `/health` каждые 10–15 минут, например UptimeRobot).
- **IP-binding**: googlevideo иногда привязывает прямую ссылку к IP сервера.
  Тогда плеер сам переключается на `?proxy=1` и играет через сервер — это
  второй кандидат в списке автоматических попыток.
- **Лимиты трафика**: Render Free — 100 ГБ/мес, Koyeb Free — ограничен. Прямые
  302-редиректы трафик сервера почти не расходуют; режим `?proxy=1` — расходует.

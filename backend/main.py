"""
Music Backend — лёгкий аудио-сервер для iOS-приложения Music (Gekata322/music).

FastAPI + yt-dlp + pytubefix:
  - /play/{video_id} отдаёт аудиопоток через сервер с поддержкой Range-запросов
    (bytes=...) и HEAD-запросов, которые обязательно выполняет нативный AVPlayer
    в iOS перед началом воспроизведения.
  - Извлечение потока каскадное (extract_stream_sync):
      1) yt-dlp с мобильными клиентами YouTube (ios / android_vr / tv_embedded / web);
      2) резервный движок pytubefix (клиенты IOS и WEB, затем TV_EMBED/ANDROID_VR).
    Каждая полученная ссылка проверяется живым Range-запросом с IP сервера:
    мёртвые URL (403) и новые SABR/UMP-ответы отбраковываются, берётся следующий
    клиент/движок. AVPlayer понимает только классические googlevideo-потоки.
    Если все попытки провалились, /play и /stream возвращают HTTP 502 с реальной
    причиной (тексты ошибок yt-dlp/pytubefix), а не безликий 404.
"""

import asyncio
import logging
import os
import re
import threading
import time
from typing import Any, Optional

import httpx
import yt_dlp
from fastapi import FastAPI, HTTPException, Query, Request, Response
from fastapi.responses import RedirectResponse, StreamingResponse

# ---------------------------------------------------------------- Настройки

APP_VERSION = "1.2.0"

STREAM_TTL_SECONDS = 2 * 60 * 60      # кэш прямых ссылок на аудиопоток — 2 часа
NEGATIVE_TTL_SECONDS = 30             # короткий кэш неудачных извлечений — 30 сек
SEARCH_TTL_SECONDS = 10 * 60          # кэш поисковой выдачи

VIDEO_ID_RE = re.compile(r"^[A-Za-z0-9_-]{11}$")

USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
)

# Клиенты YouTube для каскада yt-dlp: сначала мобильные (реже ловят bot-check
# с дата-центровых IP), в конце обычный web как последний шанс.
YTDLP_PLAYER_CLIENTS = ["ios", "android_vr", "tv_embedded", "web"]

# Наборы клиентов для попытки 1. Первый — полный каскад из ТЗ (yt-dlp сам
# перебирает клиентов). Но на дата-центровых IP он может выбрать клиент, чьи
# URL googlevideo затем отклоняет (403) — поэтому дальше идут одиночные наборы
# в том же порядке приоритетов, и каждая ссылка проверяется живым запросом.
YTDLP_CLIENT_SETS: tuple[list[str], ...] = (
    YTDLP_PLAYER_CLIENTS,   # ios → android_vr → tv_embedded → web (одним запросом)
    ["tv_embedded"],        # эмпирически самый живучий на DC-IP: отдаёт itag 140
    ["android_vr"],
    ["web"],
)

# Клиенты pytubefix (попытка 2): IOS и WEB — из ТЗ; TV_EMBED и ANDROID_VR —
# последний резерв. У IOS YouTube всё чаще отвечает протоколом SABR/UMP,
# который AVPlayer не играет, — такие ответы отбраковывает probe-проверка.
PYTUBEFIX_CLIENTS: tuple[str, ...] = ("IOS", "WEB", "TV_EMBED", "ANDROID_VR")

# Заголовки для проксирования потоков, полученных через pytubefix: URL googlevideo
# обычно привязан к типу клиента, поэтому User-Agent должен совпадать с тем,
# которым pytubefix получал ссылку — иначе вероятен 403 при проксировании.
PYTUBEFIX_HEADERS = {
    "IOS": {
        "User-Agent": "com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS 18_1_0 like Mac OS X)",
        "Referer": "https://www.youtube.com/",
    },
    "WEB": {
        "User-Agent": USER_AGENT,
        "Referer": "https://www.youtube.com/",
    },
    "TV_EMBED": {
        "User-Agent": USER_AGENT,
        "Referer": "https://www.youtube.com/",
    },
    "ANDROID_VR": {
        "User-Agent": "com.google.android.apps.youtube.vr.oculus/1.61.48 (Linux; U; Android 12; eureka-user Build/SQ3A.220605.009.A1) gzip",
        "Referer": "https://www.youtube.com/",
    },
}

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("music-backend")


# ---------------------------------------------------------------- Ошибки

class StreamExtractionError(RuntimeError):
    """Все попытки извлечения (yt-dlp и pytubefix) не удались.

    Несёт реальную причину сбоя — она попадает в HTTP 502, который /play и
    /stream возвращают вместо прежнего безликого 404.
    """

    def __init__(self, message: str, ytdlp_error: str = "", pytubefix_error: str = ""):
        super().__init__(message)
        self.ytdlp_error = ytdlp_error
        self.pytubefix_error = pytubefix_error


def _short_error(exc: Exception, limit: int = 300) -> str:
    """Компактное человекочитаемое описание исключения: одна строка, без 'ERROR: '."""
    text = " ".join(str(exc).split())
    if text.lower().startswith("error:"):
        text = text[6:].strip()
    text = text[:limit]
    return text or exc.__class__.__name__


# ---------------------------------------------------------------- Кэш

class TTLCache:
    """Потокобезопасный словарь с временем жизни записей."""

    def __init__(self, ttl_seconds: float, max_entries: int = 512):
        self.ttl_seconds = ttl_seconds
        self.max_entries = max_entries
        self._data: dict[str, tuple[float, Any]] = {}
        self._lock = threading.Lock()

    def get(self, key: str) -> Optional[Any]:
        now = time.time()
        with self._lock:
            item = self._data.get(key)
            if item is None:
                return None
            stored_at, value = item
            if now - stored_at > self.ttl_seconds:
                del self._data[key]
                return None
            return value

    def set(self, key: str, value: Any) -> None:
        now = time.time()
        with self._lock:
            self._data[key] = (now, value)
            if len(self._data) > self.max_entries:
                expired = [k for k, (stored_at, _) in self._data.items()
                           if now - stored_at > self.ttl_seconds]
                for k in expired:
                    del self._data[k]
                if len(self._data) > self.max_entries:
                    oldest = sorted(self._data.items(), key=lambda kv: kv[1][0])
                    for k, _ in oldest[: len(self._data) - self.max_entries]:
                        del self._data[k]

    def delete(self, key: str) -> None:
        with self._lock:
            self._data.pop(key, None)

    def size(self) -> int:
        with self._lock:
            return len(self._data)


STREAM_CACHE = TTLCache(STREAM_TTL_SECONDS)
FAILED_CACHE = TTLCache(NEGATIVE_TTL_SECONDS, max_entries=256)
SEARCH_CACHE = TTLCache(SEARCH_TTL_SECONDS)

_EXTRACT_LOCK = threading.Lock()


# ---------------------------------------------------------------- yt-dlp

def ydl_base_opts() -> dict:
    opts = {
        "quiet": True,
        "no_warnings": True,
        "noprogress": True,
        "socket_timeout": 15,
        "retries": 2,
        "nocheckcertificate": True,
        "noplaylist": True,
    }
    proxy = os.getenv("YTDLP_PROXY", "").strip()
    if proxy:
        opts["proxy"] = proxy
    cookies = os.getenv("YTDLP_COOKIES_FILE", "").strip()
    if cookies:
        opts["cookiefile"] = cookies
    return opts


def search_sync(query: str, limit: int) -> list[dict]:
    """Поиск на YouTube через ytsearch{limit}:..."""
    opts = ydl_base_opts() | {
        "extract_flat": True,
        "skip_download": True,
        "playlistend": limit,
    }
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(f"ytsearch{limit}:{query}", download=False)

    results: list[dict] = []
    seen: set[str] = set()
    for entry in info.get("entries") or []:
        video_id = (entry.get("id") or "").strip()
        title = (entry.get("title") or "").strip()
        if not video_id or not title or video_id in seen:
            continue
        seen.add(video_id)
        results.append(
            {
                "videoId": video_id,
                "title": title,
                "artist": (entry.get("uploader") or entry.get("channel")
                           or entry.get("uploader_id") or ""),
                "duration": entry.get("duration"),
                "thumbnailURL": pick_thumbnail(entry),
            }
        )
    return results[:limit]


def pick_thumbnail(entry: dict) -> Optional[str]:
    thumbs = entry.get("thumbnails") or []
    best: Optional[tuple[int, str]] = None
    for thumb in thumbs:
        url = thumb.get("url")
        if not url:
            continue
        width = thumb.get("width") or 0
        if best is None or width > best[0]:
            best = (width, url)
    if best:
        return best[1]
    return entry.get("thumbnail")


def is_audio_only(fmt: dict) -> bool:
    vcodec = fmt.get("vcodec")
    if vcodec == "none":
        return True
    if vcodec is None:
        return fmt.get("height") is None and fmt.get("acodec") not in (None, "none")
    return False


def pick_audio_format_url(formats: list[dict]) -> Optional[str]:
    """Лучший аудио-формат по битрейту, с предпочтением m4a (AAC) для AVPlayer."""
    candidates = [f for f in formats if is_audio_only(f) and f.get("url")]
    if not candidates:
        return None
    candidates.sort(key=lambda f: f.get("abr") or f.get("tbr") or 0, reverse=True)
    for fmt in candidates:
        if fmt.get("ext") == "m4a":
            return fmt["url"]
    return candidates[0]["url"]


# ------------------------------------------------------- Каскад извлечения

def _probe_stream_url(url: str, headers: dict, timeout: float = 8.0) -> tuple[bool, str]:
    """Проверяет, что googlevideo реально отдаёт поток с IP этого сервера.

    Отсекает: 403/410 (IP-привязка, PO Token, протухание) и ответы протокола
    SABR/UMP (application/vnd.yt-ump) — их AVPlayer проиграть не может.
    Возвращает (ok, причина_сбоя)."""
    request_headers = {
        "User-Agent": headers.get("User-Agent", USER_AGENT),
        "Referer": headers.get("Referer", "https://www.youtube.com/"),
        "Range": "bytes=0-1",
    }
    try:
        with httpx.Client(follow_redirects=True, timeout=timeout) as client:
            resp = client.get(url, headers=request_headers)
        ctype = (resp.headers.get("content-type") or "").lower()
        if resp.status_code in (200, 206) and "ump" not in ctype:
            return True, ""
        return False, f"HTTP {resp.status_code}, content-type={ctype or 'нет'}"
    except Exception as exc:
        return False, _short_error(exc, 120)


def _extract_yt_dlp_once(video_id: str, clients: list[str]) -> dict:
    """Одно извлечение yt-dlp с заданным набором клиентов."""
    opts = ydl_base_opts() | {
        "skip_download": True,
        "format": "bestaudio[ext=m4a]/140/bestaudio/best",
        "extractor_args": {
            "youtube": {"player_client": list(clients)},
        },
    }
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(f"https://www.youtube.com/watch?v={video_id}", download=False)

    duration = info.get("duration")
    url = info.get("url") or pick_audio_format_url(info.get("formats") or [])
    if not url:
        raise RuntimeError("yt-dlp не вернул аудиопоток")
    engine = "yt-dlp" if len(clients) != 1 else f"yt-dlp:{clients[0]}"
    return {
        "url": url,
        "duration": duration,
        "headers": info.get("http_headers") or {},
        "engine": engine,
    }


def extract_stream_yt_dlp(video_id: str) -> dict:
    """Попытка 1: yt-dlp с мобильными клиентами YouTube (ios / android_vr /
    tv_embedded / web) и форматом bestaudio[ext=m4a]/140/bestaudio/best.

    Каждая полученная ссылка проверяется живым Range-запросом (_probe_stream_url):
    если googlevideo отдаёт 403 или SABR/UMP, берётся следующий набор клиентов.
    Мобильные клиенты обычно не требуют PO Token и реже упираются в
    «Sign in to confirm you're not a bot» с дата-центровых IP (Render, Koyeb)."""
    errors: list[str] = []
    for clients in YTDLP_CLIENT_SETS:
        try:
            info = _extract_yt_dlp_once(video_id, clients)
        except Exception as exc:
            errors.append(f"[{'+'.join(clients)}] {_short_error(exc)}")
            continue

        ok, probe_error = _probe_stream_url(info["url"], info.get("headers") or {})
        if ok:
            return info
        errors.append(f"[{'+'.join(clients)}] поток недоступен: {probe_error}")
        log.warning("yt-dlp [%s] дал неживую ссылку (%s) — пробую следующий набор клиентов",
                    "+".join(clients), probe_error)

    raise RuntimeError("; ".join(errors) or "yt-dlp: неизвестная ошибка")


def _pytubefix_proxies() -> Optional[dict]:
    """Прокси из YTDLP_PROXY (если задан) — pytubefix ходит с того же IP, что и yt-dlp."""
    proxy = os.getenv("YTDLP_PROXY", "").strip()
    if not proxy:
        return None
    return {"http": proxy, "https": proxy}


def extract_stream_pytubefix(video_id: str) -> dict:
    """Попытка 2 (резервный движок): pytubefix — клиенты IOS и WEB из ТЗ,
    затем TV_EMBED и ANDROID_VR как последний резерв.

    Полностью независимая от yt-dlp реализация Innertube: когда yt-dlp
    заблокирован, pytubefix часто всё ещё достаёт поток. Каждая ссылка так же
    проверяется probe-запросом: если клиент отдал SABR/UMP (как сейчас IOS) —
    он отбраковывается, пробуется следующий."""
    try:
        from pytubefix import YouTube
    except ImportError as exc:
        raise RuntimeError("pytubefix не установлен (проверь requirements.txt)") from exc

    proxies = _pytubefix_proxies()
    errors: list[str] = []
    for client in PYTUBEFIX_CLIENTS:
        try:
            kwargs: dict = {"client": client}
            if proxies:
                kwargs["proxies"] = proxies
            try:
                yt = YouTube(f"https://www.youtube.com/watch?v={video_id}", **kwargs)
            except TypeError:
                # Очень старые версии pytubefix без параметра proxies
                kwargs.pop("proxies", None)
                yt = YouTube(f"https://www.youtube.com/watch?v={video_id}", **kwargs)

            stream = (
                yt.streams.filter(only_audio=True, file_extension="mp4")
                .order_by("abr").desc().first()
            )
            if stream is None or not stream.url:
                raise RuntimeError(f"клиент {client}: аудиопоток mp4/m4a не найден")

            client_headers = dict(PYTUBEFIX_HEADERS.get(client, PYTUBEFIX_HEADERS["WEB"]))
            ok, probe_error = _probe_stream_url(stream.url, client_headers)
            if not ok:
                errors.append(f"{client}: поток недоступен ({probe_error})")
                log.warning("pytubefix %s дал неживую ссылку (%s) — пробую следующий клиент",
                            client, probe_error)
                continue

            log.info("pytubefix: поток %s через клиент %s (abr=%s)",
                     video_id, client, getattr(stream, "abr", None))
            return {
                "url": stream.url,
                "duration": yt.length,
                "headers": client_headers,
                "engine": f"pytubefix:{client.lower()}",
            }
        except Exception as exc:
            errors.append(f"{client}: {_short_error(exc)}")

    raise RuntimeError(" | ".join(errors) or "pytubefix: неизвестная ошибка")


def extract_stream_sync(video_id: str) -> dict:
    """Каскадное извлечение прямой ссылки на лучший аудиопоток:
       1) yt-dlp (мобильные клиенты с проверкой каждой ссылки),
       2) pytubefix (IOS/WEB/TV_EMBED/ANDROID_VR с той же проверкой).
       При провале всех попыток бросает StreamExtractionError с реальными
       причинами — они попадут в HTTP 502."""
    ytdlp_error = ""
    try:
        return extract_stream_yt_dlp(video_id)
    except Exception as exc:
        ytdlp_error = _short_error(exc)
        log.warning("yt-dlp не смог извлечь %s: %s", video_id, ytdlp_error)

    try:
        info = extract_stream_pytubefix(video_id)
    except Exception as exc:
        pytubefix_error = _short_error(exc)
        log.warning("pytubefix не смог извлечь %s: %s", video_id, pytubefix_error)
        raise StreamExtractionError(
            f"Не удалось извлечь аудиопоток ни одним движком — "
            f"yt-dlp: {ytdlp_error} | pytubefix: {pytubefix_error}",
            ytdlp_error=ytdlp_error,
            pytubefix_error=pytubefix_error,
        ) from None

    log.info("pytubefix: резервный движок спас %s (engine=%s)", video_id, info.get("engine"))
    return info


def get_stream_info(video_id: str, force_refresh: bool = False) -> dict:
    """Прямая ссылка с кэшем на 2 часа."""
    if not force_refresh:
        cached = STREAM_CACHE.get(video_id)
        if cached:
            return cached
        failed = FAILED_CACHE.get(video_id)
        if failed:
            raise StreamExtractionError(str(failed))

    with _EXTRACT_LOCK:
        if not force_refresh:
            cached = STREAM_CACHE.get(video_id)
            if cached:
                return cached
        started = time.time()
        try:
            info = extract_stream_sync(video_id)
        except Exception as exc:
            FAILED_CACHE.set(video_id, str(exc))
            log.warning("extract %s failed: %s", video_id, exc)
            raise
        log.info("extract %s ok (%.1fs, duration=%s, engine=%s)",
                 video_id, time.time() - started, info.get("duration"), info.get("engine"))
        STREAM_CACHE.set(video_id, info)
        return info


def _pytubefix_version() -> Optional[str]:
    try:
        import pytubefix
    except Exception:
        return None
    return getattr(pytubefix, "__version__", "unknown")


# ---------------------------------------------------------------- Приложение

app = FastAPI(title="Music Backend", version=APP_VERSION)


def validate_video_id(video_id: str) -> str:
    if not VIDEO_ID_RE.fullmatch(video_id):
        raise HTTPException(status_code=400,
                            detail="Ожидается корректный videoId YouTube (11 символов)")
    return video_id


@app.get("/")
async def root() -> dict:
    return {
        "service": "music-backend",
        "version": APP_VERSION,
        "engines": ["yt-dlp (ios/android_vr/tv_embedded/web)", "pytubefix (IOS/WEB/TV_EMBED/ANDROID_VR)"],
        "endpoints": ["/search?q=...&limit=20", "/play/{video_id}",
                      "/stream/{video_id}", "/health"],
    }


@app.get("/health")
async def health() -> dict:
    return {
        "status": "ok",
        "time": int(time.time()),
        "ytDlp": yt_dlp.version.__version__,
        "pytubefix": _pytubefix_version(),
        "cachedStreams": STREAM_CACHE.size(),
        "cachedSearches": SEARCH_CACHE.size(),
    }


@app.get("/search")
async def search(
    q: str = Query(..., description="Поисковый запрос"),
    limit: int = Query(20, ge=1, le=50),
) -> dict:
    query = q.strip()
    if not query:
        raise HTTPException(status_code=400, detail="Пустой поисковый запрос")

    cache_key = f"{limit}:{query.lower()}"
    cached = SEARCH_CACHE.get(cache_key)
    if cached is not None:
        return {"query": query, "results": cached}

    try:
        results = await asyncio.to_thread(search_sync, query, limit)
    except Exception as exc:
        log.warning("search failed: %s", exc)
        raise HTTPException(status_code=502,
                            detail=f"Не удалось выполнить поиск YouTube: {exc}")

    if not results:
        raise HTTPException(status_code=404, detail="Ничего не найдено")

    SEARCH_CACHE.set(cache_key, results)
    return {"query": query, "results": results}


@app.get("/stream/{video_id}")
async def stream(video_id: str, redirect: bool = False) -> Any:
    validate_video_id(video_id)
    try:
        info = await asyncio.to_thread(get_stream_info, video_id)
    except StreamExtractionError as exc:
        # Все попытки провалились — отдаём реальную причину, а не 404
        raise HTTPException(status_code=502, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"Не удалось извлечь аудиопоток: {exc}")

    if redirect:
        return RedirectResponse(info["url"], status_code=302)

    return {
        "videoId": video_id,
        "streamUrl": info["url"],
        "duration": info.get("duration"),
        "engine": info.get("engine"),
        "expiresIn": STREAM_TTL_SECONDS,
    }


@app.api_route("/play/{video_id}", methods=["GET", "HEAD"])
async def play(video_id: str, request: Request, redirect: bool = False) -> Any:
    """По умолчанию проксирует поток через сервер (чтобы не было 403 из-за смены IP
    между Render и iPhone). Поддерживает HEAD и Range-запросы (Accept-Ranges: bytes),
    которые выполняет нативный AVPlayer перед началом воспроизведения."""
    validate_video_id(video_id)
    try:
        info = await asyncio.to_thread(get_stream_info, video_id)
    except StreamExtractionError as exc:
        # Все попытки провалились — отдаём реальную причину, а не 404
        raise HTTPException(status_code=502, detail=str(exc))
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"Не удалось извлечь аудиопоток: {exc}")

    if redirect:
        return RedirectResponse(info["url"], status_code=302)

    return await proxy_audio(video_id, info, request)


# ---------------------------------------------------------------- Проксирование

PASSTHROUGH_HEADERS = (
    "content-type",
    "content-length",
    "content-range",
    "accept-ranges",
    "etag",
    "last-modified",
)


async def proxy_audio(video_id: str, info: dict, request: Request) -> Any:
    """Проксирует аудиопоток через сервер с поддержкой HEAD и Range (bytes=0-1) для iOS AVPlayer."""
    upstream_url = info["url"]
    extracted_headers = info.get("headers") or {}

    headers = {
        "User-Agent": extracted_headers.get("User-Agent", USER_AGENT),
        "Referer": extracted_headers.get("Referer", "https://www.youtube.com/"),
    }
    range_header = request.headers.get("range")
    if range_header:
        headers["Range"] = range_header

    client = httpx.AsyncClient(
        follow_redirects=True,
        timeout=httpx.Timeout(20.0, read=120.0),
    )
    try:
        req = client.build_request("GET", upstream_url, headers=headers)
        upstream = await client.send(req, stream=True)

        # Если ссылка протухла или дала 403 — обновляем кэш один раз и повторяем
        if upstream.status_code in (403, 410):
            await upstream.aclose()
            STREAM_CACHE.delete(video_id)
            fresh_info = await asyncio.to_thread(get_stream_info, video_id, True)
            req = client.build_request("GET", fresh_info["url"], headers=headers)
            upstream = await client.send(req, stream=True)
    except Exception as exc:
        await client.aclose()
        raise HTTPException(status_code=502, detail=f"Аудиопоток недоступен: {exc}")

    if upstream.status_code >= 400:
        code = upstream.status_code
        await upstream.aclose()
        await client.aclose()
        raise HTTPException(status_code=502, detail=f"YouTube вернул HTTP {code} для аудиопотока")

    response_headers = {
        name: upstream.headers.get(name)
        for name in PASSTHROUGH_HEADERS
        if upstream.headers.get(name)
    }
    if "accept-ranges" not in {k.lower() for k in response_headers}:
        response_headers["Accept-Ranges"] = "bytes"
    if "content-type" not in {k.lower() for k in response_headers}:
        response_headers["Content-Type"] = "audio/mp4"

    # Нативный AVPlayer сначала делает HEAD или Range: bytes=0-1 запрос
    if request.method == "HEAD":
        status_code = 200 if upstream.status_code == 206 else upstream.status_code
        await upstream.aclose()
        await client.aclose()
        return Response(status_code=status_code, headers=response_headers)

    async def byte_iterator():
        try:
            async for chunk in upstream.aiter_bytes(64 * 1024):
                yield chunk
        finally:
            await upstream.aclose()
            await client.aclose()

    return StreamingResponse(
        byte_iterator(),
        status_code=upstream.status_code,
        headers=response_headers,
        media_type=response_headers.get("Content-Type") or response_headers.get("content-type", "audio/mp4"),
    )

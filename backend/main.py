"""
Music Backend — лёгкий аудио-сервер для iOS-приложения Music (Gekata322/music).

FastAPI + yt-dlp + pytubefix:
  - /play/{video_id} отдаёт аудиопоток через сервер с поддержкой Range-запросов
    (bytes=...) и HEAD-запросов, которые обязательно выполняет нативный AVPlayer
    в iOS перед началом воспроизведения.
  - Поиск /search объединяет YouTube (ytsearch) и SoundCloud (scsearch): треки
    SoundCloud получают videoId с префиксом «sc_» и играют напрямую с CDN
    SoundCloud, в обход любых блокировок YouTube.

Анти-блокировка дата-центровых IP (Render и т.п.), каскад extract_stream_sync:
      1) yt-dlp с клиентами YouTube (tv_embedded / web_safari / mweb); если
         задан YTDLP_COOKIES_FILE в read-only каталоге (например /etc/secrets),
         файл автоматически копируется в /tmp, чтобы yt-dlp мог его обновлять;
      2) резервный движок pytubefix (клиенты IOS и WEB);
      3) ГЛАВНЫЙ ФОЛБЭК, когда YouTube заблокировал запрос («Sign in to confirm
         you're not a bot»): название трека берётся из oEmbed YouTube
         (https://www.youtube.com/oembed — не блокируется), затем этот трек
         находится в SoundCloud через scsearch и отдаётся его аудиопоток —
         стабильный MP3 или HLS, которые AVPlayer играет без проблем.
  - ID с префиксом «sc_» (sc_<числовой id>) — сразу извлекается из SoundCloud
    (https://api.soundcloud.com/tracks/{id} поддерживается экстрактором yt-dlp).
  - Каждая ссылка проверяется живым запросом с IP сервера (_probe_stream_url):
    мёртвые URL (403), SABR/UMP-ответы YouTube и пустые плейлисты отбраковываются.
  - HLS-потоки SoundCloud проксируются с перезаписью относительных URI сегментов
    в абсолютные — AVPlayer читает плейлист через сервер, а сегменты забирает
    напрямую с CDN SoundCloud (CloudFront не блокирует клиентские IP).
  - Если все попытки провалились, /play и /stream возвращают HTTP 502 с реальной
    причиной по каждому движку, а не безликий 404.
  - 30-секундные preview-версии SoundCloud отфильтровываются по длительности —
    в поиске и в фолбэке участвуют только полные треки.
  - Скорость: поиск выполняет YouTube и SoundCloud ПАРАЛЛЕЛЬНО (итоговое время
    ≈ самому медленному источнику, а не сумме), извлечения разных треков идут
    одновременно (до 3, блокировка по videoId), а проксирование переиспользует
    keep-alive соединения — AVPlayer не платит TLS-handshake за каждый
    HEAD/GET/Range запрос. Выдача /search отдаётся с gzip-сжатием и
    Cache-Control на 5 минут: URLSession iOS расжимает gzip прозрачно и может
    отдать повторный запрос из локального кэша; аудио-эндпоинты (/play,
    /stream) gzip не затрагивается — AVPlayer нужен чистый поток с
    корректными Range-заголовками.
"""

import asyncio
import gzip
import hashlib
import json
import logging
import os
import re
import shutil
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from functools import lru_cache
from typing import Any, Optional
from urllib.parse import urljoin

import httpx
import yt_dlp
from fastapi import FastAPI, HTTPException, Query, Request, Response
from fastapi.responses import RedirectResponse, StreamingResponse

# ---------------------------------------------------------------- Настройки

APP_VERSION = "1.4.1"

STREAM_TTL_SECONDS = 2 * 60 * 60      # кэш прямых ссылок на аудиопоток — 2 часа
NEGATIVE_TTL_SECONDS = 30             # короткий кэш неудачных извлечений — 30 сек
SEARCH_TTL_SECONDS = 10 * 60          # кэш поисковой выдачи
YOUTUBE_BLOCK_TTL_SECONDS = 10 * 60   # пауза между повторными попытками YouTube
SEARCH_CLIENT_CACHE_SECONDS = 300     # Cache-Control для /search — 5 минут

# videoId: либо 11 символов YouTube, либо SoundCloud-трек «sc_<числовой id>».
VIDEO_ID_RE = re.compile(r"^(?:sc_\d{3,}|[A-Za-z0-9_-]{11})$", re.IGNORECASE)
SC_TRACK_RE = re.compile(r"^sc_(\d+)$", re.IGNORECASE)

USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
)

# Заголовки для потоков SoundCloud: CDN не требует особых подписей,
# но браузерный User-Agent надёжнее для плейлистов и сегментов.
SOUNDCLOUD_HEADERS = {
    "User-Agent": USER_AGENT,
    "Referer": "https://soundcloud.com/",
}

# Клиенты YouTube для попытки 1 (yt-dlp): tv_embedded эмпирически самый живучий
# на дата-центровых IP, web_safari и mweb — самые «мягкие» web-клиенты для
# bot-check. Первый набор перебирается yt-dlp целиком, дальше одиночные —
# чтобы понять, какой именно клиент ещё жив.
YTDLP_CLIENT_SETS: tuple[tuple[str, ...], ...] = (
    ("tv_embedded", "web_safari", "mweb"),
    ("tv_embedded",),
    ("web_safari",),
    ("mweb",),
)

# Клиенты pytubefix (попытка 2) — полностью независимая реализация Innertube.
# Каждая ссылка проверяется probe-запросом: если клиент отдал SABR/UMP,
# который AVPlayer не играет, он отбраковывается.
PYTUBEFIX_CLIENTS: tuple[str, ...] = ("IOS", "WEB")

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
}

# SoundCloud без авторизации часто отдаёт только 30-секундные preview —
# такие треки не должны попадать ни в поиск, ни в фолбэк.
SC_PREVIEW_MAX_SECONDS = 45.0

# Сколько кандидатов SoundCloud проверяем в oEmbed-фолбэке, пока не найдём
# полный (не preview) трек с живым потоком.
SC_FALLBACK_CANDIDATES = 5

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("music-backend")


# ---------------------------------------------------------------- Ошибки

class StreamExtractionError(RuntimeError):
    """Все попытки извлечения (yt-dlp, pytubefix и SoundCloud-фолбэк) не удались.

    Несёт реальную причину сбоя каждого движка — она попадает в HTTP 502,
    который /play и /stream возвращают вместо прежнего безликого 404.
    """

    def __init__(self, message: str, ytdlp_error: str = "",
                 pytubefix_error: str = "", soundcloud_error: str = ""):
        super().__init__(message)
        self.ytdlp_error = ytdlp_error
        self.pytubefix_error = pytubefix_error
        self.soundcloud_error = soundcloud_error


def _short_error(exc: Exception, limit: int = 300) -> str:
    """Компактное человекочитаемое описание исключения: одна строка, без 'ERROR: '."""
    text = " ".join(str(exc).split())
    if text.lower().startswith("error:"):
        text = text[6:].strip()
    text = text[:limit]
    return text or exc.__class__.__name__


def _is_bot_check(text: str) -> bool:
    """Похоже ли сообщение ошибки на блокировку «Sign in to confirm you're not a bot»."""
    lowered = (text or "").lower()
    return any(marker in lowered for marker in (
        "not a bot", "confirm you", "bot-check", "проверка на бота",
    ))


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

# Память «YouTube player API сейчас заблокирован bot-check с этого IP»:
# после первой блокировки попытки yt-dlp/pytubefix пропускаются 10 минут,
# и все треки сразу идут через быстрый SoundCloud-фолбэк.
YOUTUBE_BLOCKED = TTLCache(YOUTUBE_BLOCK_TTL_SECONDS, max_entries=1)
_YT_BLOCK_KEY = "youtube:player-api"

# Блокировки извлечения: по одной на videoId — одинаковый трек не извлекается
# дважды параллельно, но РАЗНЫЕ треки (текущий и предзагружаемый следующий)
# больше не ждут друг друга, как это было с одним глобальным локом. Семафор
# ограничивает число одновременных извлечений, чтобы предзагрузка очереди
# не устроила лавину запросов к YouTube.
_KEY_LOCKS: dict[str, threading.Lock] = {}
_KEY_LOCKS_GUARD = threading.Lock()
_MAX_PARALLEL_EXTRACTS = 3
_EXTRACT_SLOTS = threading.Semaphore(_MAX_PARALLEL_EXTRACTS)


def _key_lock(video_id: str) -> threading.Lock:
    """Блокировка извлечения для конкретного трека (создаётся лениво)."""
    with _KEY_LOCKS_GUARD:
        lock = _KEY_LOCKS.get(video_id)
        if lock is None:
            lock = threading.Lock()
            _KEY_LOCKS[video_id] = lock
        return lock


def mark_youtube_blocked(reason: str = "bot-check") -> None:
    YOUTUBE_BLOCKED.set(_YT_BLOCK_KEY, reason)


def youtube_marked_blocked() -> bool:
    return YOUTUBE_BLOCKED.get(_YT_BLOCK_KEY) is not None


# ------------------------------------------------------- ID треков

def split_track_id(video_id: str) -> tuple[str, str]:
    """Разбирает videoId: ('soundcloud', '<числовой id>') или ('youtube', id)."""
    match = SC_TRACK_RE.match(video_id)
    if match:
        return "soundcloud", match.group(1)
    return "youtube", video_id


# ---------------------------------------------------------------- Cookies

@lru_cache(maxsize=1)
def _resolve_cookies_file(raw_path: str) -> Optional[str]:
    """Готовит cookies-файл для yt-dlp.

    /etc/secrets на Render монтируется read-only, а yt-dlp нужно уметь
    перезаписывать cookie-jar — поэтому файл оттуда копируется в /tmp
    и дальше используется именно копия."""
    if not os.path.isfile(raw_path):
        log.warning("YTDLP_COOKIES_FILE указан, но файла не существует: %s", raw_path)
        return None
    if os.access(raw_path, os.W_OK):
        return raw_path
    try:
        digest = hashlib.sha1(raw_path.encode()).hexdigest()[:10]
        dst = os.path.join(tempfile.gettempdir(), f"yt_cookies_{digest}.txt")
        if not os.path.exists(dst):
            shutil.copyfile(raw_path, dst)
            os.chmod(dst, 0o600)
        log.info("cookies скопированы %s -> %s (исходник read-only)", raw_path, dst)
        return dst
    except OSError as exc:
        log.warning("не удалось скопировать cookies %s в /tmp (%s) — использую оригинал",
                    raw_path, exc)
        return raw_path


def cookies_file() -> Optional[str]:
    raw = os.getenv("YTDLP_COOKIES_FILE", "").strip()
    if not raw:
        return None
    return _resolve_cookies_file(raw)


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
    cookies = cookies_file()
    if cookies:
        opts["cookiefile"] = cookies
    return opts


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


# ---------------------------------------------------------------- Поиск

def _entry_artist(entry: dict) -> str:
    return (entry.get("uploader") or entry.get("channel")
            or entry.get("uploader_id") or "")


def _search_youtube(query: str, limit: int) -> list[dict]:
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
                "artist": _entry_artist(entry),
                "duration": entry.get("duration"),
                "thumbnailURL": pick_thumbnail(entry),
            }
        )
    return results[:limit]


def _search_soundcloud(query: str, limit: int) -> list[dict]:
    """Поиск в SoundCloud через scsearch{limit}:... (экстрактор встроен в yt-dlp).

    SoundCloud не блокирует серверные IP и не требует cookies. Треки получают
    videoId с префиксом «sc_», 30-секундные preview отфильтровываются."""
    opts = ydl_base_opts() | {
        "extract_flat": True,
        "skip_download": True,
        "playlistend": limit,
    }
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(f"scsearch{limit}:{query}", download=False)

    results: list[dict] = []
    seen: set[str] = set()
    for entry in info.get("entries") or []:
        sc_id = str(entry.get("id") or "").strip()
        title = (entry.get("title") or "").strip()
        duration = entry.get("duration")
        if not sc_id or not title or sc_id in seen:
            continue
        if duration and float(duration) <= SC_PREVIEW_MAX_SECONDS:
            continue  # 30-секундные preview бесполезны для плеера
        seen.add(sc_id)
        results.append(
            {
                "videoId": f"sc_{sc_id}",
                "title": title,
                "artist": _entry_artist(entry),
                "duration": duration,
                "thumbnailURL": pick_thumbnail(entry),
            }
        )
    return results[:limit]


def _merge_search_results(youtube: list[dict], soundcloud: list[dict], limit: int) -> list[dict]:
    """Чередует выдачу YouTube и SoundCloud (2 трека YouTube, 1 SoundCloud),
    убирая дубликаты по id и нормализованному названию."""
    def norm_title(title: str) -> str:
        return re.sub(r"\s+", " ", (title or "").lower()).strip()

    yt = list(youtube)
    sc = list(soundcloud)
    merged: list[dict] = []
    seen_ids: set[str] = set()
    seen_titles: set[str] = set()
    yi = si = 0
    while len(merged) < limit and (yi < len(yt) or si < len(sc)):
        # каждый третий слот отдаём SoundCloud, если он ещё не исчерпан
        prefer_sc = si < len(sc) and (len(merged) % 3 == 2 or yi >= len(yt))
        if prefer_sc:
            item = sc[si]
            si += 1
        else:
            item = yt[yi]
            yi += 1
        video_id = item.get("videoId") or ""
        title_key = norm_title(item.get("title") or "")
        if video_id in seen_ids or (title_key and title_key in seen_titles):
            continue
        seen_ids.add(video_id)
        if title_key:
            seen_titles.add(title_key)
        merged.append(item)
    return merged


def search_sync(query: str, limit: int) -> list[dict]:
    """Объединённый поиск: YouTube (ytsearch) + SoundCloud (scsearch).

    Оба источника запускаются ПАРАЛЛЕЛЬНО в двух потоках: общее время поиска
    ≈ самому медленному источнику, а не сумме обоих. Источники независимы:
    если один упал (лимиты, блокировка), второй заполняет выдачу целиком.
    Полный провал обоих — RuntimeError."""
    youtube: list[dict] = []
    soundcloud: list[dict] = []
    yt_error = ""
    sc_error = ""

    def run_youtube() -> None:
        nonlocal youtube, yt_error
        try:
            youtube = _search_youtube(query, limit)
        except Exception as exc:
            yt_error = _short_error(exc)
            log.warning("поиск YouTube не удался: %s", yt_error)

    def run_soundcloud() -> None:
        nonlocal soundcloud, sc_error
        try:
            soundcloud = _search_soundcloud(query, limit)
        except Exception as exc:
            sc_error = _short_error(exc)
            log.warning("поиск SoundCloud не удался: %s", sc_error)

    with ThreadPoolExecutor(max_workers=2) as pool:
        yt_future = pool.submit(run_youtube)
        sc_future = pool.submit(run_soundcloud)
        yt_future.result()
        sc_future.result()

    if not youtube and not soundcloud:
        raise RuntimeError(
            f"поиск не дал результатов — YouTube: {yt_error or 'пусто'} | "
            f"SoundCloud: {sc_error or 'пусто'}"
        )
    return _merge_search_results(youtube, soundcloud, limit)


# ------------------------------------------------------- Каскад извлечения

def _probe_stream_url(url: str, headers: dict, timeout: float = 8.0,
                      hls: bool = False) -> tuple[bool, str]:
    """Проверяет, что поток реально доступен с IP этого сервера.

    Отсекает: 403/410 (IP-привязка, PO Token, протухание), ответы протокола
    SABR/UMP (application/vnd.yt-ump) и пустые HLS-плейлисты — их AVPlayer
    проиграть не может. Для HLS ссылка должна быть валидным m3u8-плейлистом
    (#EXTM3U). Возвращает (ok, причина_сбоя)."""
    request_headers = {
        "User-Agent": headers.get("User-Agent", USER_AGENT),
        "Referer": headers.get("Referer", "https://www.youtube.com/"),
    }
    if not hls:
        request_headers["Range"] = "bytes=0-1"
    try:
        with httpx.Client(follow_redirects=True, timeout=timeout) as client:
            resp = client.get(url, headers=request_headers)
        ctype = (resp.headers.get("content-type") or "").lower()
        if resp.status_code not in (200, 206) or "ump" in ctype:
            return False, f"HTTP {resp.status_code}, content-type={ctype or 'нет'}"
        if hls and not resp.text.lstrip().startswith("#EXTM3U"):
            return False, f"плейлист не m3u8 (content-type={ctype or 'нет'})"
        return True, ""
    except Exception as exc:
        return False, _short_error(exc, 120)


def _extract_yt_dlp_once(video_id: str, clients: tuple[str, ...]) -> dict:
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
    """Попытка 1: yt-dlp с клиентами YouTube (tv_embedded / web_safari / mweb)
    и форматом bestaudio[ext=m4a]/140/bestaudio/best.

    Каждая полученная ссылка проверяется живым Range-запросом (_probe_stream_url):
    если googlevideo отдаёт 403 или SABR/UMP, берётся следующий набор клиентов.
    Если задан YTDLP_COOKIES_FILE в read-only каталоге (/etc/secrets) — файл
    автоматически копируется в /tmp, чтобы yt-dlp мог обновлять cookie-jar."""
    errors: list[str] = []
    for clients in YTDLP_CLIENT_SETS:
        try:
            info = _extract_yt_dlp_once(video_id, clients)
        except Exception as exc:
            error = _short_error(exc)
            errors.append(f"[{'+'.join(clients)}] {error}")
            # Bot-check одинаково валит все клиенты player API — перебирать
            # остальные наборы бессмысленно, это только затягивает путь к
            # SoundCloud-фолбэку на десятки секунд. Сразу выходим.
            if _is_bot_check(error):
                log.warning("yt-dlp: bot-check (%s) — оставшиеся наборы клиентов пропущены",
                            "+".join(clients))
                break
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
    """Попытка 2 (резервный движок): pytubefix — клиенты IOS и WEB.

    Полностью независимая от yt-dlp реализация Innertube: когда yt-dlp
    заблокирован, pytubefix часто всё ещё достаёт поток. Каждая ссылка так же
    проверяется probe-запросом: если клиент отдал SABR/UMP — он отбраковывается."""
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


# ------------------------------------------------- SoundCloud

def _pick_soundcloud_audio(info: dict) -> tuple[str, bool]:
    """Выбирает лучший аудиоформат SoundCloud.

    Предпочтение — прогрессивному HTTP-потоку (mp3, работает с Range как есть),
    иначе HLS (m3u8). Возвращает (url, это_hls)."""
    formats = [f for f in (info.get("formats") or [])
               if is_audio_only(f) and f.get("url")]
    if formats:
        progressive = [f for f in formats if "m3u8" not in (f.get("protocol") or "")]
        pool = progressive or formats
        pool.sort(key=lambda f: f.get("abr") or f.get("tbr") or 0, reverse=True)
        chosen = pool[0]
        return chosen["url"], "m3u8" in (chosen.get("protocol") or "")

    url = info.get("url") or ""
    if not url:
        raise RuntimeError("SoundCloud не вернул аудиоформат")
    return url, ".m3u8" in url or "playlist.m3u8" in url


def extract_stream_soundcloud(sc_id: str) -> dict:
    """Извлечение аудиопотока SoundCloud по числовому id трека.

    Экстрактор yt-dlp поддерживает прямой адрес
    https://api.soundcloud.com/tracks/{id} — permalink не нужен, извлечение
    работает даже с холодным кэшем. Отдаёт стабильный MP3 (progressive) или
    HLS (m3u8) — оба формата AVPlayer играет нативно, а CDN SoundCloud
    не блокирует клиентские IP."""
    opts = ydl_base_opts() | {"skip_download": True}
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(f"https://api.soundcloud.com/tracks/{sc_id}", download=False)

    url, is_hls = _pick_soundcloud_audio(info)
    ok, probe_error = _probe_stream_url(url, SOUNDCLOUD_HEADERS, hls=is_hls)
    if not ok:
        raise RuntimeError(f"поток SoundCloud недоступен: {probe_error}")

    log.info("soundcloud: поток трека %s (%s, %.0f kbps)",
             sc_id, "hls" if is_hls else "mp3", info.get("abr") or 0)
    return {
        "url": url,
        "duration": info.get("duration"),
        "headers": dict(SOUNDCLOUD_HEADERS),
        "engine": "soundcloud",
        "hls": is_hls,
    }


def _fetch_youtube_title(video_id: str) -> str:
    """Название трека через oEmbed YouTube — этот эндпоинт не блокируется
    даже тогда, когда player API закрыт «Sign in to confirm you're not a bot»."""
    with httpx.Client(follow_redirects=True, timeout=10) as client:
        resp = client.get(
            "https://www.youtube.com/oembed",
            params={"url": f"https://www.youtube.com/watch?v={video_id}",
                    "format": "json"},
            headers={"User-Agent": USER_AGENT},
        )
    if resp.status_code != 200:
        raise RuntimeError(f"oEmbed недоступен: HTTP {resp.status_code}")
    title = (resp.json().get("title") or "").strip()
    if not title:
        raise RuntimeError("oEmbed не вернул название трека")
    return title


def _clean_title_for_search(title: str) -> str:
    """Убирает из названия скобочные хвосты («(Official Music Video)» и т.п.) —
    так поисковый запрос ближе к названию трека в SoundCloud."""
    cleaned = re.sub(r"\([^)]*\)|\[[^\]]*\]", " ", title)
    cleaned = re.sub(r"\s+", " ", cleaned).strip(" -–—|")
    cleaned = cleaned[:120].strip()
    return cleaned or title[:120]


def _soundcloud_candidates(entries: list[dict]) -> list[dict]:
    """Отбрасывает 30-секундные preview; если остались только preview,
    возвращает самый длинный (лучше что-то, чем ничего)."""
    full = [e for e in entries if (e.get("duration") or 0) > SC_PREVIEW_MAX_SECONDS]
    if full:
        return full
    if entries:
        return [max(entries, key=lambda e: e.get("duration") or 0)]
    return []


def extract_stream_via_soundcloud_fallback(video_id: str) -> dict:
    """ГЛАВНЫЙ ФОЛБЭК, когда YouTube заблокировал извлечение с IP сервера.

    Название трека берётся из oEmbed YouTube (не блокируется), затем этот трек
    ищется в SoundCloud через scsearch и отдаётся его аудиопоток. Перебирается
    до SC_FALLBACK_CANDIDATES кандидатов, пока не найдётся полный трек с живой
    ссылкой (30-секундные preview отфильтровываются по длительности)."""
    title = _fetch_youtube_title(video_id)
    query = _clean_title_for_search(title)
    log.info("soundcloud-фолбэк: %s -> «%s»", video_id, query)

    opts = ydl_base_opts() | {
        "extract_flat": True,
        "skip_download": True,
        "playlistend": SC_FALLBACK_CANDIDATES,
    }
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(f"scsearch{SC_FALLBACK_CANDIDATES}:{query}", download=False)

    candidates = _soundcloud_candidates(list(info.get("entries") or []))
    if not candidates:
        raise RuntimeError(f"в SoundCloud ничего не нашлось по запросу «{query}»")

    last_error = ""
    for entry in candidates:
        sc_id = str(entry.get("id") or "").strip()
        if not sc_id:
            continue
        try:
            stream = extract_stream_soundcloud(sc_id)
        except Exception as exc:
            last_error = _short_error(exc)
            log.warning("soundcloud-фолбэк: кандидат %s не подошёл (%s)", sc_id, last_error)
            continue
        stream["engine"] = "soundcloud:oembed-fallback"
        log.info("soundcloud-фолбэк: %s заменён треком SoundCloud %s «%s»",
                 video_id, sc_id, (entry.get("title") or "").strip())
        return stream

    raise RuntimeError(
        f"ни один кандидат SoundCloud по запросу «{query}» не дал живой поток ({last_error})"
    )


# ------------------------------------------------- Диспетчер каскада

def extract_stream_sync(video_id: str) -> dict:
    """Каскадное извлечение прямой ссылки на лучший аудиопоток.

    SoundCloud (sc_...) — сразу из SoundCloud. YouTube-трек:
      1) yt-dlp (tv_embedded/web_safari/mweb с probe-проверкой каждой ссылки);
      2) pytubefix (IOS/WEB);
      3) главный фолбэк: oEmbed-название -> SoundCloud (scsearch).
    После первой bot-блокировки YouTube попытки 1-2 пропускаются 10 минут.
    При провале всех попыток бросает StreamExtractionError с реальными причинами."""
    source, real_id = split_track_id(video_id)
    if source == "soundcloud":
        return extract_stream_soundcloud(real_id)

    ytdlp_error = ""
    pytubefix_error = ""

    if youtube_marked_blocked():
        ytdlp_error = ("попытки YouTube пропущены: player API помечена заблокированной "
                       "на этом IP (bot-check), повторная проверка через 10 минут")
        log.info("YouTube помечен заблокированным — трек %s сразу через SoundCloud-фолбэк",
                 video_id)
    else:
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
        else:
            log.info("pytubefix: резервный движок спас %s (engine=%s)",
                     video_id, info.get("engine"))
            return info

        if _is_bot_check(ytdlp_error) or _is_bot_check(pytubefix_error):
            mark_youtube_blocked("bot-check по обоим движкам")

    # Главный фолбэк: oEmbed -> SoundCloud
    try:
        return extract_stream_via_soundcloud_fallback(video_id)
    except Exception as exc:
        soundcloud_error = _short_error(exc)
        log.warning("soundcloud-фолбэк для %s не удался: %s", video_id, soundcloud_error)
        raise StreamExtractionError(
            f"Аудиопоток извлечь не удалось — yt-dlp: {ytdlp_error or 'не запускался'} | "
            f"pytubefix: {pytubefix_error or 'не запускался'} | "
            f"soundcloud-фолбэк: {soundcloud_error}",
            ytdlp_error=ytdlp_error,
            pytubefix_error=pytubefix_error,
            soundcloud_error=soundcloud_error,
        ) from None


def get_stream_info(video_id: str, force_refresh: bool = False) -> dict:
    """Прямая ссылка с кэшем на 2 часа.

    Извлечение синхронизируется по videoId: один и тот же трек не извлекается
    дважды параллельно (двойная проверка кэша под локом), а разные треки —
    например, текущий и предзагружаемый следующий — не ждут друг друга.
    Семафор ограничивает число одновременных извлечений сверху."""
    if not force_refresh:
        cached = STREAM_CACHE.get(video_id)
        if cached:
            return cached
        failed = FAILED_CACHE.get(video_id)
        if failed:
            raise StreamExtractionError(str(failed))

    with _key_lock(video_id), _EXTRACT_SLOTS:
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

@asynccontextmanager
async def lifespan(_: FastAPI):
    """При остановке сервера закрываем общий upstream-клиент с его пулом соединений."""
    global _UPSTREAM_CLIENT
    yield
    if _UPSTREAM_CLIENT is not None:
        await _UPSTREAM_CLIENT.aclose()
        _UPSTREAM_CLIENT = None


app = FastAPI(title="Music Backend", version=APP_VERSION, lifespan=lifespan)


def validate_video_id(video_id: str) -> str:
    if not VIDEO_ID_RE.fullmatch(video_id):
        raise HTTPException(status_code=400,
                            detail="Ожидается videoId YouTube (11 символов) "
                                   "или SoundCloud-трек в формате sc_<числовой id>")
    return video_id


@app.get("/")
async def root() -> dict:
    return {
        "service": "music-backend",
        "version": APP_VERSION,
        "engines": [
            "yt-dlp (tv_embedded/web_safari/mweb)",
            "pytubefix (IOS/WEB)",
            "SoundCloud через yt-dlp (scsearch + api.soundcloud.com/tracks/{id})",
            "oEmbed-фолбэк YouTube -> SoundCloud",
        ],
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
        "soundcloud": True,
        "youtubeBlocked": youtube_marked_blocked(),
        "cachedStreams": STREAM_CACHE.size(),
        "cachedSearches": SEARCH_CACHE.size(),
    }


@app.get("/search")
async def search(
    request: Request,
    q: str = Query(..., description="Поисковый запрос"),
    limit: int = Query(20, ge=1, le=50),
) -> Response:
    """Поиск по YouTube + SoundCloud с компактным JSON-ответом.

    Тело сериализуется без пробелов и отдаётся в gzip (если клиент послал
    Accept-Encoding: gzip — URLSession на iOS делает это всегда и расжимает
    ответ прозрачно): выдача на 20 треков уезжает ~3 КБ вместо ~15-20 КБ,
    на мобильном канале это заметно быстрее. Cache-Control на 5 минут
    позволяет URLSession отдавать повторные запросы из локального кэша.
    Аудио-эндпоинты /play и /stream gzip не затрагивает — AVPlayer'у нужен
    чистый поток с корректными Range-заголовками."""
    query = q.strip()
    if not query:
        raise HTTPException(status_code=400, detail="Пустой поисковый запрос")

    cache_key = f"{limit}:{query.lower()}"
    results = SEARCH_CACHE.get(cache_key)
    if results is None:
        try:
            results = await asyncio.to_thread(search_sync, query, limit)
        except Exception as exc:
            log.warning("search failed: %s", exc)
            raise HTTPException(status_code=502,
                                detail=f"Не удалось выполнить поиск: {exc}")

        if not results:
            raise HTTPException(status_code=404, detail="Ничего не найдено")

        SEARCH_CACHE.set(cache_key, results)

    body = json.dumps({"query": query, "results": results},
                      ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    headers = {
        "Cache-Control": f"public, max-age={SEARCH_CLIENT_CACHE_SECONDS}",
        "Vary": "Accept-Encoding",
    }
    if "gzip" in (request.headers.get("accept-encoding") or "").lower():
        body = gzip.compress(body, compresslevel=6)
        headers["Content-Encoding"] = "gzip"
    return Response(content=body, media_type="application/json; charset=utf-8",
                    headers=headers)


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
    которые выполняет нативный AVPlayer перед началом воспроизведения.
    videoId может быть YouTube (11 символов) или SoundCloud (sc_<id>)."""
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

HLS_URI_RE = re.compile(r'URI="([^"]+)"')

# Общий клиент с пулом keep-alive соединений: AVPlayer на каждый трек выполняет
# HEAD, затем GET и далее Range-дочитки — с общим клиентом все они идут по уже
# установленному TLS-соединению, без нового handshake на каждый запрос (на
# Render это экономит 0.2-0.5 с на каждый запрос к CDN).
_UPSTREAM_CLIENT: Optional[httpx.AsyncClient] = None


def upstream_client() -> httpx.AsyncClient:
    """Ленивый общий AsyncClient для проксирования (создаётся один раз)."""
    global _UPSTREAM_CLIENT
    if _UPSTREAM_CLIENT is None:
        _UPSTREAM_CLIENT = httpx.AsyncClient(
            follow_redirects=True,
            timeout=httpx.Timeout(20.0, read=120.0),
            limits=httpx.Limits(max_connections=32, max_keepalive_connections=8),
        )
    return _UPSTREAM_CLIENT


def _rewrite_hls_playlist(text: str, base_url: str) -> str:
    """Переписывает относительные URI сегментов HLS-плейлиста в абсолютные,
    чтобы AVPlayer, получивший плейлист через /play/{id}, забирал сегменты
    напрямую с CDN SoundCloud."""
    rewritten: list[str] = []
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith("#"):
            match = HLS_URI_RE.search(stripped)
            if match and not match.group(1).startswith("http"):
                stripped = stripped.replace(
                    f'URI="{match.group(1)}"',
                    f'URI="{urljoin(base_url, match.group(1))}"',
                )
            rewritten.append(stripped)
        elif stripped.startswith("http"):
            rewritten.append(stripped)
        else:
            rewritten.append(urljoin(base_url, stripped))
    return "\n".join(rewritten) + "\n"


async def proxy_audio(video_id: str, info: dict, request: Request) -> Any:
    """Проксирует аудиопоток через сервер с поддержкой HEAD и Range (bytes=0-1) для iOS AVPlayer.

    HLS-потоки (SoundCloud m3u8) обрабатываются отдельно: плейлист забирается
    целиком, относительные URI переписываются в абсолютные и отдаются AVPlayer
    с правильным content-type — сегменты плеер забирает напрямую с CDN."""
    upstream_url = info["url"]
    extracted_headers = info.get("headers") or {}
    is_hls = bool(info.get("hls"))

    headers = {
        "User-Agent": extracted_headers.get("User-Agent", USER_AGENT),
        "Referer": extracted_headers.get("Referer", "https://www.youtube.com/"),
    }
    range_header = request.headers.get("range")
    if range_header and not is_hls:
        headers["Range"] = range_header

    # Общий клиент: keep-alive соединения переиспользуются между запросами
    # (HEAD -> GET -> Range-дочитки одного трека и между разными треками).
    client = upstream_client()
    try:
        req = client.build_request("GET", upstream_url, headers=headers)
        upstream = await client.send(req, stream=True)

        # Если ссылка протухла или дала 403 — обновляем кэш один раз и повторяем
        if upstream.status_code in (403, 410):
            await upstream.aclose()
            STREAM_CACHE.delete(video_id)
            fresh_info = await asyncio.to_thread(get_stream_info, video_id, True)
            upstream_url = fresh_info["url"]
            is_hls = bool(fresh_info.get("hls"))
            headers = {
                "User-Agent": (fresh_info.get("headers") or {}).get("User-Agent", USER_AGENT),
                "Referer": (fresh_info.get("headers") or {}).get("Referer",
                                                                 "https://www.youtube.com/"),
            }
            req = client.build_request("GET", upstream_url, headers=headers)
            upstream = await client.send(req, stream=True)
    except Exception as exc:
        raise HTTPException(status_code=502, detail=f"Аудиопоток недоступен: {exc}")

    if upstream.status_code >= 400:
        code = upstream.status_code
        await upstream.aclose()
        raise HTTPException(status_code=502, detail=f"Источник аудио вернул HTTP {code}")

    content_type = (upstream.headers.get("content-type") or "").lower()

    # ----- HLS-плейлист: читаем целиком и переписываем URI -----
    if "mpegurl" in content_type:
        playlist_bytes = await upstream.aread()
        base_url = str(upstream.url)
        status_code = upstream.status_code
        content_type_header = upstream.headers.get("content-type")
        await upstream.aclose()
        rewritten = _rewrite_hls_playlist(playlist_bytes.decode("utf-8", errors="replace"),
                                          base_url)
        payload = rewritten.encode("utf-8")
        response_headers = {
            "Content-Type": content_type_header
                            or "application/vnd.apple.mpegurl",
            "Content-Length": str(len(payload)),
            "Cache-Control": "no-store",
            "Accept-Ranges": "none",
        }
        if request.method == "HEAD":
            return Response(status_code=200, headers=response_headers)
        return Response(status_code=status_code, headers=response_headers, content=payload)

    # ----- Обычный прогрессивный поток (mp3/m4a): как раньше -----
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
        return Response(status_code=status_code, headers=response_headers)

    async def byte_iterator():
        try:
            async for chunk in upstream.aiter_bytes(64 * 1024):
                yield chunk
        finally:
            await upstream.aclose()

    return StreamingResponse(
        byte_iterator(),
        status_code=upstream.status_code,
        headers=response_headers,
        media_type=response_headers.get("Content-Type") or response_headers.get("content-type", "audio/mp4"),
    )

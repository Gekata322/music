//
//  YouTubeMusicService.swift
//  Music
//
//  Поиск треков и получение аудиопотоков YouTube / YouTube Music.
//
//  Источники (по приоритету):
//    1. Собственный сервер аудио (backend/ — FastAPI + yt-dlp, адрес задаётся
//       в Настройках → «Сервер аудио»): мгновенный поиск и нативные потоки
//       для AVPlayer без зеркал, WKWebView и ошибки YouTube 152;
//    2. YouTube Data API v3 (опционально, по ключу из Google Cloud) — поиск
//       и импорт плейлистов;
//    3. Piped API (публичные инстансы + зеркала) и Invidious API — резерв,
//       если сервер не указан или недоступен.
//
//  Все запросы к резервным зеркалам идут по очереди: первое рабочее выигрывает.
//

import Foundation

// MARK: - Ошибки

enum YouTubeMusicError: LocalizedError {
    case emptyQuery
    case serverError(status: Int)
    case badPayload(detail: String)
    case noWorkingInstance(detail: String)
    case streamUnavailable
    case soundcloudNeedsBackend
    case invalidPlaylistURL
    case playlistNotSupported(listID: String)

    var errorDescription: String? {
        switch self {
        case .emptyQuery:
            return "Введите поисковый запрос."
        case .serverError(let status):
            return "Источник вернул ошибку HTTP \(status). Проверь адрес сервера аудио или попробуй другое зеркало в Настройках."
        case .badPayload(let detail):
            return "Источник вернул неожиданный формат ответа (\(detail)). Проверь сервер аудио или попробуй другое зеркало."
        case .noWorkingInstance(let detail):
            return "Ни один источник не ответил. Проверь интернет, адрес сервера аудио или зеркала в Настройках.\n\nПодробности: \(detail)"
        case .streamUnavailable:
            return "Не удалось получить аудиопоток ни с одного источника. Если задан сервер аудио — проверь его адрес в Настройках; иначе попробуй ещё раз или смени зеркала."
        case .soundcloudNeedsBackend:
            return "Трек из SoundCloud (id с префиксом sc_) играет только через сервер аудио. Укажи его адрес в Настройках → «Сервер аудио»."
        case .invalidPlaylistURL:
            return "Ссылка не похожа на плейлист YouTube. Ожидается формат youtube.com/playlist?list=PL…"
        case .playlistNotSupported(let listID):
            return "Плейлист \(listID) недоступен для импорта (смешанные Mix-подборки и приватные списки API не отдают)."
        }
    }
}

// MARK: - Сервис

@MainActor
final class YouTubeMusicService {

    // MARK: Стандартные зеркала

    /// Публичные API-инстансы Piped (первое — основное, остальные резервные).
    static let defaultPipedInstances: [String] = [
        "https://pipedapi.kavin.rocks",
        "https://pipedapi.adminforge.de",
        "https://api.piped.private.coffee",
        "https://pipedapi.reallyaweso.me",
        "https://pipedapi.drgns.space"
    ]

    /// Публичные инстансы Invidious (резервные источники).
    static let defaultInvidiousInstances: [String] = [
        "https://inv.nadeko.net",
        "https://yewtu.be",
        "https://invidious.nerdvpn.de",
        "https://invidious.private.coffee",
        "https://iv.melmac.space"
    ]

    private enum StorageKey {
        static let backendURL = "yt.backend.url"
        static let pipedInstances = "yt.piped.instances"
        static let invidiousInstances = "yt.invidious.instances"
        static let youTubeAPIKey = "yt.dataapi.key"
    }

    private let session: URLSession
    /// Отдельная сессия для своего сервера: бесплатные тарифы Render/Koyeb
    /// просыпаются изо сна до минуты, поэтому таймауты длиннее.
    private let backendSession: URLSession

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)

        let backendConfiguration = URLSessionConfiguration.default
        backendConfiguration.timeoutIntervalForRequest = 45
        backendConfiguration.timeoutIntervalForResource = 120
        backendConfiguration.waitsForConnectivity = false
        backendSession = URLSession(configuration: backendConfiguration)
    }

    // MARK: Настройки сервера и зеркал

    /// Базовый URL задеплоенного бэкенда (backend/ на Render/Koyeb).
    /// Пустая строка — сервер не задан, работаем через зеркала.
    var backendBaseURL: String {
        UserDefaults.standard.string(forKey: StorageKey.backendURL) ?? ""
    }

    /// Задан ли собственный сервер аудио.
    var hasBackend: Bool { !backendBaseURL.isEmpty }

    func saveBackendURL(_ raw: String) {
        let normalized = Self.normalizedInstanceURL(raw) ?? ""
        UserDefaults.standard.set(normalized, forKey: StorageKey.backendURL)
    }

    /// URL воспроизведения: {backend}/play/{videoId}.
    /// Сервер сам извлекает аудио (YouTube → SoundCloud-фолбэк) и отдаёт поток
    /// с поддержкой Range — AVPlayer играет напрямую с сервера, без IP-привязки
    /// googlevideo-ссылок и без параметров: проксирование включено по умолчанию.
    func backendPlayURL(videoId: String) -> URL? {
        guard hasBackend else { return nil }
        return URL(string: backendBaseURL + "/play/" + videoId)
    }

    var pipedInstances: [String] {
        let stored = Self.loadList(StorageKey.pipedInstances)
        return stored.isEmpty ? Self.defaultPipedInstances : stored
    }

    var invidiousInstances: [String] {
        let stored = Self.loadList(StorageKey.invidiousInstances)
        return stored.isEmpty ? Self.defaultInvidiousInstances : stored
    }

    var youTubeAPIKey: String {
        UserDefaults.standard.string(forKey: StorageKey.youTubeAPIKey) ?? ""
    }

    func savePipedInstances(_ list: [String]) {
        Self.saveList(list, key: StorageKey.pipedInstances)
    }

    func saveInvidiousInstances(_ list: [String]) {
        Self.saveList(list, key: StorageKey.invidiousInstances)
    }

    func saveYouTubeAPIKey(_ key: String) {
        UserDefaults.standard.set(key.trimmingCharacters(in: .whitespacesAndNewlines), forKey: StorageKey.youTubeAPIKey)
    }

    static func loadList(_ key: String) -> [String] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return list.filter { !$0.isEmpty }
    }

    static func saveList(_ list: [String], key: String) {
        let cleaned = list
            .compactMap { normalizedInstanceURL($0) }
            .filter { !$0.isEmpty }
        if let data = try? JSONEncoder().encode(cleaned) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// Нормализует URL инстанса: добавляет https:// и убирает лишние слэши.
    static func normalizedInstanceURL(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if !value.hasPrefix("http://") && !value.hasPrefix("https://") {
            value = "https://" + value
        }
        while value.hasSuffix("/") {
            value.removeLast()
        }
        guard value.count > "https://".count, URL(string: value) != nil else { return nil }
        return value
    }

    // MARK: Поиск

    /// Ищет треки: сначала через собственный сервер (если задан), затем —
    /// YouTube Data API (если есть ключ), затем зеркала Piped → Invidious.
    func search(_ query: String) async throws -> [Track] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw YouTubeMusicError.emptyQuery }

        var lastError = ""

        // 1. Собственный сервер аудио: мгновенный поиск через yt-dlp без зеркал.
        if hasBackend {
            do {
                let items = try await backendSearch(query: trimmed)
                if !items.isEmpty { return Self.deduplicated(items) }
            } catch {
                lastError = "Сервер аудио: \(error.localizedDescription)"
            }
        }

        // 2. Ключ YouTube Data API v3 (опционально).
        if !youTubeAPIKey.isEmpty {
            if let results = try? await searchViaYouTubeDataAPI(trimmed), !results.isEmpty {
                return Self.deduplicated(results)
            }
        }

        // 3. Зеркала Piped, затем Invidious — резерв, если сервер не задан.
        for base in pipedInstances {
            do {
                let items = try await pipedSearch(query: trimmed, base: base)
                if !items.isEmpty { return Self.deduplicated(items) }
            } catch {
                lastError = error.localizedDescription
            }
        }
        for base in invidiousInstances {
            do {
                let items = try await invidiousSearch(query: trimmed, base: base)
                if !items.isEmpty { return Self.deduplicated(items) }
            } catch {
                lastError = error.localizedDescription
            }
        }
        throw YouTubeMusicError.noWorkingInstance(detail: lastError)
    }

    /// Поиск через собственный сервер: GET /search?q=...&limit=20
    /// Ответ бэкенда: {"query": ..., "results": [{videoId, title, artist, duration, thumbnailURL}]}
    private func backendSearch(query: String, limit: Int = 20) async throws -> [Track] {
        var components = URLComponents(string: backendBaseURL + "/search")!
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        let (data, response) = try await backendSession.data(from: components.url!)
        try Self.checkHTTP(response)
        let root = try Self.jsonObject(data)
        let items = root["results"] as? [[String: Any]] ?? []
        return items.compactMap { item -> Track? in
            guard let videoId = item["videoId"] as? String, !videoId.isEmpty else { return nil }
            let title = ((item["title"] as? String) ?? "").decodingHTMLEntities()
            guard !title.isEmpty else { return nil }
            let artist = ((item["artist"] as? String) ?? "").removingTopicSuffix()
            let thumbnail = item["thumbnailURL"] as? String
            let duration = Self.flexibleDuration(item["duration"])
            return Track(videoId: videoId, title: title, artist: artist, thumbnailURL: thumbnail, duration: duration)
        }
    }

    /// Поиск через YouTube Data API v3 (videoCategoryId=10 — музыка).
    private func searchViaYouTubeDataAPI(_ query: String) async throws -> [Track] {
        var components = URLComponents(string: "https://www.googleapis.com/youtube/v3/search")!
        components.queryItems = [
            URLQueryItem(name: "part", value: "snippet"),
            URLQueryItem(name: "type", value: "video"),
            URLQueryItem(name: "videoCategoryId", value: "10"),
            URLQueryItem(name: "maxResults", value: "25"),
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "key", value: youTubeAPIKey)
        ]
        let (data, response) = try await session.data(from: components.url!)
        try Self.checkHTTP(response)
        let root = try Self.jsonObject(data)
        let items = root["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let idDict = item["id"] as? [String: Any],
                  let videoId = idDict["videoId"] as? String,
                  !videoId.isEmpty else { return nil }
            let snippet = item["snippet"] as? [String: Any] ?? [:]
            let title = ((snippet["title"] as? String) ?? "").decodingHTMLEntities()
            guard !title.isEmpty else { return nil }
            let artist = ((snippet["channelTitle"] as? String) ?? "").removingTopicSuffix()
            let thumbnails = snippet["thumbnails"] as? [String: Any] ?? [:]
            let thumbnail = ((thumbnails["high"] as? [String: Any])
                ?? (thumbnails["medium"] as? [String: Any])
                ?? (thumbnails["default"] as? [String: Any]))? ["url"] as? String
            return Track(videoId: videoId, title: title, artist: artist, thumbnailURL: thumbnail, duration: nil)
        }
    }

    /// Поиск через Piped API: /search?q=…&filter=music_songs
    private func pipedSearch(query: String, base: String) async throws -> [Track] {
        var components = URLComponents(string: base + "/search")!
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "filter", value: "music_songs")
        ]
        let (data, response) = try await session.data(from: components.url!)
        try Self.checkHTTP(response)
        let root = try Self.jsonObject(data)
        var items = Self.pipedTracks(from: root["items"] as? [[String: Any]] ?? [])

        if items.isEmpty {
            // Некоторые инстансы не отдают music_songs — пробуем обычные видео.
            var fallbackComponents = URLComponents(string: base + "/search")!
            fallbackComponents.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "filter", value: "videos")
            ]
            if let fallbackURL = fallbackComponents.url,
               let (fallbackData, _) = try? await session.data(from: fallbackURL),
               let fallbackRoot = try? Self.jsonObject(fallbackData) {
                items = Self.pipedTracks(from: fallbackRoot["items"] as? [[String: Any]] ?? [])
            }
        }
        return items
    }

    /// Поиск через Invidious API: /api/v1/search?q=…&type=video
    private func invidiousSearch(query: String, base: String) async throws -> [Track] {
        var components = URLComponents(string: base + "/api/v1/search")!
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "type", value: "video")
        ]
        let (data, response) = try await session.data(from: components.url!)
        try Self.checkHTTP(response)
        let array = try Self.jsonArray(data)
        return array.compactMap { item -> Track? in
            guard let dict = item as? [String: Any],
                  let videoId = dict["videoId"] as? String,
                  !videoId.isEmpty else { return nil }
            let title = ((dict["title"] as? String) ?? "").decodingHTMLEntities()
            guard !title.isEmpty else { return nil }
            let artist = ((dict["author"] as? String) ?? "").removingTopicSuffix()
            let duration: TimeInterval?
            if let seconds = dict["lengthSeconds"] as? Int, seconds > 0 {
                duration = TimeInterval(seconds)
            } else if let secondsString = dict["lengthSeconds"] as? String,
                      let seconds = Double(secondsString), seconds > 0 {
                duration = seconds
            } else {
                duration = nil
            }
            let thumbs = dict["videoThumbnails"] as? [[String: Any]] ?? []
            let thumbnail = (thumbs.first(where: { ($0["quality"] as? String) == "medium" })? ["url"] as? String)
                ?? thumbs.first? ["url"] as? String
            return Track(videoId: videoId, title: title, artist: artist, thumbnailURL: thumbnail, duration: duration)
        }
    }

    // MARK: Аудиопотоки

    /// Возвращает URL-кандидаты аудиопотока в порядке приоритета:
    ///   1) свой сервер: {backendURL}/play/{id} — сервер отдаёт поток сам
    ///      (с поддержкой Range и HEAD для AVPlayer);
    ///   2) зеркала Piped/Invidious — резерв, если сервер не задан.
    func resolveStreamURLs(videoId: String) async throws -> [URL] {
        if let backendURL = backendPlayURL(videoId: videoId) {
            return [backendURL]
        }
        return try await resolveMirrorStreamURLs(videoId: videoId)
    }

    /// Кандидаты аудиопотока с зеркал Piped/Invidious (резервный путь).
    /// Прямая ссылка + прокси через зеркало инстанса; AVPlayer пробует по очереди.
    func resolveMirrorStreamURLs(videoId: String) async throws -> [URL] {
        // Зеркала умеют только YouTube-id: треки SoundCloud (sc_...) играют
        // исключительно через свой сервер — не тратим время на заведомо
        // мёртвые запросы ко всем инстансам.
        guard !videoId.hasPrefix("sc_") else {
            throw YouTubeMusicError.soundcloudNeedsBackend
        }
        var lastError = ""
        for base in pipedInstances {
            do {
                let urls = try await pipedStreamURLs(videoId: videoId, base: base)
                if !urls.isEmpty { return urls }
            } catch {
                lastError = error.localizedDescription
            }
        }
        for base in invidiousInstances {
            do {
                let urls = try await invidiousStreamURLs(videoId: videoId, base: base)
                if !urls.isEmpty { return urls }
            } catch {
                lastError = error.localizedDescription
            }
        }
        // Бросаем с деталями: lastError реально читается — без этого компилятор
        // ругается «variable 'lastError' was written to, but never read».
        throw YouTubeMusicError.noWorkingInstance(detail: lastError)
    }

    /// Прогрев серверного кэша: GET /stream/{id} запускает извлечение на сервере
    /// заранее (вызывается на ~70% текущего трека), и следующий трек стартует
    /// мгновенно — прямая ссылка уже лежит в серверном кэше на 2 часа.
    /// Ошибки глушатся: prefetch никогда не ломает воспроизведение.
    func prefetchStream(videoId: String) async {
        guard hasBackend, let url = URL(string: backendBaseURL + "/stream/" + videoId) else { return }
        _ = try? await backendSession.data(from: url)
    }

    /// Пинг /health: будит спящий сервер (Render/Koyeb) и проверяет его живость.
    /// Возвращает true, если сервер ответил 2xx.
    func pingHealth() async -> Bool {
        guard hasBackend, let url = URL(string: backendBaseURL + "/health") else { return false }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode), !data.isEmpty else { return false }
            return true
        } catch {
            return false
        }
    }

    /// Потоки через Piped API: /streams/{id} -> audioStreams[] + proxyUrl
    private func pipedStreamURLs(videoId: String, base: String) async throws -> [URL] {
        let url = URL(string: base + "/streams/" + videoId)!
        let (data, response) = try await session.data(from: url)
        try Self.checkHTTP(response)
        let root = try Self.jsonObject(data)

        let audioStreams = root["audioStreams"] as? [[String: Any]] ?? []
        let proxyBase = (root["proxyUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let sorted = audioStreams.sorted {
            (Self.flexibleBitrate($0["bitrate"]) ?? 0) > (Self.flexibleBitrate($1["bitrate"]) ?? 0)
        }

        var urls: [URL] = []
        for stream in sorted {
            guard let raw = stream["url"] as? String, !raw.isEmpty else { continue }
            let mimeType = ((stream["mimeType"] as? String) ?? "").lowercased()
            let codec = ((stream["codec"] as? String) ?? "").lowercased()
            let isAudio = mimeType.contains("audio")
                || codec.contains("mp4a")
                || codec.contains("opus")
                || codec.contains("vorbis")
            guard isAudio, let directURL = URL(string: raw) else { continue }

            // Сначала прямая ссылка, затем прокси через зеркало инстанса.
            urls.append(directURL)
            if let proxyBase, !proxyBase.isEmpty,
               let proxiedURL = Self.proxiedPipedURL(raw, proxyBase: proxyBase) {
                urls.append(proxiedURL)
            }
        }
        return urls
    }

    /// Переписывает googlevideo-ссылку на прокси Piped-инстанса: proxyUrl + path + ?query&host=оригинальный_хост
    private static func proxiedPipedURL(_ raw: String, proxyBase: String) -> URL? {
        guard let source = URLComponents(string: raw), let host = source.host else { return nil }
        var proxy = proxyBase
        while proxy.hasSuffix("/") { proxy.removeLast() }
        var query = source.query ?? ""
        query += (query.isEmpty ? "" : "&") + "host=" + host
        var proxied = URLComponents(string: proxy + (source.path.isEmpty ? "/" : source.path))
        proxied?.query = query
        return proxied?.url
    }

    /// Потоки через Invidious API: /api/v1/videos/{id}?local=true (прокси через инстанс).
    private func invidiousStreamURLs(videoId: String, base: String) async throws -> [URL] {
        var components = URLComponents(string: base + "/api/v1/videos/" + videoId)!
        components.queryItems = [URLQueryItem(name: "local", value: "true")]
        let (data, response) = try await session.data(from: components.url!)
        try Self.checkHTTP(response)
        let root = try Self.jsonObject(data)
        let formats = root["adaptiveFormats"] as? [[String: Any]] ?? []
        let sorted = formats.sorted {
            (Self.flexibleBitrate($0["bitrate"]) ?? 0) > (Self.flexibleBitrate($1["bitrate"]) ?? 0)
        }
        return sorted.compactMap { format -> URL? in
            let type = ((format["type"] as? String) ?? "").lowercased()
            guard type.hasPrefix("audio") else { return nil }
            guard let raw = format["url"] as? String, !raw.isEmpty else { return nil }
            return URL(string: raw)
        }
    }

    // MARK: Импорт плейлистов

    /// Достаёт идентификатор плейлиста из ссылки (или принимает сам идентификатор PL…).
    static func extractPlaylistID(from rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("PL") || trimmed.hasPrefix("OL") || trimmed.hasPrefix("UU") || trimmed.hasPrefix("FL") {
            return trimmed
        }
        guard let components = URLComponents(string: trimmed) else { return nil }
        return components.queryItems?.first(where: { $0.name == "list" })?.value
    }

    /// Загружает публичный плейлист YouTube / YouTube Music: имя + треки.
    func fetchPlaylist(from rawURL: String) async throws -> (name: String, tracks: [Track]) {
        guard let listID = Self.extractPlaylistID(from: rawURL), !listID.isEmpty else {
            throw YouTubeMusicError.invalidPlaylistURL
        }

        var lastError = ""
        for base in pipedInstances {
            do { return try await pipedPlaylist(listID: listID, base: base) }
            catch { lastError = error.localizedDescription }
        }
        for base in invidiousInstances {
            do { return try await invidiousPlaylist(listID: listID, base: base) }
            catch { lastError = error.localizedDescription }
        }
        if !youTubeAPIKey.isEmpty {
            if let result = try? await youTubeDataPlaylist(listID: listID) { return result }
        }
        throw YouTubeMusicError.noWorkingInstance(detail: lastError)
    }

    /// Плейлист через Piped: /playlists/{id} + пагинация через nextpage.
    private func pipedPlaylist(listID: String, base: String) async throws -> (name: String, tracks: [Track]) {
        let (data, response) = try await session.data(from: URL(string: base + "/playlists/" + listID)!)
        try Self.checkHTTP(response)
        let root = try Self.jsonObject(data)
        let name = (root["name"] as? String) ?? "Плейлист"
        var tracks = Self.pipedTracks(from: root["videos"] as? [[String: Any]] ?? [])

        var nextpage = root["nextpage"] as? String
        var page = 0
        while let next = nextpage, page < 25 {
            let urlString = next.hasPrefix("http")
                ? next
                : base + (next.hasPrefix("/") ? next : "/" + next)
            guard let pageURL = URL(string: urlString),
                  let (pageData, _) = try? await session.data(from: pageURL),
                  let pageRoot = try? Self.jsonObject(pageData) else { break }
            tracks += Self.pipedTracks(from: pageRoot["videos"] as? [[String: Any]] ?? [])
            nextpage = pageRoot["nextpage"] as? String
            page += 1
        }
        return (name, Self.deduplicated(tracks))
    }

    /// Плейлист через Invidious: /api/v1/playlists/{id}?page=N
    private func invidiousPlaylist(listID: String, base: String) async throws -> (name: String, tracks: [Track]) {
        var allTracks: [Track] = []
        var name = "Плейлист"

        for page in 1...10 {
            var components = URLComponents(string: base + "/api/v1/playlists/" + listID)!
            components.queryItems = [URLQueryItem(name: "page", value: String(page))]
            guard let (data, _) = try? await session.data(from: components.url!),
                  let root = try? Self.jsonObject(data) else { break }
            if page == 1 {
                name = (root["title"] as? String) ?? name
            }
            let videos = root["videos"] as? [[String: Any]] ?? []
            if videos.isEmpty { break }
            allTracks += videos.compactMap { video -> Track? in
                guard let videoId = video["id"] as? String,
                      let title = (video["title"] as? String)?.decodingHTMLEntities(),
                      !title.isEmpty else { return nil }
                let author = ((video["author"] as? String) ?? "").removingTopicSuffix()
                let length = (video["lengthSeconds"] as? Int).map { TimeInterval($0) }
                return Track(videoId: videoId, title: title, artist: author, thumbnailURL: nil, duration: length)
            }
        }

        guard !allTracks.isEmpty else { throw YouTubeMusicError.playlistNotSupported(listID: listID) }
        return (name, Self.deduplicated(allTracks))
    }

    /// Плейлист через YouTube Data API v3: playlists + playlistItems с пагинацией.
    private func youTubeDataPlaylist(listID: String) async throws -> (name: String, tracks: [Track]) {
        var tracks: [Track] = []
        var name = "Плейлист"

        // Название плейлиста
        if var components = URLComponents(string: "https://www.googleapis.com/youtube/v3/playlists") {
            components.queryItems = [
                URLQueryItem(name: "part", value: "snippet"),
                URLQueryItem(name: "id", value: listID),
                URLQueryItem(name: "key", value: youTubeAPIKey)
            ]
            if let (data, _) = try? await session.data(from: components.url!),
               let root = try? Self.jsonObject(data),
               let items = root["items"] as? [[String: Any]],
               let snippet = items.first? ["snippet"] as? [String: Any],
               let title = snippet["title"] as? String {
                name = title.decodingHTMLEntities()
            }
        }

        // Элементы плейлиста (до 500 треков)
        var pageToken: String?
        repeat {
            var components = URLComponents(string: "https://www.googleapis.com/youtube/v3/playlistItems")!
            var queryItems: [URLQueryItem] = [
                URLQueryItem(name: "part", value: "snippet"),
                URLQueryItem(name: "maxResults", value: "50"),
                URLQueryItem(name: "playlistId", value: listID),
                URLQueryItem(name: "key", value: youTubeAPIKey)
            ]
            if let token = pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: token))
            }
            components.queryItems = queryItems

            let (data, response) = try await session.data(from: components.url!)
            try Self.checkHTTP(response)
            let root = try Self.jsonObject(data)
            let items = root["items"] as? [[String: Any]] ?? []

            for item in items {
                guard let snippet = item["snippet"] as? [String: Any],
                      let resourceId = snippet["resourceId"] as? [String: Any],
                      let videoId = resourceId["videoId"] as? String else { continue }
                let rawTitle = ((snippet["title"] as? String) ?? "").decodingHTMLEntities()
                guard !rawTitle.isEmpty else { continue }
                let (artist, title) = Self.splitArtistTitle(rawTitle)
                let thumbnails = snippet["thumbnails"] as? [String: Any] ?? [:]
                let thumbnail = ((thumbnails["medium"] as? [String: Any])
                    ?? (thumbnails["default"] as? [String: Any]))? ["url"] as? String
                tracks.append(Track(videoId: videoId, title: title, artist: artist, thumbnailURL: thumbnail, duration: nil))
            }
            pageToken = root["nextPageToken"] as? String
        } while pageToken != nil && tracks.count < 500

        guard !tracks.isEmpty else { throw YouTubeMusicError.playlistNotSupported(listID: listID) }
        return (name, Self.deduplicated(tracks))
    }

    /// Разбивает «Артист - Название» на исполнителя и название.
    static func splitArtistTitle(_ raw: String) -> (String, String) {
        for separator in [" - ", " – ", " — "] {
            if let range = raw.range(of: separator) {
                let artist = String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let title = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !artist.isEmpty && !title.isEmpty {
                    return (artist.removingTopicSuffix(), title)
                }
            }
        }
        return ("", raw)
    }

    // MARK: Разбор Piped-элементов

    private static func pipedTracks(from items: [[String: Any]]) -> [Track] {
        items.compactMap { item -> Track? in
            guard let urlString = item["url"] as? String,
                  let videoId = Self.videoIdFromPipedURL(urlString) else { return nil }
            let title = ((item["title"] as? String) ?? "").decodingHTMLEntities()
            guard !title.isEmpty else { return nil }
            let artist = (((item["uploaderName"] as? String) ?? (item["uploader"] as? String)) ?? "").removingTopicSuffix()
            let thumbnail = item["thumbnail"] as? String
            let duration = Self.flexibleDuration(item["duration"])
            return Track(videoId: videoId, title: title, artist: artist, thumbnailURL: thumbnail, duration: duration)
        }
    }

    private static func videoIdFromPipedURL(_ urlString: String) -> String? {
        if urlString.hasPrefix("/watch"),
           let components = URLComponents(string: urlString) {
            return components.queryItems?.first(where: { $0.name == "v" })?.value
        }
        if let components = URLComponents(string: urlString),
           let v = components.queryItems?.first(where: { $0.name == "v" })?.value {
            return v
        }
        return urlString.count == 11 ? urlString : nil
    }

    // MARK: Вспомогательные

    private static func checkHTTP(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw YouTubeMusicError.serverError(status: http.statusCode)
        }
    }

    private static func jsonObject(_ data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        guard let dictionary = object as? [String: Any] else {
            throw YouTubeMusicError.badPayload(detail: "ожидался JSON-объект")
        }
        return dictionary
    }

    private static func jsonArray(_ data: Data) throws -> [Any] {
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        guard let array = object as? [Any] else {
            throw YouTubeMusicError.badPayload(detail: "ожидался JSON-массив")
        }
        return array
    }

    private static func flexibleDuration(_ value: Any?) -> TimeInterval? {
        if let integer = value as? Int, integer > 0 { return TimeInterval(integer) }
        if let double = value as? Double, double > 0 { return double }
        if let string = value as? String, let double = Double(string), double > 0 { return double }
        return nil
    }

    private static func flexibleBitrate(_ value: Any?) -> Double? {
        if let integer = value as? Int { return Double(integer) }
        if let double = value as? Double { return double }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private static func deduplicated(_ tracks: [Track]) -> [Track] {
        var seen = Set<String>()
        return tracks.filter { seen.insert($0.videoId).inserted }
    }
}

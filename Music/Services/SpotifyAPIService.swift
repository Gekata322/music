//
//  SpotifyAPIService.swift
//  Music
//
//  Шаг 3: единая точка доступа к Spotify Web API (https://api.spotify.com/v1).
//  Медиатека, плейлисты, поиск, устройства Spotify Connect и управление
//  воспроизведением. Только URLSession — без сторонних зависимостей.
//
//  ВАЖНО про воспроизведение:
//  - play/pause/next/previous/queue требуют подписки Spotify Premium
//    (на бесплатном аккаунте Spotify вернёт 403 PREMIUM_REQUIRED);
//  - звук играет там, где запущено приложение Spotify (телефон, компьютер,
//    колонка) — это Spotify Connect, наш плеер только управляет им;
//  - вход в аккаунт, медиатека и плейлисты работают и без Premium.
//
//  Автоматические повторы в send():
//  - 401 — принудительный refresh access token, затем один повтор;
//  - 429 — читаем Retry-After, ждём (не дольше 10 секунд), один повтор.
//

import Foundation

// MARK: - Ошибки сервиса

enum SpotifyServiceError: Error, LocalizedError {
    /// 403 PREMIUM_REQUIRED: управление воспроизведением доступно только Premium.
    case premiumRequired
    /// 404: нет активного устройства Spotify Connect.
    case deviceNotFound
    /// Нет сессии или не удалось получить ID пользователя.
    case notAuthorized
    /// Пустой список треков там, где он обязателен.
    case emptyRequest
    /// Любая другая HTTP-ошибка с сообщением от Spotify.
    case http(status: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .premiumRequired:
            return "Для управления воспроизведением нужен Spotify Premium. Вход, медиатека и плейлисты работают и на бесплатном аккаунте."
        case .deviceNotFound:
            return "Не найдено активное устройство Spotify. Запусти приложение Spotify на телефоне или компьютере и попробуй снова."
        case .notAuthorized:
            return "Нет активной сессии Spotify. Войди в аккаунт на экране настроек."
        case .emptyRequest:
            return "Список треков пуст — нечего воспроизводить."
        case .http(let status, let message):
            return "Ошибка Spotify API (HTTP \(status)): \(message)"
        }
    }
}

// MARK: - Диапазон топ-треков

/// Значение параметра time_range для GET /v1/me/top/tracks.
enum SpotifyTopTracksTimeRange: String {
    case shortTerm = "short_term"     // примерно последние 4 недели
    case mediumTerm = "medium_term"   // примерно последние 6 месяцев
    case longTerm = "long_term"       // за несколько лет
}

// MARK: - Сервис

@MainActor
final class SpotifyAPIService {

    private static let baseURL = "https://api.spotify.com/v1"

    private let authService: SpotifyAuthService
    private let urlSession: URLSession

    init(authService: SpotifyAuthService, urlSession: URLSession = .shared) {
        self.authService = authService
        self.urlSession = urlSession
    }

    // MARK: - Медиатека

    /// Одна страница сохранённых треков (GET /v1/me/tracks). limit: 1-50.
    func fetchSavedTracks(limit: Int = 50, offset: Int = 0) async throws -> SpotifyPage<SavedTrack> {
        try await get(path: "/me/tracks", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset))
        ])
    }

    /// Вся медиатека постранично (по 50 треков за запрос).
    /// maxTracks — защитный предел: для контекста ИИ большего не нужно.
    func fetchAllSavedTracks(maxTracks: Int = 2000) async throws -> [SpotifyTrack] {
        var tracks: [SpotifyTrack] = []
        var offset = 0
        let pageSize = 50

        while tracks.count < maxTracks {
            let page = try await fetchSavedTracks(limit: pageSize, offset: offset)
            tracks.append(contentsOf: page.items.compactMap(\.track))
            if page.next == nil || page.items.isEmpty { break }
            offset += pageSize
        }
        return tracks
    }

    /// Плейлисты пользователя — свои и те, на которые он подписан (GET /v1/me/playlists).
    func fetchPlaylists(limit: Int = 50, offset: Int = 0) async throws -> SpotifyPage<SpotifyPlaylist> {
        try await get(path: "/me/playlists", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset))
        ])
    }

    /// Одна страница треков плейлиста (GET /v1/playlists/{id}/tracks).
    func fetchPlaylistTracks(playlistID: String, limit: Int = 100, offset: Int = 0) async throws -> SpotifyPage<SpotifyPlaylistItem> {
        try await get(path: "/playlists/\(playlistID)/tracks", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset))
        ])
    }

    /// Все треки плейлиста постранично (по 100 за запрос).
    /// Элементы с track == null (удалённые/локальные треки) пропускаются.
    func fetchAllPlaylistTracks(playlistID: String, maxTracks: Int = 1000) async throws -> [SpotifyTrack] {
        var tracks: [SpotifyTrack] = []
        var offset = 0
        let pageSize = 100

        while tracks.count < maxTracks {
            let page = try await fetchPlaylistTracks(playlistID: playlistID, limit: pageSize, offset: offset)
            tracks.append(contentsOf: page.items.compactMap(\.track))
            if page.next == nil || page.items.isEmpty { break }
            offset += pageSize
        }
        return tracks
    }

    /// Топ-треки пользователя (GET /v1/me/top/tracks).
    func fetchTopTracks(timeRange: SpotifyTopTracksTimeRange = .mediumTerm, limit: Int = 20) async throws -> SpotifyPage<SpotifyTrack> {
        try await get(path: "/me/top/tracks", query: [
            URLQueryItem(name: "time_range", value: timeRange.rawValue),
            URLQueryItem(name: "limit", value: String(limit))
        ])
    }

    /// Поиск треков (GET /v1/search?type=track).
    /// Пригодится модулю ИИ как резерв: если модель вернула название вместо ID,
    /// трек можно восстановить поиском.
    func searchTracks(query text: String, limit: Int = 10) async throws -> SpotifyPage<SpotifyTrack> {
        let response: SpotifySearchResponse = try await get(path: "/search", query: [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "type", value: "track"),
            URLQueryItem(name: "limit", value: String(limit))
        ])
        return response.tracks
    }

    // MARK: - Устройства Spotify Connect

    /// Все устройства, где сейчас залогинен этот аккаунт Spotify.
    func fetchAvailableDevices() async throws -> [SpotifyDevice] {
        let response: SpotifyDevicesResponse = try await get(path: "/me/player/devices")
        return response.devices
    }

    /// Находит активное устройство; если ни одно не активно — активирует первое доступное
    /// (transfer playback). Вызывается перед play/queue, когда устройство не задано явно.
    func resolveActiveDeviceID(preferredDeviceID: String? = nil) async throws -> String {
        let devices = try await fetchAvailableDevices()
        let usable = devices.filter { !($0.isRestricted ?? false) }
        guard !usable.isEmpty else { throw SpotifyServiceError.deviceNotFound }

        if let preferredDeviceID,
           let preferred = usable.first(where: { $0.id == preferredDeviceID }) {
            return preferred.id
        }
        if let active = usable.first(where: { $0.isActive }) {
            return active.id
        }

        let fallback = usable[0]
        try await transferPlayback(to: fallback.id, play: false)
        return fallback.id
    }

    // MARK: - Воспроизведение (только Spotify Premium)

    /// Текущее состояние плеера (GET /v1/me/player).
    /// nil — когда ничего не играет или нет активного устройства.
    func fetchPlaybackState() async throws -> SpotifyPlaybackState? {
        let request = makeRequest(path: "/me/player", method: "GET")
        do {
            let (data, httpResponse) = try await send(request)
            if httpResponse.statusCode == 204 || data.isEmpty { return nil }
            return try JSONDecoder().decode(SpotifyPlaybackState.self, from: data)
        } catch let error as SpotifyServiceError {
            // 404 без активного устройства — нормальная ситуация, а не ошибка
            if case .deviceNotFound = error { return nil }
            throw error
        }
    }

    /// Передаёт воспроизведение на устройство Spotify Connect (PUT /v1/me/player).
    func transferPlayback(to deviceID: String, play: Bool = false) async throws {
        let request = try makeRequest(
            path: "/me/player",
            method: "PUT",
            body: try jsonBody([
                "device_ids": [deviceID],
                "play": play
            ])
        )
        _ = try await send(request)   // 204 No Content
    }

    /// Запускает воспроизведение списка треков (PUT /v1/me/player/play).
    /// API принимает максимум 100 URI за запрос — лишнее обрезается.
    func startPlayback(trackURIs: [String], deviceID: String? = nil, positionMs: Int = 0) async throws {
        guard !trackURIs.isEmpty else { throw SpotifyServiceError.emptyRequest }

        var json: [String: Any] = ["uris": Array(trackURIs.prefix(100))]
        if positionMs > 0 {
            json["position_ms"] = positionMs
        }

        let request = try makeRequest(
            path: "/me/player/play",
            method: "PUT",
            queryItems: deviceQuery(deviceID),
            body: try jsonBody(json)
        )
        _ = try await send(request)   // 204 No Content
    }

    /// Возобновляет воспроизведение (PUT /v1/me/player/play без тела).
    func resumePlayback(deviceID: String? = nil) async throws {
        let request = makeRequest(path: "/me/player/play", method: "PUT", queryItems: deviceQuery(deviceID))
        _ = try await send(request)
    }

    /// Пауза (PUT /v1/me/player/pause).
    func pausePlayback(deviceID: String? = nil) async throws {
        let request = makeRequest(path: "/me/player/pause", method: "PUT", queryItems: deviceQuery(deviceID))
        _ = try await send(request)
    }

    /// Следующий трек (POST /v1/me/player/next).
    func skipToNext(deviceID: String? = nil) async throws {
        let request = makeRequest(path: "/me/player/next", method: "POST", queryItems: deviceQuery(deviceID))
        _ = try await send(request)
    }

    /// Предыдущий трек (POST /v1/me/player/previous).
    func skipToPrevious(deviceID: String? = nil) async throws {
        let request = makeRequest(path: "/me/player/previous", method: "POST", queryItems: deviceQuery(deviceID))
        _ = try await send(request)
    }

    /// Добавляет трек в конец очереди (POST /v1/me/player/queue).
    func addToQueue(trackURI: String, deviceID: String? = nil) async throws {
        var query = [URLQueryItem(name: "uri", value: trackURI)]
        query.append(contentsOf: deviceQuery(deviceID))
        let request = makeRequest(path: "/me/player/queue", method: "POST", queryItems: query)
        _ = try await send(request)
    }

    // MARK: - Плейлисты (сюда попадают подборки ИИ)

    /// Создаёт новый плейлист у текущего пользователя (POST /v1/users/{id}/playlists).
    @discardableResult
    func createPlaylist(name: String, description: String = "", isPublic: Bool = false) async throws -> SpotifyPlaylist {
        let ownerID = try await currentOwnerID()

        let request = try makeRequest(
            path: "/users/\(ownerID)/playlists",
            method: "POST",
            body: try jsonBody([
                "name": name,
                "description": String(description.prefix(300)),   // лимит API
                "public": isPublic
            ])
        )
        let (data, _) = try await send(request)
        return try JSONDecoder().decode(SpotifyPlaylist.self, from: data)
    }

    /// Добавляет треки в плейлист (POST /v1/playlists/{id}/tracks).
    /// API принимает до 100 URI за запрос — режем на порции.
    func addTracksToPlaylist(playlistID: String, trackURIs: [String]) async throws {
        guard !trackURIs.isEmpty else { throw SpotifyServiceError.emptyRequest }

        for start in stride(from: 0, to: trackURIs.count, by: 100) {
            let end = min(start + 100, trackURIs.count)
            let request = try makeRequest(
                path: "/playlists/\(playlistID)/tracks",
                method: "POST",
                body: try jsonBody(["uris": Array(trackURIs[start..<end])])
            )
            _ = try await send(request)   // 201 Created, snapshot_id нам не нужен
        }
    }

    /// Удобная обёртка для сценария ИИ: создать плейлист и сразу наполнить его треками.
    @discardableResult
    func createPlaylistWithTracks(
        name: String,
        description: String,
        trackURIs: [String],
        isPublic: Bool = false
    ) async throws -> SpotifyPlaylist {
        let playlist = try await createPlaylist(name: name, description: description, isPublic: isPublic)
        if !trackURIs.isEmpty {
            try await addTracksToPlaylist(playlistID: playlist.id, trackURIs: trackURIs)
        }
        return playlist
    }

    // MARK: - Сетевой слой

    /// ID владельца плейлистов — текущий пользователь. Профиль подтягивается при необходимости.
    private func currentOwnerID() async throws -> String {
        if let id = authService.userProfile?.id, !id.isEmpty {
            return id
        }
        let profile = try await authService.fetchUserProfile()
        guard !profile.id.isEmpty else {
            throw SpotifyServiceError.notAuthorized
        }
        return profile.id
    }

    private func deviceQuery(_ deviceID: String?) -> [URLQueryItem] {
        guard let deviceID else { return [] }
        return [URLQueryItem(name: "device_id", value: deviceID)]
    }

    private func jsonBody(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    /// GET с декодированием ответа в модель.
    private func get<T: Decodable>(path: String, query: [URLQueryItem] = []) async throws -> T {
        let request = makeRequest(path: path, method: "GET", queryItems: query)
        let (data, _) = try await send(request)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Собирает URLRequest к Web API. Пути задаются только внутри сервиса,
    /// поэтому force unwrap безопасен.
    private func makeRequest(
        path: String,
        method: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil
    ) -> URLRequest {
        var components = URLComponents(string: Self.baseURL + path)!
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }

        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.timeoutInterval = 30
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// Выполняет авторизованный запрос с автоповтором:
    /// - 401 — принудительный refresh токена и один повтор;
    /// - 429 — ждём Retry-After (не дольше 10 секунд) и один повтор.
    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = try await authService.authorizedRequest(request)

        for attempt in 0...1 {
            let (data, response) = try await urlSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw SpotifyServiceError.http(status: -1, message: "Не HTTP-ответ")
            }
            let status = httpResponse.statusCode

            if status == 401, attempt == 0 {
                // Токен оказался недействителен раньше срока — обновляем и повторяем
                _ = try? await authService.forceTokenRefresh()
                request = try await authService.authorizedRequest(request)
                continue
            }

            if status == 429, attempt == 0 {
                let retryAfter = httpResponse.value(forHTTPHeaderField: "Retry-After")
                    .flatMap(Int.init) ?? 2
                let seconds = Double(min(max(retryAfter, 1), 10))
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                continue
            }

            guard (200..<300).contains(status) else {
                throw Self.makeAPIError(status: status, body: data)
            }
            return (data, httpResponse)
        }

        throw SpotifyServiceError.http(status: -1, message: "Запрос не удался после автоматических повторов")
    }

    private static func makeAPIError(status: Int, body: Data) -> Error {
        var message = String(data: body, encoding: .utf8) ?? "нет тела ответа"
        if let apiError = try? JSONDecoder().decode(SpotifyAPIError.self, from: body) {
            message = apiError.error.message
        }

        let lowercased = message.lowercased()
        if status == 403, lowercased.contains("premium") {
            return SpotifyServiceError.premiumRequired
        }
        if status == 404, lowercased.contains("device") {
            return SpotifyServiceError.deviceNotFound
        }
        return SpotifyServiceError.http(status: status, message: message)
    }
}

//
//  SpotifyModels.swift
//  Music
//
//  Модели данных Spotify Web API (Codable).
//  Соответствуют JSON-ответам https://api.spotify.com/v1.
//  Неиспользуемые поля API сознательно опущены — Codable игнорирует лишние ключи.
//

import Foundation

// MARK: - Токены и ошибки

/// Ответ POST https://accounts.spotify.com/api/token
struct SpotifyTokenResponse: Codable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Int
    let refreshToken: String?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
        case scope
    }
}

/// Ошибка токен-эндпоинта: {"error": "invalid_grant", "error_description": "..."}
struct SpotifyTokenError: Codable {
    let error: String
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case error
        case errorDescription = "error_description"
    }
}

/// Стандартная ошибка Web API: {"error": {"status": 403, "message": "..."}}
struct SpotifyAPIError: Codable {
    let error: ErrorDetail

    struct ErrorDetail: Codable {
        let status: Int
        let message: String
    }
}

// MARK: - Профиль пользователя

struct SpotifyUserProfile: Codable, Hashable, Identifiable {
    let id: String
    let displayName: String?
    /// Заполняется только со scope user-read-email — без него будет null.
    let email: String?
    /// Тип подписки: "premium" | "free" | "open".
    let product: String?
    let images: [SpotifyImage]?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case email
        case product
        case images
    }

    /// Управление воспроизведением через Web API доступно только Premium.
    var hasPremium: Bool { product == "premium" }
}

// MARK: - Общие вспомогательные типы

struct SpotifyImage: Codable, Hashable {
    let url: String
    let width: Int?
    let height: Int?
}

struct SpotifyUserRef: Codable, Hashable {
    let id: String?
    let displayName: String?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
    }
}

/// Стандартная постраничная выдача Web API (/v1/me/tracks, /v1/me/top/tracks и т.д.)
struct SpotifyPage<Item: Codable & Hashable>: Codable, Hashable {
    let items: [Item]
    let total: Int
    let limit: Int
    let offset: Int
    let next: String?
}

/// Обёртка ответа GET /v1/search: корневой объект содержит страницу в поле "tracks".
struct SpotifySearchResponse: Codable, Hashable {
    let tracks: SpotifyPage<SpotifyTrack>
}

// MARK: - Артисты, альбомы, треки

struct SpotifyArtist: Codable, Hashable, Identifiable {
    let id: String?
    let name: String
}

struct SpotifyAlbum: Codable, Hashable {
    let id: String?
    let name: String
    let images: [SpotifyImage]?
    let releaseDate: String?

    enum CodingKeys: String, CodingKey {
        case id, name, images
        case releaseDate = "release_date"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        // В выдаче API встречается "images": [null] — декодируем толерантно и фильтруем.
        if let rawImages = try? container.decode([SpotifyImage?].self, forKey: .images) {
            images = rawImages.compactMap { $0 }
        } else {
            images = nil
        }
        releaseDate = try container.decodeIfPresent(String.self, forKey: .releaseDate)
    }
}

struct SpotifyTrack: Codable, Hashable, Identifiable {
    /// Для локальных файлов Spotify может вернуть null — тогда ориентируемся на uri.
    let id: String?
    let name: String
    let artists: [SpotifyArtist]
    let album: SpotifyAlbum
    let durationMS: Int?
    let explicit: Bool?
    let previewURL: String?
    let uri: String

    enum CodingKeys: String, CodingKey {
        case id, name, artists, album, explicit, uri
        case durationMS = "duration_ms"
        case previewURL = "preview_url"
    }
}

extension SpotifyTrack {
    /// Стабильный идентификатор для SwiftUI-списков.
    var stableID: String { id ?? uri }

    var artistNames: String { artists.map(\.name).joined(separator: ", ") }

    /// Голый Spotify ID (то, что ждёт Web API и возвращает ИИ в JSON).
    var bareSpotifyID: String {
        if let id { return id }
        return String(uri.split(separator: ":").last ?? "")
    }

    var coverURL: URL? {
        album.images?.reduce(nil as String?) { $0 ?? ($1.url.hasPrefix("https") ? $1.url : nil) }
            .flatMap(URL.init(string:))
    }
}

// MARK: - Сохранённые треки

/// Элемент выдачи GET /v1/me/tracks: {"added_at": ..., "track": {...}}
struct SavedTrack: Codable, Hashable, Identifiable {
    let addedAt: String?
    /// Spotify иногда возвращает здесь null (трек удалён из каталога) —
    /// сервис фильтрует такие элементы через compactMap.
    let track: SpotifyTrack?

    enum CodingKeys: String, CodingKey {
        case addedAt = "added_at"
        case track
    }

    var id: String { track?.stableID ?? addedAt ?? "unknown" }
}

// MARK: - Плейлисты

struct SpotifyPlaylist: Codable, Hashable, Identifiable {
    let id: String
    let name: String
    let description: String?
    let images: [SpotifyImage]?
    let isPublic: Bool?
    let owner: SpotifyUserRef?
    /// Ссылка-справка о треках плейлиста (нужен total: количество треков).
    let tracks: PlaylistTracksRef?

    enum CodingKeys: String, CodingKey {
        case id, name, description, images, owner, tracks
        case isPublic = "public"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decodeIfPresent(String.self, forKey: .description)
        // В выдаче API встречается "images": [null] — декодируем толерантно и фильтруем.
        if let rawImages = try? container.decode([SpotifyImage?].self, forKey: .images) {
            images = rawImages.compactMap { $0 }
        } else {
            images = nil
        }
        isPublic = try container.decodeIfPresent(Bool.self, forKey: .isPublic)
        owner = try container.decodeIfPresent(SpotifyUserRef.self, forKey: .owner)
        tracks = try container.decodeIfPresent(PlaylistTracksRef.self, forKey: .tracks)
    }
}

struct PlaylistTracksRef: Codable, Hashable {
    let href: String?
    let total: Int
}

/// Элемент списка треков плейлиста. Поле track может быть null (удалённые треки).
struct SpotifyPlaylistItem: Codable, Hashable, Identifiable {
    let addedAt: String?
    let track: SpotifyTrack?

    enum CodingKeys: String, CodingKey {
        case addedAt = "added_at"
        case track
    }

    var id: String { track?.stableID ?? addedAt ?? "unknown" }
}

// MARK: - Устройства и воспроизведение

/// Устройство Spotify Connect (GET /v1/me/player/devices).
struct SpotifyDevice: Codable, Hashable, Identifiable {
    let id: String
    let isActive: Bool
    let isRestricted: Bool?
    let name: String
    /// "Computer" | "Smartphone" | "Speaker" | "Webcast" ...
    let type: String
    let volumePercent: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, type
        case isActive = "is_active"
        case isRestricted = "is_restricted"
        case volumePercent = "volume_percent"
    }
}

struct SpotifyDevicesResponse: Codable, Hashable {
    let devices: [SpotifyDevice]
}

/// Состояние плеера. Используется для GET /v1/me/player и /v1/me/player/currently-playing.
/// Поле item может быть Episode (подкаст) — декодируем его "мягко", чтобы не терять всё состояние.
struct SpotifyPlaybackState: Codable, Hashable {
    let item: SpotifyTrack?
    let isPlaying: Bool?
    let progressMS: Int?
    let device: SpotifyDevice?
    let shuffleState: Bool?
    let repeatState: String?

    enum CodingKeys: String, CodingKey {
        case item, device
        case isPlaying = "is_playing"
        case progressMS = "progress_ms"
        case shuffleState = "shuffle_state"
        case repeatState = "repeat_state"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Трек декодируем толерантно: null или Episode -> nil
        if let track = try? container.decode(SpotifyTrack.self, forKey: .item) {
            item = track
        } else {
            item = nil
        }
        // ВАЖНО: локальная константа называется decodedDevice, чтобы не затенять свойство.
        if let decodedDevice = try? container.decode(SpotifyDevice.self, forKey: .device) {
            device = decodedDevice
        } else {
            device = nil
        }

        isPlaying = try container.decodeIfPresent(Bool.self, forKey: .isPlaying)
        progressMS = try container.decodeIfPresent(Int.self, forKey: .progressMS)
        shuffleState = try container.decodeIfPresent(Bool.self, forKey: .shuffleState)
        repeatState = try container.decodeIfPresent(String.self, forKey: .repeatState)
    }
}

/// Ответ GET /v1/me/player/queue.
struct SpotifyQueueResponse: Codable, Hashable {
    let currentlyPlaying: SpotifyTrack?
    let queue: [SpotifyTrack]

    enum CodingKeys: String, CodingKey {
        case currentlyPlaying = "currently_playing"
        case queue
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let track = try? container.decode(SpotifyTrack.self, forKey: .currentlyPlaying) {
            currentlyPlaying = track
        } else {
            currentlyPlaying = nil
        }
        queue = (try? container.decode([SpotifyTrack].self, forKey: .queue)) ?? []
    }
}
